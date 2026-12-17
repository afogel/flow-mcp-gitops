resource "google_project_service" "secret_manager" {
  project            = local.project
  service            = "secretmanager.googleapis.com"
  disable_on_destroy = false
}

locals {
  flow_secret_ids = toset([
    "flow-mcp-http-token",
    "flow-mcp-cloudflare-connector-token",
    "flow-mcp-cloudflare-access-header",
  ])
}

resource "google_secret_manager_secret" "flow" {
  for_each  = local.flow_secret_ids
  project   = local.project
  secret_id = each.value

  replication {
    auto {}
  }

  lifecycle {
    prevent_destroy = true
  }

  depends_on = [google_project_service.secret_manager]
}
