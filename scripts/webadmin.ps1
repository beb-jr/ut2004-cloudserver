[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$ProjectId = "",

    [Parameter(Mandatory = $false)]
    [string]$Zone = "",

    [Parameter(Mandatory = $false)]
    [string]$InstanceName = "",

    [Parameter(Mandatory = $false)]
    [int]$LocalPort = 8080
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

$adminUser = "(check terraform.tfvars)"
$adminPass = "(run: terraform -chdir=terraform output -raw webadmin_password)"
try { $adminUser = Get-TerraformOutput -Name "webadmin_username" } catch {}
try { $adminPass = Get-TerraformOutput -Name "webadmin_password" } catch {}

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "Opening secure GCP IAP SSH tunnel to UT2004 WebAdmin..." -ForegroundColor Cyan
Write-Host ""
Write-Host "Open in your browser (tip: use an Incognito/Private window):" -ForegroundColor Yellow
Write-Host "  http://127.0.0.1:${LocalPort}/ServerAdmin"
Write-Host ""
Write-Host "Credentials:" -ForegroundColor Yellow
Write-Host "  Username: $adminUser"
Write-Host "  Password: $adminPass"
Write-Host ""
Write-Host "Press Ctrl+C in this window to close the tunnel."
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host ""

& gcloud compute ssh $InstanceName `
    --zone=$Zone `
    --project=$ProjectId `
    --tunnel-through-iap `
    --ssh-flag="-L" `
    --ssh-flag="127.0.0.1:${LocalPort}:127.0.0.1:8080" `
    --command="echo 'WebAdmin tunnel open! Press Ctrl+C to close.'; exec sleep infinity"
