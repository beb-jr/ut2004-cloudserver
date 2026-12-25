output "project_id" {
  description = "GCP project ID."
  value       = var.project_id
}

output "region" {
  description = "GCP region."
  value       = var.region
}

output "zone" {
  description = "GCP zone."
  value       = var.zone
}

output "instance_name" {
  description = "Compute Engine instance name."
  value       = google_compute_instance.ut2004.name
}

output "assets_bucket" {
  description = "Private GCS bucket for UT2004 base assets and mods."
  value       = google_storage_bucket.assets.name
}

output "redirect_port" {
  description = "TCP port serving compressed .uz2 fast-download redirect files."
  value       = var.redirect_port
}

output "enable_query_port" {
  description = "Whether UDP 7778 query port is open externally for UT2004 Favorites browser pings."
  value       = var.enable_query_port
}

output "dns_hostname" {
  description = "Configured Dynamic DNS hostname (empty if using ephemeral IP directly)."
  value       = local.effective_dns_hostname
}

output "webadmin_username" {
  description = "UT2004 WebAdmin username."
  value       = var.webadmin_username
}

output "webadmin_password" {
  description = "UT2004 WebAdmin / in-game admin password."
  value       = local.effective_admin_pass
  sensitive   = true
}

output "game_password" {
  description = "UT2004 player join password."
  value       = var.game_password
  sensitive   = true
}

output "start_command" {
  description = "Command to start the server VM on demand."
  value       = "gcloud compute instances start ${google_compute_instance.ut2004.name} --zone=${var.zone} --project=${var.project_id}"
}

output "stop_command" {
  description = "Command to stop the server VM when done playing."
  value       = "gcloud compute instances stop ${google_compute_instance.ut2004.name} --zone=${var.zone} --project=${var.project_id}"
}

output "webadmin_tunnel_command" {
  description = "Command to open an IAP SSH tunnel to WebAdmin (http://127.0.0.1:8080/ServerAdmin)."
  value       = "gcloud compute ssh ${google_compute_instance.ut2004.name} --zone=${var.zone} --project=${var.project_id} --tunnel-through-iap --ssh-flag=\"-L\" --ssh-flag=\"127.0.0.1:8080:127.0.0.1:8080\" --command=\"echo 'WebAdmin tunnel open! Press Ctrl+C to close.'; exec sleep infinity\""
}
