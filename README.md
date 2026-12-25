# UT2004 Cloud Server (GCP + Terraform + Docker)

A private, security-hardened, on-demand **Unreal Tournament 2004** dedicated server on Google Cloud Platform (`us-east1`), designed for 5–10 friends plus bots with **zero client-side installs**.

## Features
- **Modernized Server Engine:** Automatically pulls the latest native 64-bit Linux **OldUnreal UT2004 patch (v3374+)** during container build. Network-compatible with stock v3369 clients (Steam, GOG, or DVD + ECE Bonus Pack).
- **Zero-Install Friends Experience:** Built-in `xVoting` MapVote lets players vote for the next map and game mode in-game. Any custom maps/mutators are auto-compressed to `.uz2` and served via an isolated HTTP redirect container.
- **Private & Password-Protected:** Unlisted from public master servers (`DoUplink=False`) and protected by a required join password prompted interactively during `terraform apply`.
- **Bots Auto-Fill:** `MinPlayers=10` (configurable) fills open slots with bots defaulting to mid-level difficulty (`bot_difficulty = 3`, Skilled) that dynamically adjust skill and keep teams balanced as friends join.
- **Secure WebAdmin:** UT2004's legacy HTTP WebAdmin binds strictly to `127.0.0.1:8080` on the VM and is accessed only over a **GCP IAP SSH tunnel**.
- **On-Demand Cost Savings:** Start the VM for game night and stop it when finished so compute billing pauses at `$0`.

---

## Architecture & Security Summary
- **US-Only GeoIP Filtering (Pre-Docker, Pre-Conntrack, Fail-Closed):** An early-boot `ut2004-firewall.service` (ordered `Before=docker.service`) and kernel `ipset` + `iptables` (`raw PREROUTING` chain `UT2004-RAW` + `DOCKER-USER`) load ~30,000 Python-validated US IPv4 CIDRs (cached 7 days, auto-refreshed from `ipdeny.com` with `ipverse` fallback) and drop non-US traffic before `conntrack`/`hashlimit` or container startup (including `--syn` TCP pre-conntrack filtering for `redirect_port >= 32768`, failing closed if unavailable), while `ip6tables` drops all IPv6 container forwarding and bridge-to-host `INPUT`. *(If a friend travels abroad, add their IP to `geo_extra_allowed_cidrs` in `terraform\terraform.tfvars`.)*
- **Zero Container Outbound Egress, DNS & Lateral Isolation:** Runtime containers live on a dedicated `172.28.0.0/24` bridge (`enable_icc=false`, blocking inter-container traffic) where `DOCKER-USER` and `INPUT` block all non-`ESTABLISHED` outbound, lateral, host-service, and DNS/metadata traffic (`169.254.169.254`). Even a theoretical 0-day RCE in UT2004 cannot open a reverse shell, exfiltrate over DNS, or pivot to Nginx/host services.
- **Ephemeral Capability-Gated `.uz2` Redirect & Flood Protection:** `.uz2` downloads are served under a fresh per-boot 128-bit (32-hex) capability path (`http://<host>:8081/<token>/`) handed only to clients that already authenticated with `GamePassword` on `7777/udp`, with direct server-disk `Engine.ChannelDownload` disabled (`DownloadManagers=IpDrv.HTTPDownload` only). The unauthenticated `7778/udp` query port is **closed by default** (`enable_query_port = false`, bound to `127.0.0.1:7778` and dropped in `raw PREROUTING` / `DOCKER-USER`; if opted in, `iptables` `hashlimit` caps it at `10/sec` burst `20` per IP). `iptables` `hashlimit` caps `7777/udp` both pre-`ESTABLISHED` (`350/sec` burst `500` per socket, `1500/sec` burst `2000` per IP) and on `NEW` game handshakes (`5/sec` burst `15` per IP); Nginx enforces `GET`/`HEAD`-only, `disable_symlinks on;`, Slowloris timeouts, `10` concurrent connections per IP server-wide, `20r/s` (burst `30`), and per-download egress throttling (`limit_rate_after 20m; limit_rate 5m;`); UT2004 enforces `LoginDelaySeconds=5`, `MaxConnPerIPPerMinute=8`, and `AllowPlayerPortUnreach=False`.
- **GCP Firewall:** Only `UDP 7777` (game; plus optional `UDP 7778` only if `enable_query_port = true`) and `TCP 8081` (token-gated read-only `.uz2` redirect) are reachable externally. SSH (`TCP 22`) is restricted exclusively to Google IAP (`35.235.240.0/20`).
- **GCP Secret Manager, Least-Privilege IAM & Metadata Isolation:** `server.env` and `dns.env` are stored in **GCP Secret Manager** (never in GCE `startup-script` instance metadata). The VM Service Account only has `roles/storage.objectViewer` on the single private assets bucket plus `roles/secretmanager.secretAccessor` scoped strictly to its two secrets (and a scoped custom Cloud DNS record-updater role only when `dns_provider = "cloud_dns"`), and `DOCKER-USER` drops all container traffic to `169.254.169.254`.
- **Init/Runtime Container Split, Digest-Pinned Images, Isolated Compression & Clean Crash Recovery:** Multi-stage `Dockerfile` pins `debian:bookworm-slim` and `nginx-unprivileged:1.28-alpine` by SHA-256 digest, runs `apt-get upgrade -y` / `apk upgrade --no-cache` with a 7-day container & pre-start host Docker CE security refresh (`--pull --no-cache`), enforces fail-closed SHA-256 verification of the OldUnreal patch (pinned via `oldunreal_patch_sha256` or fetched from GitHub Releases API `.digest`), blocks core `.u`/`.int`/`.ucl`/`.ini`/asset shadowing, and runs unprivileged (`UID 1000`) `.uz2` compression against a disposable scratch `System` directory (with `O_NOFOLLOW` symlink checks, `0711`/`0700` `/redirect` isolation, and `UID 1000` subprocess cleanup) followed by a full wipe of `runtime-system` before installing validated mods and clean `Default.ini` merging. The long-running `ut2004-server` image removes `curl`, `jq`, `bzip2`, and `python3`, runs as `UID 1000` (`/usr/sbin/nologin`, reserved on the host) with `read_only: true` rootfs, read-only game assets (`/ut2004:ro`), sticky-locked `1770` `0:1000` `System` binaries/packages (`0600` runtime `*.ini` files), `noexec,nosuid,nodev` `tmpfs` (including a bounded `64m` `/ut2004/Logs`), `cap_drop: [ALL]`, `no-new-privileges:true`, CPU/RAM/PID limits, and **no mount access to `/redirect`**. A systemd `ut2004-guardian.service` ensures any runtime `ucc-bin` exit forces `ut2004-init` to wipe `runtime-system` and regenerate `UT2004.ini` before `ut2004-server` starts again.
- **OS Hardening:** Debian 12 Shielded VM (Secure Boot, vTPM, Integrity Monitoring), OS Login enabled, `block-project-ssh-keys` & `serial-port-enable=FALSE` enforced, kernel network `sysctl` hardening applied, `LLMNR`/`MulticastDNS` (`:5355`) and `exim4` (`:25`) disabled, and `unattended-upgrades` enabled (with Docker CE upgraded pre-start weekly to avoid mid-match restarts).
- **Voice Chat Disabled:** `bEnableVoiceChat=False` removes legacy voice attack surface (use Discord or similar).

---

## Prerequisites & Installing Terraform (Windows)

### Option 1: Install via `winget` (Recommended)
Open **PowerShell** and run:
```powershell
winget install Hashicorp.Terraform
winget install Google.CloudSDK
```
Close and reopen PowerShell so your `PATH` updates, then verify both tools:
```powershell
terraform -version
gcloud --version
```

### Option 2: Manual ZIP Install (If `winget` isn't available)
1. Download the **Windows AMD64** ZIP from [developer.hashicorp.com/terraform/install](https://developer.hashicorp.com/terraform/install).
2. Extract `terraform.exe` into `C:\Tools\terraform\`.
3. Open Start Menu → search **Edit environment variables for your account** → select `Path` → **Edit** → **New** → add `C:\Tools\terraform`.
4. Open a new PowerShell window and run `terraform -version`.

*(Other prerequisites: a GCP project with billing enabled, and your own copy of UT2004 with v3369 / ECE Bonus Pack recommended.)*

Authenticate locally:
```powershell
gcloud auth login
gcloud auth application-default login
gcloud config set project YOUR_GCP_PROJECT_ID
```

---

## One-Time Setup

### Guided Setup (Recommended)
Walk through prerequisites, whether to keep `UDP 7778` closed (default) or opt in for Favorites browser pings, `terraform apply`, base asset upload, recommended/custom mods, and the first live-logged server start in one interactive script:
```powershell
.\scripts\setup.ps1
```
*(Or pass `-Ut2004Path "C:\Path\To\UT2004"` upfront. Supports `-EnableQueryPort`, `-SkipTerraform`, `-SkipAssetUpload`, `-SkipRecommendedMods`, and `-SkipStart`.)*

### Manual Step-by-Step Setup

### 1. Configure Terraform Variables
```powershell
Copy-Item terraform\terraform.tfvars.example terraform\terraform.tfvars
```
Edit `terraform\terraform.tfvars` and set `project_id` to your GCP project ID (and optionally set a strong `game_password` passphrase there so `apply`/`destroy` don't prompt every run, or leave it commented out to enter it interactively).

> **Security Note:** Never commit `terraform\terraform.tfvars` or `terraform\terraform.tfstate*` to Git (they are excluded by `.gitignore`). Terraform state stores generated passwords and Secret Manager payloads in plaintext.

The defaults are already configured for:
- `region = "us-east1"`, `zone = "us-east1-b"`
- `enable_us_geo_restriction = true` (set directly in `terraform.tfvars` for easy toggling)
- `enable_query_port = false` (closed by default for stealth; set `true` to let UT2004's Favorites browser ping `UDP 7778`)
- `start_map = "CTF-FaceClassic"`, `start_gametype = "XGame.xCTFGame"`, `extra_mutators = "XGame.MutQuadJump,UnrealGame.MutLowGrav"`
- `min_players = 10`, `max_players = 16`, `bot_difficulty = 3` (Skilled)
- `use_static_ip = false` (ephemeral IP, `$0` while stopped)

### Consistent DNS Name Setup (Recommended)
So your friends can bookmark one permanent address instead of getting a new IP every game night, configure **Dynamic DNS** in `terraform\terraform.tfvars` (the VM updates the record automatically on every boot):

- **Option A — Your own domain via Porkbun (Free API, keeps `$0` idle IP cost):**
  1. Sign in to Porkbun → **Account → API Access**, create an API key (`pk1_...`) and secret key (`sk1_...`).
  2. Go to **Domain Management** → click **Details** on your domain → toggle **API Access** to **ON** (Porkbun requires this per domain).
  3. Add these lines to `terraform\terraform.tfvars`:
     ```hcl
     dns_provider           = "porkbun"
     porkbun_domain         = "example.com"
     porkbun_subdomain      = "ut2004"             # Points ut2004.example.com to the VM
     porkbun_api_key        = "pk1_your_api_key"
     porkbun_secret_api_key = "sk1_your_secret_key"
     ```
  On each boot, the VM creates or updates the `A` record via Porkbun API v3 (`TTL 600` — Porkbun's minimum 10 minutes). Starting the VM a few minutes before game night ensures everyone resolves the updated IP cleanly. Your Porkbun keys are stored in GCP Secret Manager, fetched host-only into `/opt/ut2004/dns.env` (`0600`), and are **never** stored in VM metadata or passed into the UT2004 container.

- **Option B — DuckDNS (Free subdomain, keeps `$0` idle IP cost):**
  1. Sign in at [https://www.duckdns.org](https://www.duckdns.org).
  2. Create a free subdomain (for example `my-ut2004`, giving `my-ut2004.duckdns.org`).
  3. Copy your token from the top of the page and add these lines to `terraform\terraform.tfvars`:
     ```hcl
     dns_provider  = "duckdns"
     dns_hostname  = "my-ut2004.duckdns.org"
     duckdns_token = "paste-your-duckdns-token-here"
     ```
  Your token is stored in GCP Secret Manager, fetched host-only into `/opt/ut2004/dns.env` (`0600`), and is **never** stored in VM metadata or passed into the UT2004 container.

- **Option C — Your own domain via GCP Cloud DNS:**
  If you already manage a domain in a GCP Cloud DNS managed zone:
  ```hcl
  dns_provider           = "cloud_dns"
  dns_hostname           = "ut2004.example.com"
  cloud_dns_managed_zone = "your-zone-name"
  ```
  Terraform automatically enables `dns.googleapis.com` and grants the VM service account a scoped custom DNS record-updater role (no zone-delete or IAM permissions). For minimum blast radius, prefer a dedicated delegated subzone (e.g., `ut.example.com`) rather than your root apex zone.

### 2. Provision the GCP Infrastructure
```powershell
terraform -chdir=terraform init
terraform -chdir=terraform apply
```
If `game_password` wasn't set in `terraform\terraform.tfvars`, Terraform will prompt you interactively for `var.game_password`, then create the isolated VPC/firewall rules, private GCS bucket, least-privilege service account, and the Debian 12 VM.

### 3. Upload Your UT2004 Server Assets (Private GCS Bucket)
Point the upload script at your local UT2004 installation folder (it skips client-only files like `Music`, `Cache`, `Demos`, `*.exe`, and `*.dll`):
```powershell
.\scripts\upload-assets.ps1 -Ut2004Path "C:\Path\To\UT2004"
```
Your game assets stay strictly in your private GCS bucket (`public_access_prevention = "enforced"`) and are never committed to Git.

### 4. Start the Server for the First Time
Trigger/restart the service over IAP SSH with live progress logs:
```powershell
.\scripts\restart-server.ps1
```
*(If the VM's initial startup script is still installing Docker, `restart-server.ps1` waits for it and streams its logs automatically. The first run downloads the OldUnreal Linux patch and builds the Docker image, which takes ~3–7 minutes. Subsequent game-night startups reuse the cached image and come up in ~30 seconds.)*

---

## Game-Night Workflow

### Start the Server
```powershell
.\scripts\start.ps1
```
`start.ps1` boots the VM, streams live startup logs until UT2004 is confirmed running, and prints the live external IP and a ready-to-paste Discord message. Pass `-NoWait` to return immediately once the VM is running.

Raw `gcloud` equivalent:
```powershell
gcloud compute instances start ut2004-server --zone=us-east1-b --project=YOUR_GCP_PROJECT_ID
```

### Stop the Server (When Done Playing)
```powershell
.\scripts\stop.ps1
```
Raw `gcloud` equivalent:
```powershell
gcloud compute instances stop ut2004-server --zone=us-east1-b --project=YOUR_GCP_PROJECT_ID
```

> **Note:** Stopping the VM pauses compute billing at `$0`, but the 30 GB boot disk and GCS assets bucket still incur a small monthly storage charge (~$1–3/month). To eliminate all ongoing charges, see [Destroying the Infrastructure (Stop All Billing)](#destroying-the-infrastructure-stop-all-billing).

### Open WebAdmin (Browser Control Panel)
While the VM is running, run:
```powershell
.\scripts\webadmin.ps1
```
This opens a secure IAP SSH tunnel and prints your auto-generated admin password. Open:
```text
http://127.0.0.1:8080/ServerAdmin
```
Press `Ctrl+C` in the terminal window when done to close the tunnel.

To retrieve your WebAdmin password anytime:
```powershell
terraform -chdir=terraform output -raw webadmin_password
```

---

## How Friends Connect (Zero Client Installs)
Share the hostname (if DNS is configured) or IP printed by `.\scripts\start.ps1`:
1. Open UT2004.
2. Press `~` (tilde) or `F5` to open the console (adding to **Favorites** for live status/player pings requires `enable_query_port = true`).
3. Run:
   ```text
   open <HOSTNAME_OR_IP>:7777
   ```
4. Enter the server join password (printed by `.\scripts\start.ps1`).

---

## Included Game Modes (In-Game MapVote)
At the end of every match, the built-in **MapVote** window opens automatically.

**14 stock modes ready out of the box (zero downloads):**
- DeathMatch (`DM`)
- Team DeathMatch (`TDM`)
- Capture The Flag (`CTF`)
- Vehicle CTF (`VCTF`)
- Onslaught (`ONS`)
- Assault (`AS`)
- Bombing Run (`BR`)
- Double Domination (`DOM`)
- Last Man Standing (`LMS`)
- Invasion (`INV` — co-op wave survival)
- Mutant (`MUT`)
- InstaGib DeathMatch (`iDM`)
- InstaGib Team DeathMatch (`iTDM`)
- InstaGib CTF (`iCTF`)

**Auto-enabled mod-powered modes (upload once, auto-downloaded to friends):**
- **Team Arena Master (`TAM`), ArenaMaster (`AM`), & Freon / Freeze Tag (`Freon`)** — automatically added to MapVote when any `3SPN*.u` package (e.g., `3SPN_v3.141` / `3SPNv3141.u`) is uploaded via `.\scripts\upload-mod.ps1`.
- **UTComp (`UTCompv17a`) & Smarter Bots (`SmarterBots`)** — automatically enabled as mutators when uploaded (controlled by `auto_enable_mods = true`).

---

## Adding Recommended Mods (Auto-Downloaded by Clients)
Install the three recommended mods (SHA-256 & SHA-1 verified from [Unreal Archive](https://unrealarchive.org)) in one command:
```powershell
.\scripts\install-recommended-mods.ps1
```
This installs:
- **`3SPN_v3.141`** — adds **Team ArenaMaster v3 (`TAM`)**, **ArenaMaster v3 (`AM`)**, and **Freon / Freeze Tag (`Freon`)** modes (auto-added to MapVote)
- **`SmarterBots`** (by Wormbo) — removes lower-difficulty movement handicaps so bots dodge-jump and fight smarter (`SmarterBots.MutSmartBots`)
- **`UTCompv17a`** — bright skins, hit sounds, damage numbers, and improved netcode (`utcompv17a.MutUTComp`)

To upload any additional custom `.ut2` maps or mods manually:
```powershell
.\scripts\upload-mod.ps1 -ModPath "C:\Downloads\SomeModFolder"
```
To add any *other* mutator at server startup, set `extra_mutators` in `terraform\terraform.tfvars` (for example `extra_mutators = "MyMod.MutMyMod"`), re-run `terraform -chdir=terraform apply`, and restart the VM/service. On boot, the server automatically:
1. Syncs `gs://<bucket>/mods/` into the VM
2. Compresses `.ut2`, `.u`, `.utx`, `.usx`, `.uax`, `.ukx` into `.uz2` for fast HTTP redirect downloads
3. Registers custom `.u` files under `ServerPackages` in `UT2004.ini`
4. Adds `TAM`/`AM`/`Freon` to MapVote (if `3SPN*.u` is present) and enables `UTComp`/`SmarterBots` mutators (if `auto_enable_mods = true`)

> If a `.u` package is server-only and should **not** be sent to clients, place an empty `<PackageName>.noserverpackage` file beside it before uploading (this both excludes it from `ServerPackages` and suppresses `.uz2` HTTP redirect generation).

---

## Changing Config or Passwords Later
`ut2004-server.service` pulls the latest `server.env` and `dns.env` versions from GCP Secret Manager on every start/boot. After editing `terraform\terraform.tfvars`, update Secret Manager via `terraform apply` and restart the service with live progress logs (or simply stop/start the VM):
```powershell
terraform -chdir=terraform apply
.\scripts\restart-server.ps1
```

---

## Troubleshooting
- **Check server logs:**
  ```powershell
  gcloud compute ssh ut2004-server --zone=us-east1-b --tunnel-through-iap --command="sudo journalctl -u ut2004-server -n 80 --no-pager && sudo docker logs --tail 80 ut2004-server"
  ```
- **Check redirect container:**
  ```powershell
  gcloud compute ssh ut2004-server --zone=us-east1-b --tunnel-through-iap --command="sudo docker ps && ls -la /var/lib/ut2004/redirect"
  ```
- **OldUnreal patch URL changed:** Pin a specific Linux `amd64` `.tar.bz2` release URL and its 64-character `oldunreal_patch_sha256` checksum from [OldUnreal/UT2004Patches releases](https://github.com/OldUnreal/UT2004Patches/releases) in `terraform\terraform.tfvars`.

---

## Estimated Monthly Cost (`us-east1`)
- **On-demand (e.g., ~20 hours/month):** ~$1–3/month (mostly 30 GB `pd-balanced` boot disk + ~2 GB GCS storage; compute is `$0` when stopped)
- **Always-on (`e2-small`):** ~$13–15/month
- **Optional static IP (`use_static_ip = true`):** Adds a small hourly charge while the VM is stopped.

> *Cost figures above are rough, non-binding estimates for illustration only. Actual Google Cloud charges vary by region, pricing changes, storage size, runtime hours, and network egress. Always configure [GCP Billing Budgets & Alerts](https://cloud.google.com/billing/docs/how-to/budgets) on your project.*

---

## Destroying the Infrastructure (Stop All Billing)

Stopping the VM pauses compute billing, but persistent storage (the 30 GB boot disk and GCS bucket) continues to accrue small monthly charges. Use Terraform to tear down resources completely when you are done with the server.

### Full Teardown (`$0/month`)
Run from the repository root and enter `yes` when Terraform prompts for confirmation:
```powershell
terraform -chdir=terraform destroy
```

If `game_password` is not set in `terraform\terraform.tfvars`, Terraform will prompt for `var.game_password` before proceeding—enter any valid non-empty value (no newlines, `$`, quotes, backslashes, or leading `#`).

**What Terraform deletes:**
- The Compute Engine VM (`ut2004-server`) and its 30 GB `pd-balanced` boot disk (`auto_delete = true`).
- The private GCS assets bucket (`ut2004-assets-*`) and all uploaded UT2004 game files/mods (`assets_force_destroy = true` by default). *(If you changed `assets_force_destroy = false` in `terraform\terraform.tfvars`, empty the bucket first or set it back to `true` before destroying.)*
- The optional reserved static IP (if `use_static_ip = true`), Secret Manager secrets (`ut2004-server-server-env` and `ut2004-server-dns-env`), VPC/subnet, firewall rules, and VM service account.

**What Terraform leaves untouched:**
- Enabled GCP APIs (`disable_on_destroy = false`), which have `$0` idle cost.
- Any Dynamic DNS `A` record created at runtime on Porkbun, DuckDNS, or an existing GCP Cloud DNS managed zone. Delete the DNS record manually if you no longer want it *(a separately created Cloud DNS managed zone carries its own small monthly GCP charge unless deleted)*.

### Alternative: Destroy Only the VM & Boot Disk (Keep Uploaded GCS Assets)
If you plan to play again later and want to avoid re-uploading your UT2004 assets and mods, remove just the VM (and optional static IP) while keeping the GCS bucket (~2 GB, roughly `$0.04/month`):
```powershell
terraform -chdir=terraform destroy -target=google_compute_instance.ut2004
```
If `use_static_ip = true`, also destroy the reserved static IP so it doesn't incur idle charges:
```powershell
terraform -chdir=terraform destroy -target=google_compute_instance.ut2004 -target=google_compute_address.ut2004
```
When you are ready to spin the server back up, re-provision with:
```powershell
terraform -chdir=terraform apply
.\scripts\restart-server.ps1
```

### Verify Billing Has Stopped
Confirm no billable Compute Engine or Cloud Storage resources remain in your project:
```powershell
gcloud compute instances list --project=YOUR_GCP_PROJECT_ID
gcloud compute disks list --project=YOUR_GCP_PROJECT_ID
gcloud compute addresses list --project=YOUR_GCP_PROJECT_ID
gcloud storage buckets list --project=YOUR_GCP_PROJECT_ID
```
You can also double-check active resources and charges in the **GCP Console → Billing**. If you ran a full teardown and want to redeploy later, run `.\scripts\setup.ps1`.

---

## License & Legal Disclaimers

### Open-Source License & No Warranty
This repository's original infrastructure-as-code, container configuration, and automation scripts are licensed under the **[MIT License](./LICENSE)**. The software is provided **"AS IS"**, without warranty of any kind, express or implied, and the authors/copyright holders assume **no liability** for any damages, security incidents, data loss, or cloud billing charges arising from its use.

### No Game Assets Included (Bring Your Own License)
This repository contains **zero** proprietary *Unreal Tournament 2004* binaries, maps, textures, audio files, or CD keys, and does not distribute or host copyrighted game content. To use this project, you must own a legitimate licensed copy of *Unreal Tournament 2004*, upload your own server assets to your private GCS bucket (`public_access_prevention = "enforced"`), and comply with all applicable game End User License Agreements (EULAs) and dedicated-server hosting terms.

### Trademarks & Non-Affiliation
*Unreal*, *Unreal Engine*, and *Unreal Tournament 2004* are trademarks or registered trademarks of **Epic Games, Inc.** in the United States and elsewhere. *Google Cloud*, *Compute Engine*, and *Cloud Storage* are trademarks of **Google LLC**. *Terraform* is a trademark of **HashiCorp, Inc.** *Docker* is a trademark of **Docker, Inc.**

This is an independent, unofficial community automation project and is **not** affiliated with, endorsed by, sponsored by, or approved by Epic Games, Inc., OldUnreal, Unreal Archive, Google LLC, HashiCorp, Inc., Docker, Inc., Porkbun LLC, DuckDNS, or any third-party mod authors.

### Third-Party Patches & Community Mods
During Docker image builds or when running optional helper scripts (`.\scripts\install-recommended-mods.ps1`), your environment downloads third-party files directly from upstream sources—such as the [OldUnreal UT2004 Linux Patch](https://github.com/OldUnreal/UT2004Patches) and optional community mods (`3SPN`, `SmarterBots`, `UTComp`) hosted by [Unreal Archive](https://unrealarchive.org). Those third-party works are not covered by this repository's MIT License and remain subject to their respective authors' copyrights, licenses, and terms.

### Cloud Billing & Operational Security Risk
Deploying this project provisions billable resources in your own Google Cloud Platform account and exposes legacy 2004 game server protocols (`UDP 7777`, optional `UDP 7778` if `enable_query_port = true`, and HTTP `.uz2` fast-download `TCP 8081`) to the network ranges you configure. You are solely responsible for all cloud/DNS costs, access controls, password strength, and operational security. Review **[SECURITY.md](./SECURITY.md)** before deploying.
