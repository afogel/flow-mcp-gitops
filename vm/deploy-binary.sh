#!/usr/bin/env bash
set -euo pipefail

[[ $# == 1 && -s $1 ]] || { printf 'Usage: bash vm/deploy-binary.sh BINARY\n' >&2; exit 2; }
binary=$1
project=${FLOW_GCP_PROJECT:?Use the deployment configuration loader}
zone=${FLOW_GCP_ZONE:?Use the deployment configuration loader}
target=(flow-mcp --project="$project" --zone="$zone" --tunnel-through-iap --ssh-key-expire-after=10m --quiet)
ssh_vm=(gcloud compute ssh "${target[@]}")
digest=$(shasum -a 256 "$binary")
digest=${digest%% *}
release_id=$(openssl rand -hex 16)
[[ $release_id =~ ^[0-9a-f]{32}$ ]] || { printf 'Could not generate a release ID.\n' >&2; exit 1; }
remote="/tmp/flow-mcp-release.$release_id"

# gcloud can write first-login messages to stdout alongside remote output.
printf 'Creating a private staging directory on the VM.\n'
"${ssh_vm[@]}" --command="mkdir -m 0700 -- $remote" -- -T
cleanup() {
  "${ssh_vm[@]}" --command="rm -rf -- $remote" -- -T >/dev/null 2>&1 || true
}
trap cleanup EXIT

printf 'Uploading the binary over IAP.\n'
gcloud compute scp "$binary" "flow-mcp:$remote/flow-mcp" "${target[@]:1}"
"${ssh_vm[@]}" --command="sudo -n bash -s -- $remote $digest" -- -T <<'REMOTE'
set -euo pipefail
umask 077
directory=$1
expected=$2
live=/usr/local/bin/flow-mcp
service=flow-mcp.service
staged=$(mktemp /usr/local/bin/.flow-mcp-new.XXXXXXXX)
backup=
previous=/usr/local/bin/flow-mcp.previous
cleanup() {
  if [[ -n $backup ]]; then rm -f -- "$backup"; fi
  if [[ -n $staged ]]; then rm -f -- "$staged"; fi
}
trap cleanup EXIT

exec 9>/run/lock/flow-mcp-binary-deploy.lock
flock -n 9
install -m 0755 "$directory/flow-mcp" "$staged"
printf '%s  %s\n' "$expected" "$staged" | sha256sum --check --status
"$staged" --version
[[ -x $live ]]
systemctl is-active --quiet "$service"

health() {
  python3 - <<'PY'
import http.client
import json

with open("/etc/flow-mcp/server.env") as config:
    token = next(line.partition("=")[2].strip() for line in config
                 if line.startswith("FLOW_MCP_HTTP_TOKEN="))
conn = http.client.HTTPConnection("127.0.0.1", 8765, timeout=4)
try:
    conn.request("POST", "/mcp", json.dumps({
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {"protocolVersion": "2025-03-26", "capabilities": {},
                   "clientInfo": {"name": "flow-mcp-gitops", "version": "1"}},
    }), {"Accept": "application/json, text/event-stream",
         "Content-Type": "application/json", "Authorization": "Bearer " + token})
    resp = conn.getresponse()
    if resp.status != 200:
        raise SystemExit(1)
    for _ in range(10):
        line = resp.readline(65536)
        if not line:
            break
        payload = line.removeprefix(b"data:").strip()
        if payload.startswith(b"{"):
            result = json.loads(payload)
            if result.get("id") == 1 and result.get("result", {}).get("serverInfo", {}).get("name") == "flow-mcp":
                raise SystemExit(0)
    raise SystemExit(1)
except (OSError, http.client.HTTPException, ValueError):
    raise SystemExit(1)
finally:
    conn.close()
PY
}
wait_healthy() {
  for _ in {1..8}; do
    if health; then return 0; fi
    sleep 2
  done
  return 1
}

health || { printf 'The existing service failed its authenticated health check.\n' >&2; exit 1; }
backup=$(mktemp /usr/local/bin/.flow-mcp-previous.XXXXXXXX)
install -m 0755 "$live" "$backup"
mv -f -- "$backup" "$previous"
backup=
mv -f -- "$staged" "$live"
staged=
if systemctl restart "$service" && wait_healthy; then
  printf 'New binary passed the authenticated MCP handshake.\n'
else
  mv -f -- "$previous" "$live"
  if systemctl restart "$service" && wait_healthy; then
    printf 'Upgrade failed. The previous binary is healthy again.\n' >&2
  else
    printf 'Upgrade failed. The previous binary was restored but did not pass the health check.\n' >&2
  fi
  exit 1
fi
REMOTE
