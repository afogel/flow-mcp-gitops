#!/usr/bin/env bash
set +x
set -euo pipefail

if [[ $# != 2 || ! $2 =~ ^[1-9][0-9]*$ ]]; then
  printf 'Usage: bash %s {mcp|connector} SECRET_VERSION_NUMBER\n' "${0##*/}" >&2
  exit 2
fi
kind=$1
version=$2
case "$kind" in
  mcp) secret_id=flow-mcp-http-token ;;
  connector) secret_id=flow-mcp-cloudflare-connector-token ;;
  *) printf 'Choose mcp or connector.\n' >&2; exit 2 ;;
esac

project=${FLOW_GCP_PROJECT:?Set via the deployment configuration loader}
zone=${FLOW_GCP_ZONE:?Set via the deployment configuration loader}
payload=$(gcloud secrets versions access "$version" --secret="$secret_id" --project="$project")
if [[ ! $payload =~ ^[A-Za-z0-9_+/=-]+$ || ${#payload} -lt 24 || ${#payload} -gt 4096 ]]; then
  printf 'Expected a single token. The VM file was not changed.\n' >&2
  exit 1
fi

read -r -d '' remote_script <<'REMOTE' || true
set -euo pipefail
umask 077
read -r token
if [[ ! $token =~ ^[A-Za-z0-9_+/=-]{24,4096}$ ]]; then
  printf 'Invalid token received.\n' >&2
  exit 1
fi
case "$1" in
  mcp)
    destination=/etc/flow-mcp/server.env
    contents="FLOW_MCP_HTTP_TOKEN=$token"
    ;;
  connector)
    destination=/etc/flow-mcp-tunnel/token
    contents=$token
    ;;
  *) exit 2 ;;
esac
directory=${destination%/*}
install -d -m 0700 "$directory"
staged=$(mktemp "$directory/.secret.XXXXXXXX")
trap 'rm -f "$staged"' EXIT
printf '%s\n' "$contents" > "$staged"
mv -f "$staged" "$destination"
REMOTE

printf -v remote_command 'sudo -n bash -c %q -- %q' "$remote_script" "$kind"
printf '%s\n' "$payload" |
  gcloud compute ssh flow-mcp --project="$project" --zone="$zone" \
    --tunnel-through-iap --quiet --command="$remote_command" -- -T
unset payload
printf 'Installed %s version %s on the VM. Activate it during the service rollout.\n' "$secret_id" "$version"
