terraform {
  required_version = ">= 1.8, < 2.0"
  backend "gcs" {}
  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = ">= 5.29.0, < 6.0"
    }
  }
}

variable "account_id" { type = string }
variable "worker_hostname" { type = string }
variable "tunnel_id" { type = string }
variable "access_service_token_id" { type = string }
variable "access_team" {
  description = "The team name in your Cloudflare Access issuer hostname."
  type        = string
  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]*$", var.access_team))
    error_message = "Enter the team name only."
  }
}
variable "publish" {
  description = "Enable production workers.dev after reviewing the Access policy."
  type        = bool
  default     = false
}

locals {
  worker_name = "flow-mcp"
  hostname    = var.worker_hostname
}

provider "cloudflare" {}

# Adopt the private connector without reading its registration token into state.
data "cloudflare_zero_trust_tunnel_cloudflared" "flow" {
  account_id = var.account_id
  tunnel_id  = var.tunnel_id
}

resource "cloudflare_connectivity_directory_service" "flow" {
  account_id = var.account_id
  name       = "flow-mcp-loopback"
  type       = "http"
  http_port  = 8765

  host = {
    ipv4 = "127.0.0.1"
    network = {
      tunnel_id = data.cloudflare_zero_trust_tunnel_cloudflared.flow.tunnel_id
    }
  }
}

resource "cloudflare_zero_trust_access_policy" "agent" {
  account_id = var.account_id
  name       = "Flow MCP Antigravity Service Auth"
  decision   = "non_identity"
  include = [{
    service_token = { token_id = var.access_service_token_id }
  }]
}

resource "cloudflare_zero_trust_access_application" "flow" {
  account_id                      = var.account_id
  name                            = "Flow MCP"
  domain                          = local.hostname
  type                            = "self_hosted"
  read_service_tokens_from_header = "X-Flow-Access"

  policies = [{
    id         = cloudflare_zero_trust_access_policy.agent.id
    precedence = 1
  }]
}

resource "cloudflare_worker" "flow" {
  account_id = var.account_id
  name       = local.worker_name
}

resource "cloudflare_worker_version" "flow" {
  account_id         = var.account_id
  worker_id          = cloudflare_worker.flow.id
  compatibility_date = "2026-12-17"
  main_module        = "index.mjs"

  modules = [{
    name         = "index.mjs"
    content_file = "${path.module}/worker/index.mjs"
    content_type = "application/javascript+module"
  }]
  bindings = [
    {
      type       = "vpc_service"
      name       = "FLOW_ORIGIN"
      service_id = cloudflare_connectivity_directory_service.flow.service_id
    },
    {
      type = "plain_text"
      name = "ACCESS_ISSUER"
      text = "https://${var.access_team}.cloudflareaccess.com"
    },
    {
      type = "plain_text"
      name = "ACCESS_AUDIENCE"
      text = cloudflare_zero_trust_access_application.flow.aud
    },
    {
      type = "plain_text"
      name = "PUBLIC_HOST"
      text = local.hostname
    }
  ]
}

resource "cloudflare_workers_deployment" "flow" {
  account_id  = var.account_id
  script_name = cloudflare_worker.flow.name
  strategy    = "percentage"
  versions = [{
    version_id = cloudflare_worker_version.flow.id
    percentage = 100
  }]
}

resource "cloudflare_workers_script_subdomain" "flow" {
  account_id       = var.account_id
  script_name      = cloudflare_worker.flow.name
  enabled          = var.publish
  previews_enabled = false
  depends_on       = [cloudflare_workers_deployment.flow]
}

output "mcp_url" {
  value = var.publish ? "https://${local.hostname}/mcp" : null
}
