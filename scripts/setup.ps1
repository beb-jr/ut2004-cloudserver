[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$Ut2004Path = "",

    [Parameter(Mandatory = $false)]
    [switch]$SkipTerraform,

    [Parameter(Mandatory = $false)]
    [switch]$SkipAssetUpload,

    [Parameter(Mandatory = $false)]
    [switch]$SkipRecommendedMods,

    [Parameter(Mandatory = $false)]
    [switch]$EnableQueryPort,

    [Parameter(Mandatory = $false)]
    [switch]$SkipStart
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$tfDir = Join-Path $repoRoot "terraform"
$tfvarsPath = Join-Path $tfDir "terraform.tfvars"
$tfvarsExamplePath = Join-Path $tfDir "terraform.tfvars.example"
$tfstatePath = Join-Path $tfDir "terraform.tfstate"

function Read-YesNo {
    param(
        [string]$Prompt,
        [bool]$DefaultYes = $true
    )
    $hint = if ($DefaultYes) { "[Y/n]" } else { "[y/N]" }
    while ($true) {
        $reply = (Read-Host "$Prompt $hint").Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($reply)) {
            return $DefaultYes
        }
        if ($reply -in @("y", "yes")) {
            return $true
        }
        if ($reply -in @("n", "no")) {
            return $false
        }
        Write-Host "  Please enter 'y' or 'n'." -ForegroundColor Yellow
    }
}

function Set-TfvarsBoolSetting {
    param(
        [string]$FilePath,
        [string]$Key,
        [bool]$Value,
        [string]$InsertAfterKey = ""
    )
    $raw = [System.IO.File]::ReadAllText($FilePath)
    $eol = if ($raw.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = New-Object System.Collections.Generic.List[string]
    if ($raw.Length -gt 0) {
        $split = $raw -split "\r?\n"
        foreach ($l in $split) { $lines.Add($l) }
        if ($raw.EndsWith("`n")) { $lines.RemoveAt($lines.Count - 1) }
    }
    $valStr = if ($Value) { "true" } else { "false" }
    $newLine = "$Key = $valStr"
    $updated = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match "^\s*#?\s*$([regex]::Escape($Key))\s*=") {
            $lines[$i] = $newLine
            $updated = $true
            break
        }
    }
    if (-not $updated) {
        $insertIdx = -1
        if (-not [string]::IsNullOrWhiteSpace($InsertAfterKey)) {
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if ($lines[$i] -match "^\s*$([regex]::Escape($InsertAfterKey))\s*=") {
                    $insertIdx = $i + 1
                    break
                }
            }
        }
        if ($insertIdx -ge 0) {
            $lines.Insert($insertIdx, $newLine)
        }
        else {
            $lines.Add($newLine)
        }
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($FilePath, (($lines -join $eol) + $eol), $utf8NoBom)
}

function Get-TerraformOutputSafe {
    param(
        [string]$Name,
        [switch]$Required
    )
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $value = & terraform "-chdir=$tfDir" output -raw $Name 2>$null
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
    if ($exitCode -ne 0 -or [string]::IsNullOrWhiteSpace($value)) {
        if ($Required) {
            throw "Failed to read required Terraform output '$Name' from $tfDir. Run 'terraform apply' first."
        }
        return ""
    }
    return $value.Trim()
}

function Test-Ut2004Folder {
    param([string]$PathToCheck)
    if ([string]::IsNullOrWhiteSpace($PathToCheck) -or -not (Test-Path -LiteralPath $PathToCheck -PathType Container)) {
        Write-Host "  Folder not found: $PathToCheck" -ForegroundColor Red
        return $false
    }
    $requiredDirs = @("Maps", "System", "Textures", "StaticMeshes", "Sounds", "Animations", "Web")
    $missing = @()
    foreach ($dir in $requiredDirs) {
        if (-not (Test-Path -LiteralPath (Join-Path $PathToCheck $dir) -PathType Container)) {
            $missing += $dir
        }
    }
    if ($missing.Count -gt 0) {
        Write-Host "  Missing required UT2004 subfolder(s): $($missing -join ', ')" -ForegroundColor Red
        return $false
    }
    return $true
}

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  UT2004 Cloud Server - Guided First-Run Setup" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "This script walks through prerequisites, Terraform provisioning,"
Write-Host "base asset upload, optional mods, and the first live server start."
Write-Host ""

# ------------------------------------------------------------------
# Step 1: Prerequisites & Terraform Config
# ------------------------------------------------------------------
Write-Host "[1/5] Checking prerequisites & Terraform configuration..." -ForegroundColor Cyan

$missingTools = @()
foreach ($tool in @("terraform", "gcloud", "tar.exe")) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        $missingTools += $tool
    }
}
if ($missingTools.Count -gt 0) {
    throw "Missing required tool(s) in PATH: $($missingTools -join ', '). Install them (e.g., winget install Hashicorp.Terraform; winget install Google.CloudSDK) and re-run setup."
}
Write-Host "  Found terraform, gcloud, and tar.exe." -ForegroundColor Green

$prevEap = $ErrorActionPreference
try {
    $ErrorActionPreference = "Continue"
    $activeAccount = (& gcloud auth list --filter="status:ACTIVE" --format="value(account)" 2>$null | Out-String).Trim()
}
finally {
    $ErrorActionPreference = $prevEap
}

if ([string]::IsNullOrWhiteSpace($activeAccount)) {
    Write-Host "  No active gcloud account found." -ForegroundColor Yellow
    if (Read-YesNo -Prompt "  Run 'gcloud auth login' now?" -DefaultYes $true) {
        & gcloud auth login
        if ($LASTEXITCODE -ne 0) {
            throw "gcloud auth login failed."
        }
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = "Continue"
            $activeAccount = (& gcloud auth list --filter="status:ACTIVE" --format="value(account)" 2>$null | Out-String).Trim()
        }
        finally {
            $ErrorActionPreference = $prevEap
        }
        Write-Host "  Authenticated as: $activeAccount" -ForegroundColor Green
    }
    else {
        throw "Please run 'gcloud auth login' and 'gcloud auth application-default login' first."
    }
}
else {
    Write-Host "  Authenticated gcloud account: $activeAccount" -ForegroundColor Green
}

if (-not (Test-Path -LiteralPath $tfvarsPath -PathType Leaf)) {
    Write-Host "  terraform\terraform.tfvars does not exist yet." -ForegroundColor Yellow
    if ((Test-Path -LiteralPath $tfvarsExamplePath -PathType Leaf) -and (Read-YesNo -Prompt "  Copy terraform.tfvars.example to terraform.tfvars now?" -DefaultYes $true)) {
        Copy-Item -LiteralPath $tfvarsExamplePath -Destination $tfvarsPath
        Write-Host "  Created $tfvarsPath" -ForegroundColor Green
        Write-Host "  Edit it to set your GCP project_id (and optionally game_password, DNS, etc.)." -ForegroundColor Yellow
        $null = Read-Host "  Press Enter when you have finished editing terraform\terraform.tfvars"
    }
    else {
        throw "Create terraform\terraform.tfvars from terraform\terraform.tfvars.example and re-run setup."
    }
}

while ($true) {
    $hasPlaceholderProject = $false
    foreach ($line in (Get-Content -LiteralPath $tfvarsPath)) {
        if ($line -match '^\s*project_id\s*=\s*"your-gcp-project-id"\s*(#.*)?$') {
            $hasPlaceholderProject = $true
            break
        }
    }
    if (-not $hasPlaceholderProject) {
        break
    }
    Write-Host "  terraform\terraform.tfvars still has the placeholder project_id ('your-gcp-project-id')." -ForegroundColor Yellow
    $null = Read-Host "  Update project_id in terraform\terraform.tfvars, then press Enter to re-check"
}

$defaultQueryPort = $false
foreach ($line in (Get-Content -LiteralPath $tfvarsPath)) {
    if ($line -match '^\s*enable_query_port\s*=\s*(true|false)\b') {
        $defaultQueryPort = ($Matches[1].ToLowerInvariant() -eq "true")
        break
    }
}
if ($PSBoundParameters.ContainsKey("EnableQueryPort")) {
    $selectedQueryPort = [bool]$EnableQueryPort
    $qpLabel = if ($selectedQueryPort) { "ENABLED" } else { "CLOSED (default)" }
    Write-Host "  UDP 7778 query port (-EnableQueryPort): $qpLabel" -ForegroundColor Cyan
}
else {
    Write-Host ""
    Write-Host "  Optional: UT2004 UDP query port (7778/udp)" -ForegroundColor Cyan
    Write-Host "    - Closed by default (recommended): stealth against scanners; friends join via console 'open host:7777'."
    Write-Host "    - Open (opt-in): lets UT2004's Favorites browser tab ping server status, map, and player count."
    $selectedQueryPort = Read-YesNo -Prompt "  Open UDP 7778 query port for UT2004 Favorites browser pings?" -DefaultYes $defaultQueryPort
}
Set-TfvarsBoolSetting -FilePath $tfvarsPath -Key "enable_query_port" -Value $selectedQueryPort -InsertAfterKey "enable_us_geo_restriction"
$qpValueText = if ($selectedQueryPort) { "true" } else { "false" }
Write-Host "  Saved enable_query_port = $qpValueText in terraform\terraform.tfvars." -ForegroundColor Green

Write-Host "  terraform\terraform.tfvars is ready." -ForegroundColor Green
Write-Host ""

# ------------------------------------------------------------------
# Step 2: Provision GCP Infrastructure (Terraform)
# ------------------------------------------------------------------
Write-Host "[2/5] GCP infrastructure (Terraform)..." -ForegroundColor Cyan
if ($SkipTerraform) {
    Write-Host "  Skipping Terraform (-SkipTerraform specified)." -ForegroundColor DarkGray
}
else {
    $runTf = $true
    if (Test-Path -LiteralPath $tfstatePath -PathType Leaf) {
        $runTf = Read-YesNo -Prompt "  Terraform state already exists. Run 'terraform init' & 'terraform apply' now?" -DefaultYes $true
    }
    if ($runTf) {
        Write-Host "  Running terraform init..." -ForegroundColor Cyan
        & terraform "-chdir=$tfDir" init
        if ($LASTEXITCODE -ne 0) {
            throw "terraform init failed (exit code $LASTEXITCODE)."
        }
        Write-Host ""
        Write-Host "  Running terraform apply..." -ForegroundColor Cyan
        Write-Host "  (Terraform may prompt for game_password if not set in tfvars, and 'yes' to confirm.)" -ForegroundColor DarkGray
        & terraform "-chdir=$tfDir" apply
        if ($LASTEXITCODE -ne 0) {
            throw "terraform apply failed (exit code $LASTEXITCODE)."
        }
    }
    else {
        Write-Host "  Keeping existing Terraform infrastructure." -ForegroundColor DarkGray
    }
}

$projectId    = Get-TerraformOutputSafe -Name "project_id" -Required
$zone         = Get-TerraformOutputSafe -Name "zone" -Required
$instanceName = Get-TerraformOutputSafe -Name "instance_name" -Required
$assetsBucket = Get-TerraformOutputSafe -Name "assets_bucket" -Required
$redirectPort = Get-TerraformOutputSafe -Name "redirect_port"
if ([string]::IsNullOrWhiteSpace($redirectPort)) { $redirectPort = "8081" }
$dnsHostname  = Get-TerraformOutputSafe -Name "dns_hostname"
$gamePassword = Get-TerraformOutputSafe -Name "game_password"
if ([string]::IsNullOrWhiteSpace($gamePassword)) { $gamePassword = "(run: terraform -chdir=terraform output -raw game_password)" }

Write-Host "  Project: $projectId | Zone: $zone | VM: $instanceName | Bucket: $assetsBucket" -ForegroundColor Green
Write-Host ""

# ------------------------------------------------------------------
# Step 3: Upload Base UT2004 Server Assets
# ------------------------------------------------------------------
Write-Host "[3/5] Base UT2004 server assets..." -ForegroundColor Cyan
if ($SkipAssetUpload) {
    Write-Host "  Skipping base asset upload (-SkipAssetUpload specified)." -ForegroundColor DarkGray
}
else {
    $baseObject = "gs://$assetsBucket/base/ut2004-base.tar.gz"
    Write-Host "  Checking if base UT2004 archive already exists in $baseObject..."
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $null = & gcloud storage objects describe $baseObject --format="value(name)" 2>&1
        $baseExists = ($LASTEXITCODE -eq 0)
    }
    finally {
        $ErrorActionPreference = $prevEap
    }

    $doUpload = $true
    if ($baseExists) {
        Write-Host "  Base archive already exists in GCS." -ForegroundColor Green
        $doUpload = Read-YesNo -Prompt "  Re-upload base UT2004 archive from your local UT2004 folder?" -DefaultYes $false
    }

    if ($doUpload) {
        $candidatePath = $Ut2004Path.Trim().Trim('"').Trim("'")
        while (-not (Test-Ut2004Folder -PathToCheck $candidatePath)) {
            $entered = Read-Host "  Enter path to your local UT2004 installation folder (e.g., C:\Games\UT2004)"
            $candidatePath = $entered.Trim().Trim('"').Trim("'")
        }
        $resolvedUtPath = (Resolve-Path -LiteralPath $candidatePath).Path
        Write-Host ""
        & (Join-Path $PSScriptRoot "upload-assets.ps1") -Ut2004Path $resolvedUtPath -BucketName $assetsBucket
    }
    else {
        Write-Host "  Keeping existing base archive in GCS." -ForegroundColor DarkGray
    }
}
Write-Host ""

# ------------------------------------------------------------------
# Step 4: Mods (Recommended + Optional Custom Mods)
# ------------------------------------------------------------------
Write-Host "[4/5] Mods (recommended + optional custom mods)..." -ForegroundColor Cyan
if ($SkipRecommendedMods) {
    Write-Host "  Skipping recommended mods (-SkipRecommendedMods specified)." -ForegroundColor DarkGray
}
else {
    Write-Host "  Checking existing files in gs://$assetsBucket/mods/..."
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $existingMods = (& gcloud storage ls "gs://$assetsBucket/mods/" 2>$null | Out-String).Trim()
        $hasMods = ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($existingMods))
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
    if ($hasMods) {
        $modLines = @($existingMods -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        Write-Host "  Found $($modLines.Count) existing file(s) in gs://$assetsBucket/mods/." -ForegroundColor Green
    }

    if (Read-YesNo -Prompt "  Install recommended mods (3SPN v3.141 TAM/Freon, SmarterBots, UTComp v1.7a)?" -DefaultYes $true) {
        & (Join-Path $PSScriptRoot "install-recommended-mods.ps1") -BucketName $assetsBucket -SkipNextSteps
    }
    else {
        Write-Host "  Skipping recommended mods." -ForegroundColor DarkGray
    }
}

Write-Host ""
if (Read-YesNo -Prompt "  Do you have any additional custom maps or mods to upload?" -DefaultYes $false) {
    while ($true) {
        $modInput = (Read-Host "  Enter path to a custom mod file/folder (press Enter when done)").Trim().Trim('"').Trim("'")
        if ([string]::IsNullOrWhiteSpace($modInput)) {
            break
        }
        if (-not (Test-Path -LiteralPath $modInput)) {
            Write-Host "  Path not found: $modInput" -ForegroundColor Red
            continue
        }
        & (Join-Path $PSScriptRoot "upload-mod.ps1") -ModPath $modInput -BucketName $assetsBucket
    }
}
Write-Host ""

# ------------------------------------------------------------------
# Step 5: First Server Start & Live Build Progress
# ------------------------------------------------------------------
Write-Host "[5/5] First server start & live build progress..." -ForegroundColor Cyan
if ($SkipStart) {
    Write-Host "  Skipping server start (-SkipStart specified)." -ForegroundColor DarkGray
    Write-Host "  Start anytime with: .\scripts\restart-server.ps1" -ForegroundColor Yellow
}
else {
    Write-Host "  The very first start typically takes ~3-7 minutes while the VM downloads"
    Write-Host "  and extracts your assets, builds the Docker image with the OldUnreal patch,"
    Write-Host "  and compresses any mod .uz2 redirect files. Live logs will stream below."
    Write-Host ""
    & (Join-Path $PSScriptRoot "restart-server.ps1") -ProjectId $projectId -Zone $zone -InstanceName $instanceName -QuietSummary
}

$externalIp = ""
$prevEap = $ErrorActionPreference
try {
    $ErrorActionPreference = "Continue"
    $ipOut = & gcloud compute instances describe $instanceName --zone=$zone --project=$projectId --format="get(networkInterfaces[0].accessConfigs[0].natIP)" 2>$null
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($ipOut)) {
        $externalIp = $ipOut.Trim()
    }
}
finally {
    $ErrorActionPreference = $prevEap
}

$joinHost = if (-not [string]::IsNullOrWhiteSpace($dnsHostname)) { $dnsHostname } elseif (-not [string]::IsNullOrWhiteSpace($externalIp)) { $externalIp } else { "<EXTERNAL_IP>" }

Write-Host ""
Write-Host "==========================================================" -ForegroundColor Green
Write-Host "  Setup Complete!" -ForegroundColor Green
Write-Host "==========================================================" -ForegroundColor Green
Write-Host ""
Write-Host "Share this in Discord:" -ForegroundColor Yellow
Write-Host "  UT2004 is up! Press ~ (or F5) and run:"
Write-Host "    open ${joinHost}:7777"
Write-Host "  Password: $gamePassword"
Write-Host ""
if (-not [string]::IsNullOrWhiteSpace($dnsHostname)) {
    Write-Host "DNS Hostname:     $dnsHostname"
}
if (-not [string]::IsNullOrWhiteSpace($externalIp)) {
    Write-Host "External IP:      $externalIp"
}
Write-Host "FastDL Redirect:  http://${joinHost}:${redirectPort}/<token-gated>/ (auto-sent to joined players)"
Write-Host ""
Write-Host "Day-to-day commands:" -ForegroundColor Cyan
Write-Host "  Start game night:    .\scripts\start.ps1"
Write-Host "  Stop VM (save $):    .\scripts\stop.ps1"
Write-Host "  Open WebAdmin:       .\scripts\webadmin.ps1"
Write-Host "  Restart with logs:   .\scripts\restart-server.ps1"
Write-Host "==========================================================" -ForegroundColor Green
