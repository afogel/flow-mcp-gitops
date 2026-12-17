# Flow MCP GitOps

Infrastructure for the separate Flow MCP Worker and its private GCE origin.
Adventure Arcade is outside this configuration.

For the existing VM and tunnel, follow the [one-time Mac runbook](docs/mac-setup.md).
For binary updates, use the [GitOps deployment workflow](docs/binary-deploy.md).

## What is managed

- `gcp/` adopts the existing VM, network, subnet, and IAP firewall and defines the Secret Manager containers.
- `cloudflare/` looks up the existing `flow-mcp-private` tunnel by UUID and manages a single-port VPC Service, Worker, and Access application. The production hostname is disabled by default and preview URLs stay disabled.
- `vm/` contains the pinned build and login bootstrap, connector installer, and reversible loopback binding.
- Pull requests run validation. Deployment requires a reviewed Terraform plan and a manual apply from an authenticated machine.

## Bootstrap deployment configuration

Create a private copy of `scripts/deployment-config.example.json` as `deployment-config.json` and fill in the real deployment values. Set `FLOW_SECRETS_PROJECT` in your authenticated operator shell to the project that holds the deployment configuration secret. This is the one bootstrap input and is not checked into Git. The project whose resources Terraform manages comes from the JSON.

```sh
gcloud services enable secretmanager.googleapis.com --project="$FLOW_SECRETS_PROJECT"
gcloud secrets create flow-mcp-deployment-config \
  --project="$FLOW_SECRETS_PROJECT" --replication-policy=automatic \
  --data-file=deployment-config.json
```

Use `gcloud secrets versions add` if the configuration secret already exists. Store the local copy securely or remove it after upload. Run operator commands through `scripts/with-deployment-config.sh VERSION COMMAND ...` using the numeric version to inject the environment. The loader supplies the GCP project, zone, subnet, Cloudflare account, and hostname to Terraform and the VM scripts. These identifiers can still appear in the private Terraform plan and state as resource metadata.

## Adopt GCP

Use a private, versioned and access-controlled Terraform backend. Bootstrap the backend separately and configure it before applying the import plan. Keep backend credentials out of configuration.

Use Google application default credentials for Terraform. The desired machine type is `e2-small` in `gcp/main.tf`. Review changes there and apply the GCP Terraform plan to resize. Expect a brief stop and start. Review the import plan for unexpected changes. The VM protection flags deliberately retain the boot disk and prevent accidental deletion. Preserve the existing VM and disk. The boot disk and login profile contain live account state.

```sh
terraform -chdir=gcp init
bash scripts/with-deployment-config.sh 1 terraform -chdir=gcp plan
```

## Provision credentials

Use Google Secret Manager for the three deployment secrets. Terraform creates the empty containers. Add versions outside Terraform and use an operator with Secret Accessor on these individual secrets. The VM has no service account and receives only the two values its services need, over IAP SSH. Boot reads the root-owned files and does not fetch secrets from Google.

| Secret ID | Value |
| --- | --- |
| `flow-mcp-http-token` | The MCP bearer token |
| `flow-mcp-cloudflare-connector-token` | The token for the private tunnel connector |
| `flow-mcp-cloudflare-access-header` | The JSON object containing both Cloudflare Access service-token values |

In an authenticated operator terminal, run this in a Bash session opened with `bash scripts/with-deployment-config.sh 1 bash`. Replace the example secret ID with the chosen row from the table:

```sh
(
  set +x
  set -euo pipefail
  IFS= read -r -s -p 'Secret value: ' flow_secret
  printf '\n'
  test -n "$flow_secret"
  printf '%s' "$flow_secret" |
    gcloud secrets versions add flow-mcp-cloudflare-connector-token \
      --project="$FLOW_GCP_PROJECT" --data-file=-
)
```

Sync the two VM secrets by version number from the operator terminal. For example, if the chosen versions are both `1`:

```sh
bash scripts/with-deployment-config.sh 1 bash vm/sync-secret.sh connector 1
bash scripts/with-deployment-config.sh 1 bash vm/sync-secret.sh mcp 1
```

This stages the files without restarting either service. On the VM, activate them during deployment or rotation with `sudo systemctl restart flow-mcp-tunnel.service` and `sudo systemctl restart flow-mcp.service` after both services have been installed. For an initial connector install, use `bash vm/cloudflare-connector.sh --existing-token` inside the VM.

## Stage Cloudflare

1. Confirm the existing tunnel is healthy. If the VM connector is missing, sync its Secret Manager version and install it with `bash vm/cloudflare-connector.sh --existing-token` inside the VM.
2. Use `vm/loopback.sh` on the VM. This restarts Flow MCP and verifies that only IPv4 loopback is listening and that a missing bearer returns HTTP 403. Once applied, local access uses an SSH forwarding session over IAP instead of direct IAP to port 8765.
3. On the Mac, check IAP SSH forwarding with:
   ```sh
   bash scripts/with-deployment-config.sh 1 bash -c \
     'gcloud compute ssh flow-mcp --project="$FLOW_GCP_PROJECT" --zone="$FLOW_GCP_ZONE" --tunnel-through-iap -- -N -L 18765:127.0.0.1:8765'
   ```
   In another terminal, `curl -i http://127.0.0.1:18765/mcp` should return HTTP 403 without the MCP token. Set the GCP variable `mcp_loopback_ready=true` only after verifying that path. That change removes port 8765 from the ingress rule.
4. Create a dedicated Cloudflare Access service token with an expiry in Zero Trust. Copy the example TFVars to `cloudflare/terraform.tfvars` and insert only the non-secret tunnel and policy-token identifiers. The loader supplies the account and hostname. Authenticate Terraform with an account-scoped API token supplied outside the repo. Do not use a Terraform service token resource or connector-token data source.
5. Plan and apply the Cloudflare stack through the same loader with `publish=false`. Confirm the registered VPC service points to the existing tunnel and only `127.0.0.1:8765`. Confirm the Access application uses a Service Auth policy that permits only the dedicated token. Enable `publish` in a reviewed follow-up plan.
6. Test without credentials, with Access alone, and with the MCP bearer alone. All three must fail. Test the authenticated MCP handshake with both. Revert `publish=false` if any negative test succeeds or the authorized check fails.

## Antigravity and credentials

Set project-scoped `FLOW_MCP_URL` to the Cloudflare stack’s `mcp_url` output after publication. Remove the four `FLOW_MCP_IAP_*` variables from that project. Use hostname-scoped project Network Secrets for all three headers:

| Header | Format |
| --- | --- |
| `CF-Access-Client-Id` | The `cf-access-client-id` field from the Access secret |
| `CF-Access-Client-Secret` | The `cf-access-client-secret` field from the Access secret |
| `Authorization` | `Bearer ` followed by the Flow MCP token |

The HTTPS client must allow the network proxy to inject all three headers. Remove any old shell copy of the bearer after verifying the new configuration. Start a fresh Antigravity Remote session and list Flow projects before using write tools.

Keep bearer tokens, Cloudflare credentials, Terraform state, saved plans, and the Chrome profile out of Git. Enter the two Access values and current MCP bearer into Antigravity Network Secrets through its credential panel. Restrict VM state and credentials to their service users as configured by the installers. To disable remote access, turn off the Worker subdomain. Revoke its dedicated Access token if it is exposed.

Resizes keep the persistent disk and both enabled systemd services. A replacement with a fresh disk needs connector setup and a fresh Flow sign-in. VM boot disk snapshots must be protected as credential-bearing data.
