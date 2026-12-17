#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."

for program in gcloud terraform python3; do
  if ! command -v "$program" >/dev/null; then
    printf 'Install %s before running this setup.\n' "$program" >&2
    exit 1
  fi
done
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else "Python 3.10 or newer is required.")'

secret_version() {
  local name
  name=$(gcloud secrets versions list "$1" --project="$2" \
    --filter='state=ENABLED' --sort-by='~createTime' --limit=1 --format='value(name)')
  printf '%s\n' "${name##*/}"
}

if [[ "${1:-}" != --configured ]]; then
  project_default=$(gcloud config get-value project 2>/dev/null || true)
  if [[ $project_default == '(unset)' ]]; then project_default=; fi
  read -r -p "GCP project holding Flow MCP [$project_default]: " project
  export FLOW_SECRETS_PROJECT="${project:-$project_default}"
  if [[ ! $FLOW_SECRETS_PROJECT =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]]; then
    printf 'Enter the GCP project ID.\n' >&2
    exit 2
  fi

  gcloud services enable secretmanager.googleapis.com --project="$FLOW_SECRETS_PROJECT"
  if ! gcloud secrets describe flow-mcp-deployment-config --project="$FLOW_SECRETS_PROJECT" >/dev/null 2>&1; then
    gcloud secrets create flow-mcp-deployment-config --project="$FLOW_SECRETS_PROJECT" \
      --replication-policy=automatic
  fi
  version=$(secret_version flow-mcp-deployment-config "$FLOW_SECRETS_PROJECT")
  if [[ -z $version ]]; then
    zone=$(gcloud compute instances list --project="$FLOW_SECRETS_PROJECT" \
      --filter='name=flow-mcp' --format='value(zone.basename())')
    if [[ ! $zone =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]]; then
      printf 'Expected exactly one existing VM named flow-mcp.\n' >&2
      exit 1
    fi
    region=${zone%-*}
    subnet=$(gcloud compute networks subnets describe "flow-mcp-$region" \
      --project="$FLOW_SECRETS_PROJECT" --region="$region" --format='value(ipCidrRange)')
    read -r -p 'Cloudflare account ID for the private tunnel: ' cf_account
    read -r -p 'Dedicated Worker hostname (hostname only): ' worker_host
    if [[ ! $cf_account =~ ^[0-9a-f]{32}$ || ! $worker_host =~ ^flow-mcp\.[a-z0-9][a-z0-9-]*\.workers\.dev$ ]]; then
      printf 'Use a 32-character account ID and flow-mcp.<account-subdomain>.workers.dev.\n' >&2
      exit 2
    fi
    printf '%s\n' "$FLOW_SECRETS_PROJECT" "$zone" "$subnet" "$cf_account" "$worker_host" |
      python3 -c 'import json,sys; print(json.dumps(dict(zip(
        ["project_id","zone","subnet_cidr","cloudflare_account_id","worker_hostname"],
        sys.stdin.read().splitlines(), strict=True))))' |
      gcloud secrets versions add flow-mcp-deployment-config \
        --project="$FLOW_SECRETS_PROJECT" --data-file=-
    version=$(secret_version flow-mcp-deployment-config "$FLOW_SECRETS_PROJECT")
  fi
  exec bash scripts/with-deployment-config.sh "$version" bash scripts/mac-setup.sh --configured
fi

printf 'Checking Google application default credentials for Terraform.\n'
if ! gcloud auth application-default print-access-token >/dev/null 2>&1; then
  gcloud auth application-default login
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/flow-mcp-setup.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
if [[ -e gcp/terraform.tfstate || -e cloudflare/terraform.tfstate ]]; then
  printf 'Local Terraform state exists. Migrate it to the GCS backend before continuing.\n' >&2
  exit 1
fi

bucket="gs://$FLOW_GCP_PROJECT-flow-mcp-tfstate"
if ! gcloud storage buckets describe "$bucket" --project="$FLOW_GCP_PROJECT" >/dev/null 2>&1; then
  gcloud storage buckets create "$bucket" --project="$FLOW_GCP_PROJECT" \
    --location="${FLOW_GCP_ZONE%-*}" --uniform-bucket-level-access --public-access-prevention
fi
project_number=$(gcloud projects describe "$FLOW_GCP_PROJECT" --format='value(projectNumber)')
gcloud storage buckets describe "$bucket" --project="$FLOW_GCP_PROJECT" --format=json |
  python3 -c 'import json,sys; b=json.load(sys.stdin); n=b.get("projectNumber", b.get("project_number")); sys.exit(0 if str(n)==sys.argv[1] else "State bucket ownership could not be verified.")' "$project_number"
gcloud storage buckets update "$bucket" --project="$FLOW_GCP_PROJECT" \
  --versioning --uniform-bucket-level-access --public-access-prevention

for stack in gcp cloudflare; do
  terraform -chdir="$stack" init -input=false -reconfigure \
    -backend-config="bucket=${bucket#gs://}" -backend-config="prefix=flow-mcp/$stack"
  terraform -chdir="$stack" validate
done

apply_reviewed_plan() {
  local stack=$1
  local prompt=$2
  local approval
  terraform -chdir="$stack" show -json "$work/$stack.tfplan" |
    python3 -c 'import json,sys
plan = json.load(sys.stdin)
for resource in plan.get("resource_changes", []):
    if "delete" in resource["change"]["actions"]:
        sys.exit("Plan would delete or replace " + resource["address"] + ". Review state before applying.")'
  read -r -p "$prompt Type apply to proceed: " approval
  [[ $approval == apply ]] || { printf 'Stopped before applying the plan.\n' >&2; exit 1; }
  terraform -chdir="$stack" apply "$work/$stack.tfplan"
}

vm_args=(--project="$FLOW_GCP_PROJECT" --zone="$FLOW_GCP_ZONE")
ssh_vm=(gcloud compute ssh flow-mcp "${vm_args[@]}" --tunnel-through-iap --quiet)
export TF_VAR_machine_type
TF_VAR_machine_type=$(gcloud compute instances describe flow-mcp "${vm_args[@]}" \
  --format='value(machineType.basename())')
state=$(gcloud compute instances describe flow-mcp "${vm_args[@]}" --format='value(status)')
case "$state" in
  RUNNING) ;;
  TERMINATED) gcloud compute instances start flow-mcp "${vm_args[@]}" ;;
  *) printf 'Expected the VM to be running or stopped. Current status: %s\n' "$state" >&2; exit 1 ;;
esac

# Match the current IAP firewall during adoption so a rerun cannot reopen MCP ingress.
export TF_VAR_mcp_loopback_ready
TF_VAR_mcp_loopback_ready=$(gcloud compute firewall-rules describe flow-mcp-allow-iap \
  --project="$FLOW_GCP_PROJECT" --format=json |
  python3 -c 'import json,sys
rule = json.load(sys.stdin)
ports = {p for a in rule.get("allowed", []) if a.get("IPProtocol", a.get("ip_protocol")) == "tcp" for p in a.get("ports", [])}
if ports not in ({"22"}, {"22", "8765"}):
    sys.exit("Unexpected existing IAP firewall rule. Review it before continuing.")
print("true" if ports == {"22"} else "false")')
terraform -chdir=gcp plan -out="$work/gcp.tfplan"
apply_reviewed_plan gcp 'Review the import plan for the existing VM, disk, network, and firewall.'

mcp_version=$(secret_version flow-mcp-http-token "$FLOW_GCP_PROJECT")
if [[ -z $mcp_version ]]; then
  printf 'Saving the bearer already configured on the existing VM.\n'
  current_mcp=$("${ssh_vm[@]}" --command='sudo -n cut -d= -f2- /etc/flow-mcp/server.env' -- -T)
  if [[ ! $current_mcp =~ ^[A-Za-z0-9_+/=-]+$ || ${#current_mcp} -lt 24 || ${#current_mcp} -gt 4096 ]]; then
    printf 'Could not read the existing Flow MCP bearer safely.\n' >&2
    exit 1
  fi
  printf '%s' "$current_mcp" | gcloud secrets versions add flow-mcp-http-token \
    --project="$FLOW_GCP_PROJECT" --data-file=-
  unset current_mcp
fi
mcp_version=$(secret_version flow-mcp-http-token "$FLOW_GCP_PROJECT")

read -r -p 'Cloudflare Zero Trust team name: ' TF_VAR_access_team
read -r -s -p 'Cloudflare account API token: ' CLOUDFLARE_API_TOKEN
printf '\n'
test -n "$CLOUDFLARE_API_TOKEN"
export TF_VAR_access_team CLOUDFLARE_API_TOKEN
cloudflare_metadata=$(python3 scripts/cloudflare-setup.py stage)
metadata() {
  printf '%s' "$cloudflare_metadata" |
    python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"
}
export TF_VAR_tunnel_id TF_VAR_access_service_token_id
TF_VAR_tunnel_id=$(metadata tunnel_id)
TF_VAR_access_service_token_id=$(metadata access_service_token_id)
connector_version=$(metadata connector_version)

bash vm/sync-secret.sh mcp "$mcp_version"
bash vm/sync-secret.sh connector "$connector_version"
"${ssh_vm[@]}" --command='bash -s -- --existing-token' -- -T < vm/cloudflare-connector.sh
if "${ssh_vm[@]}" --command='sudo -n test -f /etc/systemd/system/flow-mcp.service.d/50-private-origin.conf' -- -T; then
  "${ssh_vm[@]}" --command='sudo -n systemctl restart flow-mcp.service' -- -T
else
  "${ssh_vm[@]}" --command='bash -s' -- -T < vm/loopback.sh
fi

# Check the loopback connection through the same SSH/IAP path used by the operator.
"${ssh_vm[@]}" --command='bash -s' -- -T <<'REMOTE'
set -euo pipefail
ss -H -ltn 'sport = :8765' |
  awk 'NF { n++; if ($4 != "127.0.0.1:8765") bad=1 } END { exit n != 1 || bad }'
test "$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:8765/mcp)" = 403
sudo -n systemctl is-active flow-mcp.service flow-mcp-tunnel.service
REMOTE

if [[ $TF_VAR_mcp_loopback_ready == false ]]; then
  export TF_VAR_mcp_loopback_ready=true
  terraform -chdir=gcp plan -out="$work/gcp.tfplan"
  apply_reviewed_plan gcp 'Review the change limiting IAP firewall ingress to SSH.'
fi

terraform -chdir=cloudflare plan -var=publish=false -out="$work/cloudflare.tfplan"
apply_reviewed_plan cloudflare 'Review Cloudflare Access, the private VPC Service, and disabled production and preview routes.'
terraform -chdir=cloudflare plan -var=publish=true -out="$work/cloudflare.tfplan"
apply_reviewed_plan cloudflare 'Review enabling the dedicated workers.dev hostname behind Cloudflare Access.'

if ! python3 scripts/cloudflare-setup.py verify; then
  printf 'Verification failed. Disabling the Worker hostname.\n' >&2
  terraform -chdir=cloudflare plan -var=publish=false \
    -target=cloudflare_workers_script_subdomain.flow -out="$work/disable.tfplan"
  terraform -chdir=cloudflare show -json "$work/disable.tfplan" |
    python3 -c 'import json,sys
updates = [r for r in json.load(sys.stdin).get("resource_changes", []) if r["change"]["actions"] not in (["no-op"], ["read"])]
if not all(r["address"] == "cloudflare_workers_script_subdomain.flow" and r["change"]["actions"] == ["update"] and r["change"]["after"]["enabled"] is False for r in updates):
    sys.exit("Rollback plan is unexpected. Disable the Worker hostname in Cloudflare now.")'
  terraform -chdir=cloudflare apply "$work/disable.tfplan"
  printf 'The Worker hostname was disabled. Antigravity settings were not changed.\n' >&2
  exit 1
fi

printf '\nFLOW_MCP_URL=%s\n' "$(terraform -chdir=cloudflare output -raw mcp_url)"
printf 'Both authorization gates passed. Finish the Antigravity credentials in docs/mac-setup.md.\n'
