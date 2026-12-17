#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: bash flow-mcp-gce.sh PROJECT_ID {provision|login|finish|resize|token}
Creates flow-mcp in FLOW_GCP_ZONE on an isolated VPC. SSH and MCP use IAP.
Provision builds on e2-standard-2. Finish leaves that VM size in place.
Run resize after testing to move to e2-micro and verify the service again.
For login, set FLOW_MCP_VNC_PORT to override the local port (default 15900).
The VM uses an ephemeral public IPv4 for outbound Internet. Usage charges may apply.
EOF
}

if [[ $# != 2 ]]; then
  usage >&2
  exit 2
fi

project=$1
action=$2
zone=${FLOW_GCP_ZONE:?Set via the deployment configuration loader}
region=${zone%-*}
vm=flow-mcp
network=flow-mcp-net
subnet=flow-mcp-$region
tag=flow-mcp-iap
commit=27f7d5944df4bf96a46408fdb4a4fa602c324a7f
gcp=(gcloud --project="$project" --quiet)
ssh_vm=("${gcp[@]}" compute ssh "$vm" --zone="$zone" --tunnel-through-iap)

wait_for_ssh() {
  local attempt
  for attempt in {1..12}; do
    if "${ssh_vm[@]}" --command=true -- -o ConnectTimeout=8; then
      return 0
    fi
    if [[ $attempt == 12 ]]; then return 1; fi
    sleep 5
  done
}

provision() {
  "${gcp[@]}" services enable compute.googleapis.com iap.googleapis.com
  local existing
  existing=$("${gcp[@]}" compute networks list --filter="name=$network" --format='value(name)')
  if [[ -z $existing ]]; then
    "${gcp[@]}" compute networks create "$network" --subnet-mode=custom
  fi

  existing=$("${gcp[@]}" compute networks subnets list --regions="$region" --filter="name=$subnet" --format='value(name)')
  if [[ -z $existing ]]; then
    "${gcp[@]}" compute networks subnets create "$subnet" --network="$network" \
      --region="$region" --range="${FLOW_GCP_SUBNET_CIDR:?Set via the deployment configuration loader}"
  fi

  existing=$("${gcp[@]}" compute firewall-rules list --filter='name=flow-mcp-allow-iap' --format='value(name)')
  if [[ -z $existing ]]; then
    "${gcp[@]}" compute firewall-rules create flow-mcp-allow-iap \
      --network="$network" --direction=INGRESS --priority=900 --allow=tcp:22,tcp:8765 \
      --source-ranges=35.235.240.0/20 --target-tags="$tag"
  fi

  existing=$("${gcp[@]}" compute instances list --zones="$zone" --filter="name=$vm" --format='value(networkInterfaces[0].network)')
  if [[ -z $existing ]]; then
    "${gcp[@]}" compute instances create "$vm" --zone="$zone" --subnet="$subnet" \
      --machine-type=e2-standard-2 --boot-disk-type=pd-standard --boot-disk-size=30GB \
      --image-project=ubuntu-os-cloud --image-family=ubuntu-2404-lts-amd64 \
      --no-service-account --no-scopes --tags="$tag"
  elif [[ ${existing##*/} != "$network" ]]; then
    printf 'Existing %s is on a different network. Refusing to modify it.\n' "$vm" >&2
    return 1
  fi

  wait_for_ssh

  local attempt status
  for attempt in 1 2 3; do
    if build_on_vm; then
      return 0
    else
      status=$?
    fi
    if [[ $status != 255 || $attempt == 3 ]]; then
      return "$status"
    fi
    printf 'SSH disconnected. Reconnecting to the VM build job.\n' >&2
    wait_for_ssh
  done
}

build_on_vm() {
  "${ssh_vm[@]}" --command="bash -s -- $commit" -- \
    -o ServerAliveInterval=30 -o ServerAliveCountMax=3 <<'REMOTE'
set -euo pipefail
commit=$1
unit="flow-mcp-build-$commit.service"
job_dir="$HOME/.local/state/flow-mcp-build"
umask 077
mkdir -p "$job_dir"
bootstrap="$job_dir/bootstrap-$commit.sh"
staged=$(mktemp "$job_dir/bootstrap.XXXXXXXX")
trap 'rm -f "$staged"' EXIT
cat > "$staged" <<'BUILD'
set -euo pipefail
commit=$1
source_dir="$HOME/.local/src/flow-mcp"
state=/var/lib/flow-mcp
run_user=$(id -un)
run_group=$(id -gn)

sudo apt-get update
sudo apt-get install -y ca-certificates curl gnupg git build-essential pkg-config \
  libssl-dev nodejs npm openssl xvfb x11-utils x11vnc

if ! sudo swapon --show=NAME --noheadings | grep -Fxq /swapfile; then
  if [[ ! -e /swapfile ]]; then
    sudo install -m 0600 /dev/null /swapfile
    sudo fallocate -l 4G /swapfile
  fi
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile
  sudo swapon /swapfile
fi
if ! grep -Eq '^/swapfile[[:space:]]' /etc/fstab; then
  printf '/swapfile none swap sw 0 0\n' | sudo tee -a /etc/fstab >/dev/null
fi

if ! command -v google-chrome-stable >/dev/null; then
  curl -fsSL https://dl.google.com/linux/linux_signing_key.pub |
    sudo gpg --batch --yes --dearmor -o /usr/share/keyrings/flow-google-chrome.gpg
  printf '%s\n' 'deb [arch=amd64 signed-by=/usr/share/keyrings/flow-google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main' |
    sudo tee /etc/apt/sources.list.d/google-chrome.list >/dev/null
  sudo apt-get update
  sudo apt-get install -y google-chrome-stable
fi

if [[ ! -x "$HOME/.cargo/bin/rustup" ]]; then
  curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs |
    sh -s -- -y --profile minimal --default-toolchain stable
fi
export PATH="$HOME/.cargo/bin:$PATH"

mkdir -p "$source_dir"
if [[ ! -d "$source_dir/.git" ]]; then
  git init "$source_dir"
fi
cd "$source_dir"
git fetch --depth=1 https://github.com/afogel/flow-mcp.git "$commit"
git checkout --detach FETCH_HEAD
test "$(git rev-parse HEAD)" = "$commit"
npm ci
cargo xtask contracts
cargo build --release --locked
sudo install -m 0755 target/release/flow-mcp /usr/local/bin/flow-mcp

sudo install -d -m 0700 /etc/flow-mcp
sudo install -d -m 0700 -o "$run_user" -g "$run_group" "$state"
if ! sudo test -s /etc/flow-mcp/server.env; then
  sudo bash -c 'umask 077; printf "FLOW_MCP_HTTP_TOKEN=%s\n" "$(openssl rand -hex 32)" > /etc/flow-mcp/server.env'
fi

sudo tee /etc/systemd/system/flow-xvfb.service >/dev/null <<EOF
[Unit]
Description=Virtual display for Google Flow Chrome
[Service]
User=$run_user
ExecStart=/usr/bin/Xvfb :1 -screen 0 1280x860x24 -nolisten tcp
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF

sudo tee /etc/systemd/system/flow-mcp.service >/dev/null <<EOF
[Unit]
Description=Google Flow MCP
After=network-online.target flow-xvfb.service
Wants=network-online.target
Requires=flow-xvfb.service
[Service]
User=$run_user
Environment=DISPLAY=:1
Environment=FLOW_MCP_HOME=$state
EnvironmentFile=/etc/flow-mcp/server.env
ExecStartPre=/usr/bin/xdpyinfo -display :1
ExecStart=/usr/local/bin/flow-mcp --browser-idle-secs 120 serve --http 0.0.0.0:8765
StandardOutput=journal
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now flow-xvfb.service
/usr/local/bin/flow-mcp --version
BUILD
mv -f "$staged" "$bootstrap"

substate=$(sudo systemctl show "$unit" --property=SubState --value || true)
case "$substate" in
  running|start|start-pre|start-post|exited) ;;
  *)
    sudo systemctl reset-failed "$unit" 2>/dev/null || true
    sudo systemd-run --unit="$unit" --uid="$(id -un)" --setenv="HOME=$HOME" \
      --property=Type=exec --property=RemainAfterExit=yes /bin/bash "$bootstrap" "$commit"
    ;;
esac

printf 'Waiting for VM build job %s\n' "$unit"
while true; do
  substate=$(sudo systemctl show "$unit" --property=SubState --value)
  case "$substate" in
    exited)
      sudo journalctl -u "$unit" -n 30 --no-pager
      exit 0
      ;;
    failed|dead)
      sudo journalctl -u "$unit" -n 60 --no-pager
      exit 1
      ;;
  esac
  sleep 10
done
REMOTE
}


verify_mcp() {
  "${ssh_vm[@]}" --command='bash -s' <<'REMOTE'
set -euo pipefail
url=http://127.0.0.1:8765/mcp
for attempt in {1..20}; do
  code=$(curl -s -o /dev/null -w '%{http_code}' "$url") || true
  if [[ $code == 403 ]]; then break; fi
  if [[ $attempt == 20 ]]; then
    printf 'MCP did not return the expected 403 for an unauthenticated request (last status: %s).\n' "$code" >&2
    sudo systemctl status flow-mcp.service --no-pager
    exit 1
  fi
  sleep 3
done
sudo bash -s <<'PROBE'
set -euo pipefail
source /etc/flow-mcp/server.env
printf 'header = "Authorization: Bearer %s"\n' "$FLOW_MCP_HTTP_TOKEN" |
  curl --config - --fail --silent --show-error --max-time 45 \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    --data '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"flow-mcp-gce-check","version":"1"}}}' \
    http://127.0.0.1:8765/mcp |
  grep '"serverInfo"'
PROBE
REMOTE
}

case "$action" in
  provision)
    provision
    ;;
  login)
    vnc_port=${FLOW_MCP_VNC_PORT:-15900}
    if ! [[ $vnc_port =~ ^[1-9][0-9]{0,4}$ ]] || (( vnc_port > 65535 )); then
      printf 'FLOW_MCP_VNC_PORT must be a port number from 1 through 65535.\n' >&2
      exit 2
    fi
    printf 'When the VNC password appears below, open vnc://127.0.0.1:%s in Screen Sharing.\n' "$vnc_port"
    "${ssh_vm[@]}" --command='bash -s' -- \
      -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
      -o ExitOnForwardFailure=yes -L "127.0.0.1:$vnc_port:127.0.0.1:5900" <<'REMOTE'
set -euo pipefail
export DISPLAY=:1 FLOW_MCP_HOME=/var/lib/flow-mcp
sudo systemctl stop flow-mcp.service

# A disconnected SSH session can leave an earlier setup login holding the lock.
# Restrict recovery to this user's setup command with this exact state directory.
while IFS= read -r old_pid; do
  if ! grep -zFxq "FLOW_MCP_HOME=$FLOW_MCP_HOME" "/proc/$old_pid/environ" 2>/dev/null; then
    continue
  fi
  printf 'Stopping the previous Flow MCP login (PID %s).\n' "$old_pid"
  kill -TERM "$old_pid" 2>/dev/null || true
  for _ in {1..20}; do
    if ! kill -0 "$old_pid" 2>/dev/null; then
      break
    fi
    sleep 0.25
  done
  if kill -0 "$old_pid" 2>/dev/null; then
    printf 'Previous Flow MCP login (PID %s) has not exited.\n' "$old_pid" >&2
    exit 1
  fi
done < <(pgrep -u "$(id -u)" -f '^/usr/local/bin/flow-mcp login --timeout 900$' || true)

umask 077
password_file=$(mktemp)
vnc_pid=
login_pid=
cleanup_login() {
  if [[ -n $login_pid ]]; then kill "$login_pid" 2>/dev/null || true; fi
  if [[ -n $vnc_pid ]]; then kill "$vnc_pid" 2>/dev/null || true; fi
  rm -f "$password_file"
}
trap cleanup_login EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
vnc_password=$(openssl rand -hex 4)
printf '%s\n' "$vnc_password" > "$password_file"
x11vnc -display "$DISPLAY" -localhost -forever -passwdfile "rm:$password_file" -rfbport 5900 &
vnc_pid=$!
printf '\nTemporary VNC password: %s\n\n' "$vnc_password"
unset vnc_password
/usr/local/bin/flow-mcp login --timeout 900 &
login_pid=$!
if wait "$login_pid"; then
  login_pid=
else
  status=$?
  login_pid=
  exit "$status"
fi
REMOTE
    ;;
  finish)
    "${ssh_vm[@]}" --command='bash -s' <<'REMOTE'
set -euo pipefail
sudo systemctl stop flow-mcp.service
DISPLAY=:1 FLOW_MCP_HOME=/var/lib/flow-mcp /usr/local/bin/flow-mcp doctor
sudo systemctl enable --now flow-mcp.service
REMOTE
    verify_mcp
    printf '\nAntigravity IAP environment\nFLOW_MCP_IAP_PROJECT=%s\nFLOW_MCP_IAP_ZONE=%s\nFLOW_MCP_IAP_INSTANCE=%s\nFLOW_MCP_IAP_PORT=8765\n' \
      "$project" "$zone" "$vm"
    ;;
  resize)
    vm_state=$("${gcp[@]}" compute instances describe "$vm" --zone="$zone" \
      --format='value(networkInterfaces[0].network,machineType,status)')
    read -r vm_network machine status <<< "$vm_state"
    if [[ ${vm_network##*/} != "$network" ]]; then
      printf 'Existing %s is on a different network. Refusing to resize it.\n' "$vm" >&2
      exit 1
    fi
    if [[ ${machine##*/} != e2-micro ]]; then
      if [[ $status != TERMINATED ]]; then
        "${gcp[@]}" compute instances stop "$vm" --zone="$zone"
      fi
      "${gcp[@]}" compute instances set-machine-type "$vm" --zone="$zone" --machine-type=e2-micro
      status=TERMINATED
    fi
    if [[ $status == TERMINATED ]]; then
      "${gcp[@]}" compute instances start "$vm" --zone="$zone"
    fi
    wait_for_ssh
    verify_mcp
    ;;
  token)
    "${ssh_vm[@]}" --command="sudo cut -d= -f2- /etc/flow-mcp/server.env"
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
