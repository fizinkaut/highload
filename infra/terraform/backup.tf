# Independent of the GKE location. Keep this state when rebuilding the site.
data "google_project" "backup" {
  count      = var.env == "prod" ? 1 : 0
  project_id = var.project
}

resource "google_storage_bucket" "backup" {
  count                       = var.env == "prod" ? 1 : 0
  name                        = "${var.project}-chess-dr-eu1"
  location                    = "EUROPE-WEST1"
  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false

  soft_delete_policy {
    retention_duration_seconds = 604800
  }

  lifecycle {
    prevent_destroy = true
    precondition {
      condition     = lower(var.region) != "europe-west1"
      error_message = "The primary site must be outside the backup region."
    }
  }
}

resource "google_storage_bucket_iam_member" "crdb" {
  count  = var.env == "prod" ? 1 : 0
  bucket = google_storage_bucket.backup[0].name
  role   = "roles/storage.objectAdmin"
  member = "principal://iam.googleapis.com/projects/${data.google_project.backup[0].number}/locations/global/workloadIdentityPools/${var.project}.svc.id.goog/subject/ns/data/sa/crdb-backup"
  depends_on = [google_container_cluster.chess]
}

output "backup_bucket" {
  value = one(google_storage_bucket.backup[*].name)
}
