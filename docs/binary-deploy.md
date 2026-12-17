# Deploy the Flow MCP binary

The deploy workflow updates the existing VM through IAP. Terraform remains responsible for infrastructure. A release changes the binary at `/usr/local/bin/flow-mcp` and restarts its service. It preserves the Chrome profile, systemd configuration, firewall, and Cloudflare setup.

## One-time deployment access

Create the GitHub environment `flow-mcp-production` and restrict deployment to `main`. Use required approval if available for your GitHub plan. GitHub Actions must have hosted runner capacity.

Configure [Google Cloud Workload Identity Federation for GitHub Actions](https://cloud.google.com/iam/docs/workload-identity-federation-with-deployment-pipelines) with a dedicated service account. Give that identity only these permissions:

| Resource | Access |
| --- | --- |
| The deployment service account | Workload Identity User for the federated repository identity |
| Deployment configuration secret | Secret Accessor on `flow-mcp-deployment-config` |
| The Flow MCP VM | OS Admin Login, and IAP Tunnel Resource Accessor restricted to TCP 22 |
| Deployment project | `compute.projects.get` in a custom role for the CLI |

Restrict the GitHub OIDC provider to the numeric repository ID, this workflow's main-branch ref, and the production environment. The condition below is an example for this repository. Replace `REPOSITORY_ID` with the repository's numeric ID from `gh api repos/afogel/flow-mcp-gitops --jq .id`.

```text
assertion.repository_id == 'REPOSITORY_ID' &&
assertion.ref == 'refs/heads/main' &&
assertion.workflow_ref == 'afogel/flow-mcp-gitops/.github/workflows/deploy-flow-mcp.yml@refs/heads/main' &&
assertion.environment == 'flow-mcp-production'
```

Use `google.subject=assertion.sub,attribute.repository_id=assertion.repository_id` for the attribute mapping. Use the repository ID principal set in the workload identity pool for the service-account binding. Use a dedicated pool for this deployment so unrelated providers can't match the same binding.

Enable [OS Login](https://cloud.google.com/compute/docs/oslogin/set-up-oslogin) on the Flow MCP VM after verifying that your operator account has OS Login and IAP access. Enabling OS Login replaces SSH keys managed through VM metadata, so keep an existing operator session open and test a separate Mac SSH connection. The deployment service account can administer this VM to install the binary. It needs no access to the MCP bearer in Secret Manager, Cloudflare credentials, or keys for other VMs.

Set these secrets and variable in the `flow-mcp-production` GitHub environment (using secrets keeps GCP identifiers masked in public workflow logs):

| Name | Type | Value |
| --- | --- | --- |
| `FLOW_GCP_WIF_PROVIDER` | Secret | Full workload identity provider resource name |
| `FLOW_GCP_DEPLOYER` | Secret | Deployment service account email |
| `FLOW_SECRETS_PROJECT` | Secret | Project holding the deployment configuration secret |
| `FLOW_CONFIG_VERSION` | Variable | Numeric version of the deployment configuration secret |

## Release an update

1. Review and merge the Flow MCP change in the source fork. Updating the source fork alone does not deploy it.
2. Update `deploy/flow-mcp.sha` with the full reviewed commit SHA from the fork's `main`, and merge that change into this repository.
3. Run **Actions → Deploy Flow MCP → Run workflow** on `main`. The build uses a GitHub-hosted Ubuntu runner. The deployment verifies the upload, checks the current service, replaces the binary atomically, then checks the new service with an authenticated MCP handshake. A failed restart or handshake restores the previous binary.

After the workflow passes, list projects once in Antigravity to verify the full HTTPS path. To roll back a healthy release manually, revert the source pin and rerun the workflow.
