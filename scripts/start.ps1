[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$ProjectId = "",

    [Parameter(Mandatory = $false)]
    [string]$Zone = "",

    [Parameter(Mandatory = $false)]
    [string]$InstanceName = "",

    [Parameter(Mandatory = $false)]
    [switch]$NoWait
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

$redirectPort = "8081"
$gamePassword = "(run: terraform -chdir=terraform output -raw game_password)"
$dnsHostname = ""
try { $redirectPort = Get-TerraformOutput -Name "redirect_port" } catch {}
try { $gamePassword = Get-TerraformOutput -Name "game_password" } catch {}
try { $dnsHostname  = (& terraform "-chdir=$(Join-Path $PSScriptRoot '..\terraform')" output -raw dns_hostname 2>$null).Trim() } catch {}

Write-Host "Starting UT2004 server VM '$InstanceName' ($Zone)..." -ForegroundColor Cyan
& gcloud compute instances start $InstanceName --zone=$Zone --project=$ProjectId
if ($LASTEXITCODE -ne 0) {
    throw "Failed to start VM '$InstanceName'."
}

$externalIp = ""
for ($i = 0; $i -lt 15; $i++) {
    $externalIp = (& gcloud compute instances describe $InstanceName --zone=$Zone --project=$ProjectId --format="get(networkInterfaces[0].accessConfigs[0].natIP)").Trim()
    if (-not [string]::IsNullOrWhiteSpace($externalIp)) {
        break
    }
    Start-Sleep -Seconds 2
}

if ([string]::IsNullOrWhiteSpace($externalIp)) {
    throw "VM started, but external IP could not be retrieved yet. Try checking GCP Console."
}

$joinHost = if (-not [string]::IsNullOrWhiteSpace($dnsHostname)) { $dnsHostname } else { $externalIp }

if ($NoWait) {
    Write-Host ""
    Write-Host "==========================================================" -ForegroundColor Green
    Write-Host "UT2004 Server VM is RUNNING!" -ForegroundColor Green
    Write-Host "Allow ~30 seconds for Docker & UT2004 to finish booting."
}
else {
    Write-Host ""
    Write-Host "Waiting for UT2004 server to finish booting (streaming live logs)..." -ForegroundColor Cyan
    & (Join-Path $PSScriptRoot "restart-server.ps1") -ProjectId $ProjectId -Zone $Zone -InstanceName $InstanceName -WaitOnly -QuietSummary
    Write-Host ""
    Write-Host "==========================================================" -ForegroundColor Green
    Write-Host "UT2004 Server is READY!" -ForegroundColor Green
}
Write-Host ""
Write-Host "Share this in Discord:" -ForegroundColor Yellow
Write-Host "  UT2004 is up! Press ~ (or F5) and run:"
Write-Host "    open ${joinHost}:7777"
Write-Host "  Password: $gamePassword"
Write-Host ""
if (-not [string]::IsNullOrWhiteSpace($dnsHostname)) {
    Write-Host "DNS Hostname:    $dnsHostname (updating -> $externalIp)"
}
Write-Host "External IP:     $externalIp"
Write-Host "FastDL Redirect: http://${joinHost}:${redirectPort}/<token-gated>/ (auto-sent to joined players)"
Write-Host "WebAdmin Panel:  .\scripts\webadmin.ps1"
Write-Host "Shut down later: .\scripts\stop.ps1"
Write-Host "==========================================================" -ForegroundColor Green
