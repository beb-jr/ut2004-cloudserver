[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ModPath,

    [Parameter(Mandatory = $false)]
    [string]$BucketName = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Get-TerraformOutput {
    param([string]$Name)
    $tfDir = Join-Path $PSScriptRoot "..\terraform"
    $value = & terraform "-chdir=$tfDir" output -raw $Name
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($value)) {
        throw "Failed to read Terraform output '$Name' from $tfDir. Run 'terraform apply' first or pass -BucketName explicitly."
    }
    return $value.Trim()
}

if (-not (Get-Command gcloud -ErrorAction SilentlyContinue)) {
    throw "gcloud CLI not found in PATH. Install Google Cloud SDK first: https://cloud.google.com/sdk/docs/install"
}

if ([string]::IsNullOrWhiteSpace($BucketName)) {
    $BucketName = Get-TerraformOutput -Name "assets_bucket"
}

$resolvedModPath = (Resolve-Path -LiteralPath $ModPath).Path
$allowedExts = @(".ut2", ".u", ".utx", ".usx", ".uax", ".ukx", ".int", ".ucl", ".ini", ".noserverpackage")
$reservedInis = @("ut2004.ini", "default.ini", "user.ini", "defuser.ini", "xadmin.ini", "build.ini", "defunrealed.ini", "mapvotehistory.ini")
$reservedPackages = @(
    "assaultbp.u", "bonuspack.u", "core.u", "editor.u", "engine.u", "fire.u",
    "gameplay.u", "gui2k4.u", "ipdrv.u", "onslaught.u", "onslaughtbp.u",
    "onslaughtfull.u", "skaarjpack.u", "skaarjpack_rc.u", "streamlinefx.u",
    "unrealed.u", "unrealgame.u", "ut2k4assault.u", "ut2k4assaultfull.u",
    "utclassic.u", "utv2004c.u", "utv2004s.u", "uweb.u", "vehicles.u",
    "xadmin.u", "xeffects.u", "xgame.u", "xgame_rc.u", "xinterface.u",
    "xpickups.u", "xpickups_rc.u", "xvoting.u", "xweapons.u", "xweapons_rc.u",
    "xwebadmin.u"
)
$reservedSystemStems = @($reservedPackages | ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_) }) + @(
    "ut2004", "alaudio", "d3ddrv", "opengldrv", "sdl", "window", "windrv", "xmldrv"
)

$files = @()
if (Test-Path -LiteralPath $resolvedModPath -PathType Leaf) {
    $item = Get-Item -LiteralPath $resolvedModPath
    if (-not ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        $ext = $item.Extension.ToLowerInvariant()
        $nameLower = $item.Name.ToLowerInvariant()
        $stemLower = [System.IO.Path]::GetFileNameWithoutExtension($nameLower)
        if ($reservedInis -contains $nameLower) {
            Write-Warning "Skipping reserved core INI file: $($item.Name)"
        }
        elseif (($ext -in @(".u", ".int", ".ucl")) -and ($reservedSystemStems -contains $stemLower)) {
            Write-Warning "Skipping reserved core engine/system file: $($item.Name)"
        }
        elseif ($allowedExts -contains $ext) {
            $files += $item
        }
    }
}
elseif (Test-Path -LiteralPath $resolvedModPath -PathType Container) {
    $files = @(Get-ChildItem -LiteralPath $resolvedModPath -File -Recurse | Where-Object {
        if ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            return $false
        }
        $ext = $_.Extension.ToLowerInvariant()
        $nameLower = $_.Name.ToLowerInvariant()
        $stemLower = [System.IO.Path]::GetFileNameWithoutExtension($nameLower)
        if ($reservedInis -contains $nameLower) {
            Write-Warning "Skipping reserved core INI file inside mod folder: $($_.FullName)"
            return $false
        }
        if (($ext -in @(".u", ".int", ".ucl")) -and ($reservedSystemStems -contains $stemLower)) {
            Write-Warning "Skipping reserved core engine/system file inside mod folder: $($_.FullName)"
            return $false
        }
        return ($allowedExts -contains $ext)
    })
}

if ($files.Count -eq 0) {
    throw "No supported UT2004 mod files found at '$resolvedModPath'. Supported extensions: $($allowedExts -join ', ')"
}

$destPrefix = "gs://$BucketName/mods/"
Write-Host "Uploading $($files.Count) file(s) to $destPrefix..." -ForegroundColor Cyan

foreach ($file in $files) {
    Write-Host "  -> $($file.Name)"
    & gcloud storage cp $file.FullName ($destPrefix + $file.Name)
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to upload $($file.FullName) (exit code $LASTEXITCODE)."
    }
}

Write-Host ""
Write-Host "Mod upload complete!" -ForegroundColor Green
Write-Host "On next server start (or restart), UT2004 will:" -ForegroundColor Yellow
Write-Host "  1. Sync these files into the container"
Write-Host "  2. Auto-compress them to .uz2 for fast HTTP client auto-downloads"
Write-Host "  3. Add any uploaded .u packages to ServerPackages automatically"
Write-Host "Apply immediately with live progress: .\scripts\restart-server.ps1"
Write-Host "Note: To enable a mutator at startup, set extra_mutators in terraform/terraform.tfvars."
