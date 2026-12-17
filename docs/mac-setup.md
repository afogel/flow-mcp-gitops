# One-time Mac setup for Flow MCP

Use this runbook for the existing `flow-mcp` VM, its signed-in Chrome profile, and the `flow-mcp-private` tunnel you created. Run the commands in Mac Terminal with your usual Google Cloud login. Keep the Mac awake until setup finishes.

## 1. Install tools and open the repo

With Homebrew installed, run:

```bash
brew install gh python
brew install hashicorp/tap/terraform
gcloud version
gh auth status --hostname github.com || gh auth login --hostname github.com --git-protocol https --web
mkdir -p "$HOME/src"
cd "$HOME/src"
if [ -d flow-mcp-gitops/.git ]; then
  git -C flow-mcp-gitops pull --ff-only
else
  gh repo clone afogel/flow-mcp-gitops
fi
cd flow-mcp-gitops
```

If `gcloud version` fails, install the [Google Cloud CLI](https://cloud.google.com/sdk/docs/install) and run `gcloud auth login`. Setup uses the operator's Google Application Default Credentials for Terraform and opens browser sign-in if they are missing.

## 2. Prepare Cloudflare

In the Cloudflare account where you created `flow-mcp-private`, find the account ID, your Workers subdomain, and use that same account for the setup API token. The Worker hostname has the form `flow-mcp.<account-subdomain>.workers.dev`.

Create an [account-scoped Cloudflare API token](https://developers.cloudflare.com/fundamentals/api/get-started/create-token/) for setup. In the permissions picker, select the permissions for this one account.

| Account permission | Access |
| --- | --- |
| Workers Scripts | Edit |
| Cloudflare Tunnel | Edit |
| Access: Apps and Policies | Edit |
| Access: Service Tokens | Edit |
| Connectivity Directory Admin | Edit, or the admin permission if presented as a single choice |

The API token is for setup only. The script prompts for it without echoing. The separate Access service token that Antigravity uses has a 30-day lifetime.

## 3. Run the setup

```bash
bash scripts/mac-setup.sh
```

Enter your GCP project ID when prompted. Setup discovers the existing VM's zone and subnet and plans against the machine type in `gcp/main.tf`. It stores the deployment identifiers in Secret Manager and uses a private, versioned GCS bucket for Terraform state. It imports the existing resources and stores the existing Flow MCP bearer in Secret Manager. The tunnel connector and Flow MCP receive their credentials over IAP SSH and start automatically on boot.

Type `apply` only after reading each plan. The script permits replacing only the Worker version and deployment during staging, after checking directly with Cloudflare that both routes are disabled, and with the new resources created first. It rejects all other deletes and replacements. Expect a brief service restart and a firewall change to IAP SSH only. On the Cloudflare plans, confirm the single VPC service targets `127.0.0.1:8765`, the Access app uses the dedicated service token, and preview URLs are off. The script enables the production hostname after staging Access and disables both the production and preview routes through the Cloudflare API if the endpoint tests fail, then checks Cloudflare’s reported route state.

A successful run ends by printing `FLOW_MCP_URL=https://…/mcp` after three credential rejection tests and one successful authenticated MCP handshake. The Access-only request must reach Flow MCP and be rejected there for the missing bearer. Keep the hostname in Antigravity when you reboot or resize the same VM. A stopped VM cannot serve requests. Rebuilds that replace the boot disk need a fresh Flow sign-in.

## 4. Connect Antigravity Remote

In the target Antigravity project's **Settings → Environment**, set `FLOW_MCP_URL` to the exact URL printed by setup. Remove the four `FLOW_MCP_IAP_*` entries. If Antigravity has a network allowlist, allow the exact Worker hostname on HTTPS.

Add three **Network Secrets** scoped to that exact hostname. A network secret that injects a header is different from a shell environment variable.

| Header | Value |
| --- | --- |
| `CF-Access-Client-Id` | The Access client ID |
| `CF-Access-Client-Secret` | The Access client secret |
| `Authorization` | `Bearer ` followed by the MCP token |

On your Mac, define the clipboard helper. Enter the same GCP project ID you used during setup.

```bash
printf 'GCP project ID: '
IFS= read -r FLOW_PROJECT
copy_flow_secret() (
  set +x
  set -euo pipefail
  secret=$1
  mode=$2
  shift 2
  version=$(gcloud secrets versions list "$secret" --project="$FLOW_PROJECT" \
    --filter='state=ENABLED' --sort-by='~createTime' --limit=1 --format='value(name)')
  version=${version##*/}
  test -n "$version"
  value=$(gcloud secrets versions access "$version" --secret="$secret" --project="$FLOW_PROJECT")
  case "$mode" in
    json) printf '%s' "$value" | python3 -c 'import json, sys; sys.stdout.write(json.load(sys.stdin)[sys.argv[1]])' "$1" ;;
    raw) printf '%s%s' "${1:-}" "$value" ;;
    *) exit 2 ;;
  esac | pbcopy
)
```

Run each command separately, pasting into the matching header field before copying the next value.

```bash
copy_flow_secret flow-mcp-cloudflare-access-header json cf-access-client-id
```

```bash
copy_flow_secret flow-mcp-cloudflare-access-header json cf-access-client-secret
```

```bash
copy_flow_secret flow-mcp-http-token raw 'Bearer '
```

If the UI adds the Bearer prefix itself, omit the `'Bearer '` argument. Save all three secrets, then clear the clipboard.

```bash
printf '' | pbcopy
```

Start a fresh Antigravity Remote session and ask it to check Flow status and list projects. The HTTPS client should accept an unset shell `FLOW_MCP_HTTP_TOKEN` so the network proxy can inject `Authorization`. If your existing `flow_client.py` stops before making a request when that variable is empty, update its HTTPS path to send the request without setting `Authorization` itself. Remove any old shell copy of the bearer after confirming the network-secret setup works.

## Local recovery over IAP

For local access after setup, forward through SSH over IAP. Use the project ID you entered above.

```bash
gcloud compute ssh flow-mcp --project="$FLOW_PROJECT" --zone=us-central1-a \
  --tunnel-through-iap -- -N -L 127.0.0.1:18765:127.0.0.1:8765
```

In another Terminal window, `curl -i http://127.0.0.1:18765/mcp` should return HTTP 403 without the bearer. If you need to disable remote access immediately, disable the `workers.dev` route for the **flow-mcp** Worker in **Workers & Pages → flow-mcp → Settings → Domains & Routes**. You can also disable both routes from the repository root:

```bash
FLOW_SECRETS_PROJECT="$FLOW_PROJECT" bash scripts/with-deployment-config.sh 1 \
  python3 scripts/cloudflare-setup.py disable
```

The command prompts for the Cloudflare setup token. Replace `1` with the deployment configuration version if you have added a new version. If setup stops on an error, correct the error before rerunning the same command. Re-running the setup stages the production route as disabled while you review the plans.
