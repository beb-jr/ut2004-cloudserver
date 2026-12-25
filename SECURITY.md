# Security Policy & Risk Disclaimer

## Reporting a Vulnerability

If you discover a security issue in this repository's Terraform configuration, Docker build/runtime setup, firewall scripts, or helper scripts, **please do not open a public GitHub issue**.

Instead, report it privately using GitHub's [Private Vulnerability Reporting](https://docs.github.com/en/code-security/security-advisories/guidance-on-reporting-and-writing-information-about-vulnerabilities/privately-reporting-a-security-vulnerability) (**Security** tab → **Report a vulnerability**). Please include steps to reproduce and the affected file(s).

This project is maintained on a best-effort hobbyist basis with no guaranteed SLA.

---

## Operator Security Responsibilities

If you deploy or fork this project, you are solely responsible for securing your own cloud account, credentials, and game server:

1. **Never Commit Secrets or Terraform State:**
   - Keep `terraform/terraform.tfvars`, `*.tfvars.json`, `terraform/terraform.tfstate*`, `.env` files, cloud credentials, and UT2004 `cdkey` files strictly local and untracked (never run `git add -f` on ignored files).
   - Terraform state files store generated passwords and GCP Secret Manager secret payloads in plaintext. If you use remote state, use a private GCS bucket with encryption and strict IAM access controls.
2. **Use a Strong Join Password & Restrict Network Access:**
   - Choose a strong passphrase (not a single dictionary word) for `game_password` in `terraform/terraform.tfvars`.
   - For maximum lockdown, set `allowed_client_cidrs` in `terraform/terraform.tfvars` to your players' specific `/32` public IPv4 addresses rather than `0.0.0.0/0`.
3. **Configure Cloud Billing Alerts:**
   - Configure [GCP Billing Budgets & Alerts](https://cloud.google.com/billing/docs/how-to/budgets) on your Google Cloud project and stop the VM (`.\scripts\stop.ps1`) when not playing.

---

## Known Legacy Software & Protocol Limitations

*Unreal Tournament 2004* is legacy proprietary software originally released in 2004 (Unreal Engine 2), run here with third-party community Linux patches from [OldUnreal](https://github.com/OldUnreal/UT2004Patches).

- **Cleartext Game & Fast-Download Protocols:** Due to native UT2004 client limitations, game traffic (`7777/udp`, plus optional `7778/udp` query traffic if `enable_query_port = true`) and compressed `.uz2` fast-download redirects (`8081/tcp`) operate over unencrypted UDP and HTTP. While `.uz2` paths are gated behind a fresh per-boot 128-bit capability token and WebAdmin (`127.0.0.1:8080`) is accessible only through an authenticated GCP IAP SSH tunnel, in-transit game and map-download traffic is not TLS-encrypted.
- **Legacy WebAdmin CSRF & Ephemeral Bans:** UT2004's `xWebAdmin.UTServerAdmin` uses HTTP Basic Auth without CSRF tokens. When `.\scripts\webadmin.ps1` is active, open `http://127.0.0.1:8080/ServerAdmin` in a dedicated Incognito/Private browser window with no untrusted tabs open, and close the tunnel immediately when finished. Because `ut2004-init` regenerates `UT2004.ini` from pristine `Default.ini` on every restart or crash, temporary in-game/WebAdmin bans reset across restarts.
- **No Absolute Security Guarantee:** Container sandboxing (`read_only` rootfs, dropped Linux capabilities, non-root `UID 1000`), `DOCKER-USER` outbound/metadata isolation, UDP rate-limiting, and GeoIP filtering are defense-in-depth mitigations—not a guarantee against vulnerabilities in legacy game engine code, third-party patches/mods, Linux kernel networking, or cloud misconfiguration.

You deploy and operate this software **entirely at your own risk**. See [LICENSE](./LICENSE) for full warranty and liability disclaimers.
