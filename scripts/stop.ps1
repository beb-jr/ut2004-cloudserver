[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$ProjectId = "",

    [Parameter(Mandatory = $false)]
    [string]$Zone = "",

    [Parameter(Mandatory = $false)]
    [string]$InstanceName = ""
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

Write-Host "Stopping UT2004 server VM '$InstanceName' ($Zone)..." -ForegroundColor Cyan
& gcloud compute instances stop $InstanceName --zone=$Zone --project=$ProjectId
if ($LASTEXITCODE -ne 0) {
    throw "Failed to stop VM '$InstanceName'."
}

$status = (& gcloud compute instances describe $InstanceName --zone=$Zone --project=$ProjectId --format="get(status)").Trim()
Write-Host "VM status: $status" -ForegroundColor Green
if ($status -eq "TERMINATED") {
    Write-Host "Compute billing is now paused (only small disk/GCS storage fees apply)." -ForegroundColor Yellow
}
