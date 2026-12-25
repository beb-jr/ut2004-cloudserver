[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$BucketName = "",

    [Parameter(Mandatory = $false)]
    [switch]$SkipNextSteps
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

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

$mods = @(
    @{
        Name     = "Team ArenaMaster / Freon (3SPN v3.141)"
        FileName = "3SPN_v3.141.zip"
        Sha1     = "260f0e561db203b69bf0d12f898b57c949facfa8"
        Sha256   = "039ae4e46bea8d4d1c39ef74978f019f0c4ec5fcc0a6589247040a89381bd6de"
        Urls     = @(
            "https://unreal-archive-files-na.s3.ca-east-tor.io.cloud.ovh.net/gametypes/Unreal%20Tournament%202004/team-arenamaster/3SPN_v3.141.zip",
            "https://unreal-archive-files-eu.s3.de.io.cloud.ovh.net/gametypes/Unreal%20Tournament%202004/team-arenamaster/3SPN_v3.141.zip"
        )
    },
    @{
        Name     = "Smarter Bots (Wormbo)"
        FileName = "SmarterBots.zip"
        Sha1     = "72c225f99b5c7ae65643a5dfd82e89a0688fab3f"
        Sha256   = "de33b52726da113dce4344c89ee2b3e9dc7b409acba4a611fd0aae7bee15d06c"
        Urls     = @(
            "https://unreal-archive-files-na.s3.ca-east-tor.io.cloud.ovh.net/Unreal%20Tournament%202004/Mutators/S/7/2/c225f9/SmarterBots.zip",
            "https://unreal-archive-files-eu.s3.de.io.cloud.ovh.net/Unreal%20Tournament%202004/Mutators/S/7/2/c225f9/SmarterBots.zip"
        )
    },
    @{
        Name     = "UTComp v1.7a"
        FileName = "utcompv17a_116.zip"
        Sha1     = "641c30db47038d53489e28168daae7e043a8abe6"
        Sha256   = "5d5419bacfb4692cf3c836d24b46ade906fd30052b3294142b7b143f5c8a5e93"
        Urls     = @(
            "https://unreal-archive-files-na.s3.ca-east-tor.io.cloud.ovh.net/Unreal%20Tournament%202004/Mutators/U/6/4/1c30db/utcompv17a_116.zip",
            "https://unreal-archive-files-eu.s3.de.io.cloud.ovh.net/Unreal%20Tournament%202004/Mutators/U/6/4/1c30db/utcompv17a_116.zip"
        )
    }
)

$allowedExts = @(".ut2", ".u", ".utx", ".usx", ".uax", ".ukx", ".int", ".ucl", ".ini", ".noserverpackage")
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
$destPrefix = "gs://$BucketName/mods/"
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("ut2004-mods-" + [Guid]::NewGuid().ToString("N"))

try {
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

    foreach ($mod in $mods) {
        Write-Host ""
        Write-Host "=== $($mod.Name) ===" -ForegroundColor Cyan
        $zipPath = Join-Path $tempRoot $mod.FileName
        $downloaded = $false

        foreach ($url in $mod.Urls) {
            try {
                Write-Host "Downloading $url ..."
                Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing -TimeoutSec 60
                $downloaded = $true
                break
            }
            catch {
                Write-Host "  Mirror failed: $($_.Exception.Message)" -ForegroundColor Yellow
            }
        }

        if (-not $downloaded) {
            throw "Failed to download $($mod.Name) from all Unreal Archive mirrors."
        }

        $actualSha1 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA1).Hash.ToLowerInvariant()
        if ($actualSha1 -ne $mod.Sha1.ToLowerInvariant()) {
            throw "SHA-1 mismatch for $($mod.FileName)! Expected $($mod.Sha1), got $actualSha1."
        }
        $actualSha256 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ((-not $mod.ContainsKey("Sha256")) -or [string]::IsNullOrWhiteSpace($mod["Sha256"])) {
            throw "Missing required SHA-256 hash definition for $($mod.FileName)."
        }
        if ($actualSha256 -ne $mod["Sha256"].ToLowerInvariant()) {
            throw "SHA-256 mismatch for $($mod.FileName)! Expected $($mod['Sha256']), got $actualSha256."
        }
        Write-Host "Integrity verified (SHA-1: $actualSha1 | SHA-256: $actualSha256)" -ForegroundColor Green

        $extractDir = Join-Path $tempRoot ($mod.FileName + ".extracted")
        Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force

        $uclFiles = @(Get-ChildItem -LiteralPath $extractDir -File -Recurse | Where-Object {
            (-not ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) -and ($_.Extension.ToLowerInvariant() -eq ".ucl")
        })
        foreach ($ucl in $uclFiles) {
            Write-Host "UCL manifest ($($ucl.Name)):" -ForegroundColor DarkCyan
            Get-Content -LiteralPath $ucl.FullName | ForEach-Object { Write-Host "  $_" }
        }

        $reservedInis = @("ut2004.ini", "default.ini", "user.ini", "defuser.ini", "xadmin.ini", "build.ini", "defunrealed.ini", "mapvotehistory.ini")
        $uploadFiles = @(Get-ChildItem -LiteralPath $extractDir -File -Recurse | Where-Object {
            if ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                return $false
            }
            $ext = $_.Extension.ToLowerInvariant()
            $nameLower = $_.Name.ToLowerInvariant()
            $stemLower = [System.IO.Path]::GetFileNameWithoutExtension($nameLower)
            if (($ext -in @(".u", ".int", ".ucl")) -and ($reservedSystemStems -contains $stemLower)) {
                Write-Warning "Skipping reserved core engine/system file inside $($mod.FileName): $($_.FullName)"
                return $false
            }
            ($allowedExts -contains $ext) -and ($reservedInis -notcontains $nameLower)
        })

        if ($uploadFiles.Count -eq 0) {
            throw "No installable UT2004 files found inside $($mod.FileName)."
        }

        foreach ($file in $uploadFiles) {
            Write-Host "  Uploading -> $destPrefix$($file.Name)"
            & gcloud storage cp $file.FullName ($destPrefix + $file.Name)
            if ($LASTEXITCODE -ne 0) {
                throw "Failed to upload $($file.Name) (exit code $LASTEXITCODE)."
            }
        }
    }

    Write-Host ""
    Write-Host "All recommended mods verified and uploaded to $destPrefix!" -ForegroundColor Green
    if (-not $SkipNextSteps) {
        Write-Host "Restart the server service with live progress to sync, compress .uz2 redirect files, and activate:" -ForegroundColor Yellow
        Write-Host "  .\scripts\restart-server.ps1"
    }
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
