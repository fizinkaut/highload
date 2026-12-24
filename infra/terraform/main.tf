terraform {
  required_version = ">= 1.10.0, < 2.0.0"
  backend "gcs" {}
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "6.35.0"
    }
  }
}

variable "project" { type = string }
variable "env" { type = string }
variable "region" { type = string }
variable "zones" { type = list(string) }
variable "machine" { type = string }
variable "nodes_per_zone" { type = number }
variable "subnet" { type = string }
variable "pods" { type = string }
variable "services" { type = string }

provider "google" {
  project = var.project
  region  = var.region
}

locals {
  name = "chess-${var.env}"
}

resource "google_compute_network" "vpc" {
  name                    = local.name
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "cluster" {
  name                     = local.name
  region                   = var.region
  network                  = google_compute_network.vpc.id
  ip_cidr_range            = var.subnet
  private_ip_google_access = true
  secondary_ip_range {
    range_name    = "pods"
    ip_cidr_range = var.pods
  }
  secondary_ip_range {
    range_name    = "services"
    ip_cidr_range = var.services
  }
}

resource "google_compute_router" "router" {
  name    = local.name
  network = google_compute_network.vpc.id
  region  = var.region
}

resource "google_compute_router_nat" "egress" {
  name                               = local.name
  router                             = google_compute_router.router.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"
  subnetwork {
    name                    = google_compute_subnetwork.cluster.id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }
}

resource "google_compute_address" "ingress" {
  name         = "${local.name}-ingress"
  address_type = "EXTERNAL"
  region       = var.region
}

resource "google_container_cluster" "chess" {
  name                     = local.name
  location                 = length(var.zones) == 1 ? var.zones[0] : var.region
  node_locations           = var.zones
  network                  = google_compute_network.vpc.id
  subnetwork               = google_compute_subnetwork.cluster.id
  remove_default_node_pool = true
  initial_node_count       = 1
  deletion_protection      = true
  release_channel { channel = "REGULAR" }
  ip_allocation_policy {
    cluster_secondary_range_name  = "pods"
    services_secondary_range_name = "services"
  }
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
    master_ipv4_cidr_block  = "172.20.0.0/28"
  }
  addons_config {
    gce_persistent_disk_csi_driver_config { enabled = true }
  }
  workload_identity_config {
    workload_pool = "${var.project}.svc.id.goog"
  }
  depends_on = [google_compute_router_nat.egress]
}

resource "google_container_node_pool" "primary" {
  name           = "chess-workers"
  cluster        = google_container_cluster.chess.name
  location       = google_container_cluster.chess.location
  node_locations = var.zones
  node_count     = var.nodes_per_zone
  node_config {
    machine_type = var.machine
    disk_type    = "pd-balanced"
    disk_size_gb = 100
    oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]
    workload_metadata_config { mode = "GKE_METADATA" }
  }
  management {
    auto_repair  = true
    auto_upgrade = true
  }
}

output "ingress_ip" { value = google_compute_address.ingress.address }
output "cluster_name" { value = google_container_cluster.chess.name }
