#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 || ( $# -eq 1 && $1 != --existing-token ) ]]; then
  printf 'Usage: bash %s [--existing-token]\n' "${0##*/}" >&2
  exit 2
fi

if ! command -v cloudflared >/dev/null; then
  sudo install -d -m 0755 /usr/share/keyrings
  curl -fSsL https://pkg.cloudflare.com/cloudflare-main.gpg |
    sudo tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null
  printf '%s\n' 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' |
    sudo tee /etc/apt/sources.list.d/cloudflared.list >/dev/null
  sudo apt-get update
  sudo apt-get install -y cloudflared
fi

sudo -v
if [[ ${1:-} == --existing-token ]]; then
  sudo test -s /etc/flow-mcp-tunnel/token
else
  IFS= read -r -s -p 'Paste flow-mcp-private connector token: ' flow_tunnel_token
  printf '\n'
  if [[ ! $flow_tunnel_token =~ ^[A-Za-z0-9_+/=-]+$ ]]; then
    printf 'Expected a nonempty connector token.\n' >&2
    exit 2
  fi
  sudo install -d -m 0700 /etc/flow-mcp-tunnel
  printf '%s\n' "$flow_tunnel_token" |
    sudo sh -c 'umask 077; cat > /etc/flow-mcp-tunnel/token'
  unset flow_tunnel_token
fi

sudo tee /etc/systemd/system/flow-mcp-tunnel.service >/dev/null <<'UNIT'
[Unit]
Description=Private Cloudflare Tunnel for Flow MCP
Wants=network-online.target
After=network-online.target

[Service]
DynamicUser=yes
NoNewPrivileges=yes
LoadCredential=tunnel-token:/etc/flow-mcp-tunnel/token
ExecStart=/usr/bin/cloudflared tunnel --protocol quic --no-autoupdate run --token-file %d/tunnel-token
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target
UNIT

sudo systemctl daemon-reload
sudo systemctl enable flow-mcp-tunnel.service
sudo systemctl restart flow-mcp-tunnel.service
sudo systemctl is-active flow-mcp-tunnel.service
