terraform {
  required_version = ">= 1.8, < 2.0"
  backend "gcs" {}
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.0"
    }
  }
}

variable "machine_type" {
  type    = string
  default = "e2-micro"
  validation {
    condition     = contains(["e2-micro", "e2-small", "e2-medium", "e2-standard-2"], var.machine_type)
    error_message = "Choose one of the E2 sizes used by this deployment."
  }
}

variable "mcp_loopback_ready" {
  description = "Set after the VM-side loopback change and IAP SSH forwarding have been verified."
  type        = bool
  default     = false
}

variable "project_id" { type = string }
variable "zone" { type = string }
variable "subnet_cidr" { type = string }

locals {
  project = var.project_id
  region  = replace(var.zone, "/-[a-z]$/", "")
  zone    = var.zone
  tag     = "flow-mcp-iap"
}

provider "google" {
  project = local.project
  region  = local.region
  zone    = local.zone
}

resource "google_compute_network" "flow" {
  name                    = "flow-mcp-net"
  auto_create_subnetworks = false

  lifecycle {
    prevent_destroy = true
  }
}

resource "google_compute_subnetwork" "flow" {
  name          = "flow-mcp-${local.region}"
  region        = local.region
  network       = google_compute_network.flow.id
  ip_cidr_range = var.subnet_cidr

  lifecycle {
    prevent_destroy = true
  }
}

resource "google_compute_firewall" "iap" {
  name          = "flow-mcp-allow-iap"
  network       = google_compute_network.flow.id
  direction     = "INGRESS"
  priority      = 900
  source_ranges = ["35.235.240.0/20"]
  target_tags   = [local.tag]

  allow {
    protocol = "tcp"
    ports    = var.mcp_loopback_ready ? ["22"] : ["22", "8765"]
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "google_compute_instance" "flow" {
  name                      = "flow-mcp"
  zone                      = local.zone
  machine_type              = var.machine_type
  tags                      = [local.tag]
  allow_stopping_for_update = true
  deletion_protection       = true

  boot_disk {
    auto_delete = false
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      size  = 30
      type  = "pd-standard"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.flow.id
    access_config {}
  }

  lifecycle {
    prevent_destroy = true
    # Adopt the existing disk and other console-created instance metadata.
    ignore_changes = [boot_disk[0].initialize_params, metadata, labels]
  }
}
