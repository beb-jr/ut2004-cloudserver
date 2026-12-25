variable "project_id" {
  description = "GCP project ID where the UT2004 server resources will be created."
  type        = string
}

variable "region" {
  description = "GCP region (default: us-east1)."
  type        = string
  default     = "us-east1"
}

variable "zone" {
  description = "GCP zone (default: us-east1-b)."
  type        = string
  default     = "us-east1-b"
}

variable "machine_type" {
  description = "Compute Engine machine type (e2-small is plenty for 5-10 players + bots)."
  type        = string
  default     = "e2-small"
}

variable "disk_size_gb" {
  description = "Boot disk size in GB (holds OS, Docker image, UT2004 assets, mods, and .uz2 cache)."
  type        = number
  default     = 30
}

variable "instance_name" {
  description = "Name of the Compute Engine VM instance."
  type        = string
  default     = "ut2004-server"
}

variable "assets_bucket_name" {
  description = "Optional globally unique GCS bucket name for UT2004 base assets and mods. Leave empty to auto-generate."
  type        = string
  default     = ""
}

variable "assets_force_destroy" {
  description = "Allow terraform destroy to delete the GCS assets bucket even when non-empty (set to false to protect uploaded UT2004 assets)."
  type        = bool
  default     = true
}

variable "use_static_ip" {
  description = "Reserve a static external IPv4 address (small idle charge when VM is stopped). False uses an ephemeral IP ($0 when stopped)."
  type        = bool
  default     = false
}

variable "game_password" {
  description = "Password required for players to join the UT2004 server (prompted interactively if not set in terraform.tfvars)."
  type        = string
  sensitive   = true

  validation {
    condition     = length(trimspace(var.game_password)) > 0
    error_message = "game_password must not be empty."
  }

  validation {
    condition     = !can(regex("[\\r\\n$'\"\\\\]|^\\s*#", var.game_password))
    error_message = "game_password must not contain newlines, $, quotes, backslashes, or start with #."
  }
}

variable "webadmin_username" {
  description = "Username displayed for server administration (UT2004 WebAdmin authenticates primarily with AdminPassword)."
  type        = string
  default     = "admin"
}

variable "webadmin_password" {
  description = "Admin password for UT2004 WebAdmin and in-game admin login. Leave empty to auto-generate a strong random password."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = var.webadmin_password == "" || !can(regex("[\\r\\n$'\"\\\\]|^\\s*#", var.webadmin_password))
    error_message = "webadmin_password must not contain newlines, $, quotes, backslashes, or start with #."
  }
}

variable "server_name" {
  description = "Display name of the UT2004 server."
  type        = string
  default     = "UT2004 Friends Server"
}

variable "min_players" {
  description = "Minimum total players (bots automatically fill slots until friends join)."
  type        = number
  default     = 10
}

variable "max_players" {
  description = "Maximum player slots supported by the server."
  type        = number
  default     = 16
}

variable "bot_difficulty" {
  description = "Default bot skill level (0=Novice, 1=Average, 2=Experienced, 3=Skilled, 4=Adept, 5=Masterful, 6=Inhuman, 7=Godlike)."
  type        = number
  default     = 3

  validation {
    condition     = floor(var.bot_difficulty) == var.bot_difficulty && var.bot_difficulty >= 0 && var.bot_difficulty <= 7
    error_message = "bot_difficulty must be an integer between 0 (Novice) and 7 (Godlike)."
  }
}

variable "redirect_port" {
  description = "Public TCP port for the read-only .uz2 HTTP fast-download redirect server."
  type        = number
  default     = 8081
}

variable "allowed_client_cidrs" {
  description = "CIDR blocks allowed to reach UT2004 game/query (UDP 7777-7778) and redirect (TCP redirect_port). Restrict to friends' IPs if desired."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "enable_us_geo_restriction" {
  description = "Restrict inbound game/query/redirect traffic to US IPv4 addresses via kernel ipset + iptables."
  type        = bool
  default     = true
}

variable "geo_extra_allowed_cidrs" {
  description = "Optional extra non-US IPv4 CIDRs allowed through the US GeoIP filter (e.g., if a friend travels abroad)."
  type        = list(string)
  default     = []
}

variable "oldunreal_patch_url" {
  description = "Optional pinned download URL for the OldUnreal UT2004 Linux amd64 .tar.bz2 patch. Leave empty to auto-resolve latest release."
  type        = string
  default     = ""
}

variable "oldunreal_patch_sha256" {
  description = "Optional expected SHA-256 checksum for oldunreal_patch_url. Required when oldunreal_patch_url is manually set; leave empty otherwise to verify against GitHub release asset digest."
  type        = string
  default     = ""

  validation {
    condition     = var.oldunreal_patch_sha256 == "" || can(regex("^(sha256:)?[A-Fa-f0-9]{64}$", trimspace(var.oldunreal_patch_sha256)))
    error_message = "oldunreal_patch_sha256 must be empty or a 64-character hex SHA-256 digest (optional 'sha256:' prefix)."
  }
}

variable "start_map" {
  description = "Initial map loaded when the server boots (players can switch via MapVote or WebAdmin)."
  type        = string
  default     = "CTF-FaceClassic"
}

variable "start_gametype" {
  description = "Initial game mode class loaded when the server boots."
  type        = string
  default     = "XGame.xCTFGame"
}

variable "extra_mutators" {
  description = "Optional comma-separated mutator classes to load at startup (default: QuadJump and LowGrav; set to \"\" to disable)."
  type        = string
  default     = "XGame.MutQuadJump,UnrealGame.MutLowGrav"
}

variable "auto_enable_mods" {
  description = "Automatically enable uploaded SmarterBots and UTComp mutators when their .u files are present."
  type        = bool
  default     = true
}

variable "dns_provider" {
  description = "Dynamic DNS provider for a consistent hostname: 'none', 'porkbun', 'duckdns', or 'cloud_dns' (GCP Cloud DNS)."
  type        = string
  default     = "none"

  validation {
    condition     = contains(["none", "porkbun", "duckdns", "cloud_dns"], var.dns_provider)
    error_message = "dns_provider must be one of: \"none\", \"porkbun\", \"duckdns\", or \"cloud_dns\"."
  }
}

variable "dns_hostname" {
  description = "Consistent hostname pointing to the VM (auto-derived for Porkbun if left empty)."
  type        = string
  default     = ""
}

variable "porkbun_domain" {
  description = "Root domain managed at Porkbun with API Access enabled (e.g., 'example.com')."
  type        = string
  default     = ""
}

variable "porkbun_subdomain" {
  description = "Subdomain under porkbun_domain (e.g., 'ut2004' for ut2004.example.com). Leave empty for root apex."
  type        = string
  default     = ""
}

variable "porkbun_api_key" {
  description = "Porkbun API key (starts with 'pk1_'). Stored host-only in /opt/ut2004/dns.env (0600)."
  type        = string
  sensitive   = true
  default     = ""
}

variable "porkbun_secret_api_key" {
  description = "Porkbun secret API key (starts with 'sk1_'). Stored host-only in /opt/ut2004/dns.env (0600)."
  type        = string
  sensitive   = true
  default     = ""
}

variable "duckdns_token" {
  description = "DuckDNS API token (only required when dns_provider = 'duckdns'). Stored host-only in /opt/ut2004/dns.env (0600)."
  type        = string
  sensitive   = true
  default     = ""
}

variable "cloud_dns_managed_zone" {
  description = "GCP Cloud DNS managed zone name (only required when dns_provider = 'cloud_dns')."
  type        = string
  default     = ""
}
