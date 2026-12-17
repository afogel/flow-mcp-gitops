#!/usr/bin/env bash
set -euo pipefail

dropin=/etc/systemd/system/flow-mcp.service.d/50-private-origin.conf
sudo test -s /etc/flow-mcp/server.env
if sudo test -e "$dropin"; then
  printf 'The loopback drop-in already exists. Inspect it before changing it.\n'
  exit 1
fi

rollback() {
  sudo rm -f "$dropin"
  sudo systemctl daemon-reload
  sudo systemctl restart flow-mcp.service
}

sudo install -d /etc/systemd/system/flow-mcp.service.d
sudo tee "$dropin" >/dev/null <<'UNIT'
[Service]
ExecStart=
ExecStart=/usr/local/bin/flow-mcp --browser-idle-secs 120 serve --http 127.0.0.1:8765
UNIT

if ! sudo systemctl daemon-reload || ! sudo systemctl restart flow-mcp.service; then
  rollback
  exit 1
fi

for _ in {1..10}; do
  if [[ $(curl --max-time 3 --silent --output /dev/null --write-out '%{http_code}' http://127.0.0.1:8765/mcp) == 403 ]]; then
    if ss -H -ltn 'sport = :8765' | awk 'NF { n++; if ($4 != "127.0.0.1:8765") bad=1 } END { exit n != 1 || bad }'; then
      printf 'Verified loopback-only listener and bearer requirement.\n'
      exit 0
    fi
  fi
  sleep 1
done

printf 'Loopback listener verification failed. Restoring initial service configuration.\n' >&2
rollback
exit 1
