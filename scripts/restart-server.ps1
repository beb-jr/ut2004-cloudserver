[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$ProjectId = "",

    [Parameter(Mandatory = $false)]
    [string]$Zone = "",

    [Parameter(Mandatory = $false)]
    [string]$InstanceName = "",

    [Parameter(Mandatory = $false)]
    [switch]$WaitOnly,

    [Parameter(Mandatory = $false)]
    [switch]$QuietSummary,

    [Parameter(Mandatory = $false)]
    [int]$SshMaxAttempts = 12
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Get-TerraformOutput {
    param([string]$Name)
    $tfDir = Join-Path $PSScriptRoot "..\terraform"
    $value = & terraform "-chdir=$tfDir" output -raw $Name
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($value)) {
        throw "Failed to read Terraform output '$Name' from $tfDir. Run 'terraform apply' first or pass parameters explicitly."
    }
    return $value.Trim()
}

if (-not (Get-Command gcloud -ErrorAction SilentlyContinue)) {
    throw "gcloud CLI not found in PATH. Install Google Cloud SDK first: https://cloud.google.com/sdk/docs/install"
}

if ([string]::IsNullOrWhiteSpace($ProjectId))    { $ProjectId    = Get-TerraformOutput -Name "project_id" }
if ([string]::IsNullOrWhiteSpace($Zone))         { $Zone         = Get-TerraformOutput -Name "zone" }
if ([string]::IsNullOrWhiteSpace($InstanceName)) { $InstanceName = Get-TerraformOutput -Name "instance_name" }

Write-Host "Checking VM status for '$InstanceName' ($Zone)..." -ForegroundColor Cyan
$status = (& gcloud compute instances describe $InstanceName --zone=$Zone --project=$ProjectId --format="get(status)").Trim()
if ($LASTEXITCODE -ne 0) {
    throw "Failed to inspect VM '$InstanceName'."
}
if ($status -ne "RUNNING") {
    Write-Host "VM is currently '$status'. Starting '$InstanceName'..." -ForegroundColor Yellow
    & gcloud compute instances start $InstanceName --zone=$Zone --project=$ProjectId
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to start VM '$InstanceName'."
    }
}

Write-Host "Connecting to '$InstanceName' via IAP SSH..." -ForegroundColor Cyan
$sshReady = $false
for ($attempt = 1; $attempt -le $SshMaxAttempts; $attempt++) {
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $null = & gcloud compute ssh $InstanceName --zone=$Zone --project=$ProjectId --tunnel-through-iap --command="true" 2>&1
        $probeExit = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
    if ($probeExit -eq 0) {
        $sshReady = $true
        break
    }
    if ($attempt -lt $SshMaxAttempts) {
        Write-Host "  Waiting for VM SSH via IAP (attempt $attempt/$SshMaxAttempts)..." -ForegroundColor DarkGray
        Start-Sleep -Seconds 5
    }
}

if (-not $sshReady) {
    throw "Timed out waiting for IAP SSH on '$InstanceName' after $SshMaxAttempts attempts."
}

$mode = if ($WaitOnly) { "wait" } else { "restart" }
$actionLabel = if ($WaitOnly) { "Waiting for UT2004 server startup (live logs)..." } else { "Restarting ut2004-server service (live logs)..." }
Write-Host $actionLabel -ForegroundColor Cyan
Write-Host ""

$remoteScript = @'
set -euo pipefail
MODE="${1:-restart}"
JPID=""
cleanup() {
  if [ -n "${JPID}" ]; then
    kill "${JPID}" 2>/dev/null || true
    wait "${JPID}" 2>/dev/null || true
    JPID=""
  fi
}
trap cleanup EXIT

unit_load() { systemctl show -p LoadState --value "$1" 2>/dev/null || echo "not-found"; }
unit_state() { systemctl show -p ActiveState --value "$1" 2>/dev/null || echo "unknown"; }
unit_result() { systemctl show -p Result --value "$1" 2>/dev/null || echo "unknown"; }
service_busy() {
  local u="$1"
  [ "$(unit_load "$u")" = "loaded" ] || return 1
  local st jobs
  st="$(unit_state "$u")"
  jobs="$(systemctl list-jobs --no-legend 2>/dev/null | awk -v u="$u" '$2==u {c++} END {print c+0}')"
  if [ "${jobs}" -gt 0 ]; then return 0; fi
  case "$st" in activating|deactivating|reloading) return 0 ;; esac
  return 1
}
ctrs_summary() {
  if ! command -v docker >/dev/null 2>&1; then echo "docker-not-installed"; return; fi
  local out
  out="$(docker ps --filter name=ut2004 --format '{{.Names}}={{.Status}}' 2>/dev/null | paste -sd, - || true)"
  echo "${out:-none}"
}
stream_boot() {
  local start_ts last_hb
  start_ts="$(date +%s)"
  last_hb="${start_ts}"
  echo "Streaming boot logs (google-startup-scripts / ut2004-server)..."
  journalctl -b -u google-startup-scripts.service -u ut2004-server.service -n 20 -f --no-pager -o cat &
  JPID=$!
  while service_busy google-startup-scripts.service || service_busy ut2004-server.service; do
    sleep 2
    local now elapsed
    now="$(date +%s)"
    elapsed=$((now - start_ts))
    if [ $((now - last_hb)) -ge 20 ]; then
      echo "[progress ${elapsed}s] startup=$(unit_state google-startup-scripts.service) ut2004=$(unit_state ut2004-server.service) | containers: $(ctrs_summary)"
      last_hb="${now}"
    fi
    if [ "${elapsed}" -ge 960 ]; then
      echo "ERROR: Timed out waiting for initial VM boot after ${elapsed}s." >&2
      exit 1
    fi
  done
  sleep 2
  cleanup
}

if service_busy google-startup-scripts.service; then
  echo "Initial VM startup script is still running; waiting for it to finish..."
  stream_boot
elif [ ! -f /etc/systemd/system/ut2004-server.service ]; then
  echo "Waiting for initial VM startup script to start..."
  for _ in $(seq 1 10); do
    if service_busy google-startup-scripts.service || [ -f /etc/systemd/system/ut2004-server.service ]; then
      break
    fi
    sleep 2
  done
  if service_busy google-startup-scripts.service || service_busy ut2004-server.service; then
    stream_boot
  fi
elif [ "${MODE}" = "wait" ] && [ "$(unit_state ut2004-server.service)" != "active" ]; then
  echo "Waiting for boot services to start..."
  for _ in $(seq 1 10); do
    if service_busy google-startup-scripts.service || service_busy ut2004-server.service || [ "$(unit_state ut2004-server.service)" = "active" ]; then
      break
    fi
    sleep 2
  done
  if service_busy google-startup-scripts.service || service_busy ut2004-server.service; then
    stream_boot
  fi
fi

if [ ! -f /etc/systemd/system/ut2004-server.service ]; then
  echo "ERROR: /etc/systemd/system/ut2004-server.service not found. Check: sudo journalctl -b -u google-startup-scripts.service" >&2
  exit 1
fi

if [ "${MODE}" = "restart" ]; then
  SINCE_EPOCH="$(date +%s)"
  echo "Triggering systemctl restart --no-block ut2004-server.service..."
  systemctl restart --no-block ut2004-server.service
  journalctl -u ut2004-server.service --since "@${SINCE_EPOCH}" -f --no-pager -o cat &
  JPID=$!
  START_TS="$(date +%s)"
  LAST_HB="${START_TS}"
  sleep 1
  while service_busy ut2004-server.service; do
    sleep 2
    NOW="$(date +%s)"
    ELAPSED=$((NOW - START_TS))
    if [ $((NOW - LAST_HB)) -ge 20 ]; then
      echo "[progress ${ELAPSED}s] ut2004-server.service=$(unit_state ut2004-server.service) | containers: $(ctrs_summary)"
      LAST_HB="${NOW}"
    fi
    if [ "${ELAPSED}" -ge 960 ]; then
      echo "ERROR: Timed out waiting for ut2004-server.service after ${ELAPSED}s." >&2
      exit 1
    fi
  done
  sleep 2
  cleanup
fi

ACTIVE="$(unit_state ut2004-server.service)"
RESULT="$(unit_result ut2004-server.service)"
echo ""
echo "Service status: ActiveState=${ACTIVE}, Result=${RESULT}"
if [ "${ACTIVE}" != "active" ] || [ "${RESULT}" != "success" ]; then
  echo "ERROR: ut2004-server.service did not reach active/success." >&2
  exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "ERROR: Docker is not installed." >&2
  exit 1
fi

SRV_RUN="$(docker inspect -f '{{.State.Running}}' ut2004-server 2>/dev/null || echo false)"
if [ "${SRV_RUN}" != "true" ]; then
  echo "ERROR: Container 'ut2004-server' is not running. Check whether base assets have been uploaded to GCS." >&2
  docker ps -a --filter name=ut2004 --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' || true
  exit 1
fi

RED_RUN="$(docker inspect -f '{{.State.Running}}' ut2004-redirect 2>/dev/null || echo false)"
if [ "${RED_RUN}" != "true" ]; then
  echo "WARNING: Container 'ut2004-redirect' is not running." >&2
fi

echo ""
echo "Running UT2004 containers:"
docker ps --filter name=ut2004 --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
echo ""
echo "Recent ut2004-server logs:"
docker logs --tail 15 ut2004-server 2>&1 || true
'@

$remoteScriptLf = ($remoteScript -replace "`r`n", "`n") -replace "`r", "`n"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$rawBytes = $utf8NoBom.GetBytes($remoteScriptLf)
$ms = New-Object System.IO.MemoryStream
$gz = New-Object System.IO.Compression.GZipStream($ms, [System.IO.Compression.CompressionMode]::Compress, $true)
$gz.Write($rawBytes, 0, $rawBytes.Length)
$gz.Dispose()
$b64 = [Convert]::ToBase64String($ms.ToArray())
$ms.Dispose()

& gcloud compute ssh $InstanceName `
    --zone=$Zone `
    --project=$ProjectId `
    --tunnel-through-iap `
    --command="echo $b64 | base64 -d | gzip -d | sudo bash -s -- $mode"

if ($LASTEXITCODE -ne 0) {
    throw "Server $mode failed (exit code $LASTEXITCODE)."
}

if (-not $QuietSummary) {
    $externalIp = ""
    $redirectPort = "8081"
    $gamePassword = "(run: terraform -chdir=terraform output -raw game_password)"
    $dnsHostname = ""
    try {
        $externalIp = (& gcloud compute instances describe $InstanceName --zone=$Zone --project=$ProjectId --format="get(networkInterfaces[0].accessConfigs[0].natIP)").Trim()
    }
    catch {}
    try { $redirectPort = Get-TerraformOutput -Name "redirect_port" } catch {}
    try { $gamePassword = Get-TerraformOutput -Name "game_password" } catch {}
    try {
        $tfDir = Join-Path $PSScriptRoot "..\terraform"
        $dnsOut = & terraform "-chdir=$tfDir" output -raw dns_hostname 2>$null
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($dnsOut)) {
            $dnsHostname = $dnsOut.Trim()
        }
    }
    catch {}

    $joinHost = if (-not [string]::IsNullOrWhiteSpace($dnsHostname)) { $dnsHostname } elseif (-not [string]::IsNullOrWhiteSpace($externalIp)) { $externalIp } else { "<EXTERNAL_IP>" }

    Write-Host ""
    Write-Host "==========================================================" -ForegroundColor Green
    Write-Host "UT2004 Server is UP and READY!" -ForegroundColor Green
    Write-Host ""
    Write-Host "Share this in Discord:" -ForegroundColor Yellow
    Write-Host "  UT2004 is up! Press ~ (or F5) and run:"
    Write-Host "    open ${joinHost}:7777"
    Write-Host "  Password: $gamePassword"
    Write-Host ""
    if (-not [string]::IsNullOrWhiteSpace($dnsHostname)) {
        Write-Host "DNS Hostname:    $dnsHostname"
    }
    if (-not [string]::IsNullOrWhiteSpace($externalIp)) {
        Write-Host "External IP:     $externalIp"
    }
    Write-Host "FastDL Redirect: http://${joinHost}:${redirectPort}/<token-gated>/ (auto-sent to joined players)"
    Write-Host "WebAdmin Panel:  .\scripts\webadmin.ps1"
    Write-Host "Shut down later: .\scripts\stop.ps1"
    Write-Host "==========================================================" -ForegroundColor Green
}
