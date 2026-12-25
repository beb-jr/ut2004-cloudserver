locals {
  effective_bucket_name = var.assets_bucket_name != "" ? var.assets_bucket_name : "ut2004-assets-${random_id.bucket_suffix.hex}"
  effective_admin_pass  = var.webadmin_password != "" ? var.webadmin_password : random_password.webadmin.result

  server_env_content = join("\n", [
    "ASSETS_BUCKET=${local.effective_bucket_name}",
    "SERVER_NAME=${var.server_name}",
    "GAME_PASSWORD=${var.game_password}",
    "WEBADMIN_USERNAME=${var.webadmin_username}",
    "WEBADMIN_PASSWORD=${local.effective_admin_pass}",
    "MIN_PLAYERS=${var.min_players}",
    "MAX_PLAYERS=${var.max_players}",
    "BOT_DIFFICULTY=${var.bot_difficulty}",
    "REDIRECT_PORT=${var.redirect_port}",
    "OLDUNREAL_PATCH_URL=${var.oldunreal_patch_url}",
    "OLDUNREAL_PATCH_SHA256=${var.oldunreal_patch_sha256}",
    "START_MAP=${var.start_map}",
    "START_GAMETYPE=${var.start_gametype}",
    "EXTRA_MUTATORS=${var.extra_mutators}",
    "AUTO_ENABLE_MODS=${var.auto_enable_mods ? "true" : "false"}",
    "ENABLE_US_GEO=${var.enable_us_geo_restriction ? "true" : "false"}",
    "ENABLE_QUERY_PORT=${var.enable_query_port ? "true" : "false"}",
    "GEO_EXTRA_ALLOWED_CIDRS=${join(",", var.geo_extra_allowed_cidrs)}",
    "",
  ])

  effective_dns_hostname = (
    var.dns_hostname != "" ? var.dns_hostname : (
      var.dns_provider == "porkbun" && var.porkbun_domain != "" ? (
        var.porkbun_subdomain != "" ? "${var.porkbun_subdomain}.${var.porkbun_domain}" : var.porkbun_domain
      ) : ""
    )
  )

  # Host-only DNS env file (never passed into the UT2004 Docker container)
  dns_env_content = join("\n", [
    "DNS_PROVIDER=${var.dns_provider}",
    "DNS_HOSTNAME=${local.effective_dns_hostname}",
    "PORKBUN_DOMAIN=${var.porkbun_domain}",
    "PORKBUN_SUBDOMAIN=${var.porkbun_subdomain}",
    "PORKBUN_API_KEY=${var.porkbun_api_key}",
    "PORKBUN_SECRET_API_KEY=${var.porkbun_secret_api_key}",
    "DUCKDNS_TOKEN=${var.duckdns_token}",
    "CLOUD_DNS_MANAGED_ZONE=${var.cloud_dns_managed_zone}",
    "",
  ])
}

resource "google_project_service" "required" {
  for_each = toset([
    "compute.googleapis.com",
    "storage.googleapis.com",
    "iap.googleapis.com",
    "secretmanager.googleapis.com",
  ])

  service            = each.value
  disable_on_destroy = false
}

resource "random_id" "bucket_suffix" {
  byte_length = 4
}

# Avoid #, $, quotes, and backslashes so runtime.env stays safe for Docker Compose & INI files
resource "random_password" "webadmin" {
  length           = 20
  special          = true
  override_special = "!@%^&*()-_=+"
}

# Private GCS bucket storing the user's UT2004 base archive and optional drop-in mods
resource "google_storage_bucket" "assets" {
  name                        = local.effective_bucket_name
  location                    = var.region
  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = var.assets_force_destroy

  depends_on = [google_project_service.required]
}

# Least-privilege VM service account: read-only access to the single UT2004 assets bucket
resource "google_service_account" "ut2004_vm" {
  account_id   = "${var.instance_name}-sa"
  display_name = "UT2004 Game Server VM (read-only assets)"

  depends_on = [google_project_service.required]
}

resource "google_storage_bucket_iam_member" "vm_assets_viewer" {
  bucket = google_storage_bucket.assets.name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.ut2004_vm.email}"
}

# Store server.env and dns.env in GCP Secret Manager so credentials never reside
# in GCE instance startup-script metadata.
resource "google_secret_manager_secret" "server_env" {
  secret_id = "${var.instance_name}-server-env"

  replication {
    auto {}
  }

  depends_on = [google_project_service.required]
}

resource "google_secret_manager_secret_version" "server_env" {
  secret          = google_secret_manager_secret.server_env.id
  secret_data     = local.server_env_content
  deletion_policy = "DELETE"
}

resource "google_secret_manager_secret_iam_member" "vm_server_env_accessor" {
  secret_id = google_secret_manager_secret.server_env.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.ut2004_vm.email}"
}

resource "google_secret_manager_secret" "dns_env" {
  secret_id = "${var.instance_name}-dns-env"

  replication {
    auto {}
  }

  depends_on = [google_project_service.required]
}

resource "google_secret_manager_secret_version" "dns_env" {
  secret          = google_secret_manager_secret.dns_env.id
  secret_data     = local.dns_env_content
  deletion_policy = "DELETE"
}

resource "google_secret_manager_secret_iam_member" "vm_dns_env_accessor" {
  secret_id = google_secret_manager_secret.dns_env.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.ut2004_vm.email}"
}

resource "google_project_service" "dns" {
  count              = var.dns_provider == "cloud_dns" ? 1 : 0
  service            = "dns.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_iam_custom_role" "ut2004_dns_updater" {
  count       = var.dns_provider == "cloud_dns" ? 1 : 0
  role_id     = replace("${var.instance_name}_dns_updater", "-", "_")
  title       = "UT2004 Cloud DNS Record Updater"
  description = "Least-privilege role allowing the UT2004 VM to update DNS records without deleting zones or modifying IAM."
  permissions = [
    "dns.managedZones.get",
    "dns.resourceRecordSets.get",
    "dns.resourceRecordSets.list",
    "dns.resourceRecordSets.create",
    "dns.resourceRecordSets.update",
    "dns.changes.create",
    "dns.changes.get",
    "dns.changes.list",
  ]

  depends_on = [google_project_service.dns]
}

resource "google_dns_managed_zone_iam_member" "vm_dns_admin" {
  count        = var.dns_provider == "cloud_dns" ? 1 : 0
  project      = var.project_id
  managed_zone = var.cloud_dns_managed_zone
  role         = google_project_iam_custom_role.ut2004_dns_updater[0].id
  member       = "serviceAccount:${google_service_account.ut2004_vm.email}"

  depends_on = [google_project_service.dns]
}

# Dedicated VPC & subnet
resource "google_compute_network" "ut2004" {
  name                    = "ut2004-vpc"
  auto_create_subnetworks = false

  depends_on = [google_project_service.required]
}

resource "google_compute_subnetwork" "ut2004" {
  name          = "ut2004-subnet-${var.region}"
  region        = var.region
  network       = google_compute_network.ut2004.id
  ip_cidr_range = "10.42.0.0/24"
}

# Firewall: UT2004 game (7777/udp) and optional query (7778/udp when enable_query_port = true)
resource "google_compute_firewall" "ut2004_game" {
  name          = "allow-ut2004-game"
  network       = google_compute_network.ut2004.name
  direction     = "INGRESS"
  source_ranges = var.allowed_client_cidrs
  target_tags   = ["ut2004-server"]

  allow {
    protocol = "udp"
    ports    = var.enable_query_port ? ["7777-7778"] : ["7777"]
  }
}

# Firewall: Isolated read-only .uz2 HTTP fast-download redirect
resource "google_compute_firewall" "ut2004_redirect" {
  name          = "allow-ut2004-redirect"
  network       = google_compute_network.ut2004.name
  direction     = "INGRESS"
  source_ranges = var.allowed_client_cidrs
  target_tags   = ["ut2004-server"]

  allow {
    protocol = "tcp"
    ports    = [tostring(var.redirect_port)]
  }
}

# Firewall: SSH allowed ONLY via Google Cloud Identity-Aware Proxy (IAP)
resource "google_compute_firewall" "ut2004_iap_ssh" {
  name          = "allow-ut2004-iap-ssh"
  network       = google_compute_network.ut2004.name
  direction     = "INGRESS"
  source_ranges = ["35.235.240.0/20"]
  target_tags   = ["ut2004-server"]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# Optional reserved static IP (off by default to save cost when VM is stopped)
resource "google_compute_address" "ut2004" {
  count  = var.use_static_ip ? 1 : 0
  name   = "${var.instance_name}-ip"
  region = var.region

  depends_on = [google_project_service.required]
}

resource "google_compute_instance" "ut2004" {
  name                      = var.instance_name
  machine_type              = var.machine_type
  zone                      = var.zone
  tags                      = ["ut2004-server"]
  allow_stopping_for_update = true
  deletion_protection       = false

  boot_disk {
    auto_delete = true
    initialize_params {
      image = "debian-cloud/debian-12"
      size  = var.disk_size_gb
      type  = "pd-balanced"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.ut2004.id

    access_config {
      nat_ip = var.use_static_ip ? google_compute_address.ut2004[0].address : null
    }
  }

  service_account {
    email  = google_service_account.ut2004_vm.email
    scopes = ["cloud-platform"]
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  metadata = {
    enable-oslogin         = "TRUE"
    block-project-ssh-keys = "TRUE"
    serial-port-enable     = "FALSE"
    startup-script = templatefile("${path.module}/startup.sh.tftpl", {
      project_id           = var.project_id
      server_env_secret_id = google_secret_manager_secret.server_env.secret_id
      dns_env_secret_id    = google_secret_manager_secret.dns_env.secret_id
      dockerfile_b64       = filebase64("${path.module}/../docker/Dockerfile")
      docker_compose_b64   = filebase64("${path.module}/../docker/docker-compose.yml")
      entrypoint_b64       = filebase64("${path.module}/../docker/entrypoint.sh")
      run_server_b64       = filebase64("${path.module}/../docker/run-server.sh")
      merge_ini_b64        = filebase64("${path.module}/../docker/merge-ini.py")
      nginx_redirect_b64   = filebase64("${path.module}/../docker/nginx-redirect.conf")
      overrides_tmpl_b64   = filebase64("${path.module}/../config/ut2004-overrides.ini.tmpl")
    })
  }

  lifecycle {
    precondition {
      condition     = length(trimspace(var.game_password)) > 0
      error_message = "game_password must not be empty when creating or updating the UT2004 server."
    }

    precondition {
      condition     = var.oldunreal_patch_url == "" || can(regex("^(sha256:)?[A-Fa-f0-9]{64}$", trimspace(var.oldunreal_patch_sha256)))
      error_message = "oldunreal_patch_sha256 (64-char hex SHA-256) must be set whenever oldunreal_patch_url is manually specified."
    }
  }

  depends_on = [
    google_project_service.required,
    google_storage_bucket_iam_member.vm_assets_viewer,
    google_secret_manager_secret_version.server_env,
    google_secret_manager_secret_version.dns_env,
    google_secret_manager_secret_iam_member.vm_server_env_accessor,
    google_secret_manager_secret_iam_member.vm_dns_env_accessor,
    google_compute_firewall.ut2004_game,
    google_compute_firewall.ut2004_redirect,
    google_compute_firewall.ut2004_iap_ssh,
  ]
}
