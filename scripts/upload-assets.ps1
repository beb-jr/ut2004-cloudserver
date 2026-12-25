[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Ut2004Path,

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

if (-not (Get-Command tar.exe -ErrorAction SilentlyContinue)) {
    throw "tar.exe not found in PATH. Windows 10/11 includes bsdtar at System32\tar.exe."
}

$resolvedUtPath = (Resolve-Path -LiteralPath $Ut2004Path).Path
$requiredDirs = @("Maps", "System", "Textures", "StaticMeshes", "Sounds", "Animations", "Web")
foreach ($dir in $requiredDirs) {
    $full = Join-Path $resolvedUtPath $dir
    if (-not (Test-Path -LiteralPath $full -PathType Container)) {
        throw "Missing required UT2004 directory: $full"
    }
}

if ([string]::IsNullOrWhiteSpace($BucketName)) {
    $BucketName = Get-TerraformOutput -Name "assets_bucket"
}

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("ut2004-stage-" + [Guid]::NewGuid().ToString("N"))
$stageDir = Join-Path $tempRoot "game"
$archivePath = Join-Path $tempRoot "ut2004-base.tar.gz"

try {
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

    $copyDirs = @("Animations", "KarmaData", "Maps", "Sounds", "Speech", "StaticMeshes", "Textures", "Web")
    foreach ($dir in $copyDirs) {
        $src = Join-Path $resolvedUtPath $dir
        if (Test-Path -LiteralPath $src -PathType Container) {
            Write-Host "Staging $dir..." -ForegroundColor Cyan -NoNewline
            $swDir = [System.Diagnostics.Stopwatch]::StartNew()
            $dst = Join-Path $stageDir $dir
            Copy-Item -LiteralPath $src -Destination $dst -Recurse -Force
            $swDir.Stop()
            $fileCount = @(Get-ChildItem -LiteralPath $dst -File -Recurse).Count
            $elapsedSec = [Math]::Round($swDir.Elapsed.TotalSeconds, 1)
            Write-Host " done ($fileCount files, ${elapsedSec}s)" -ForegroundColor Green
        }
    }

    Write-Host "Staging System (excluding local binaries, logs, and personal client INIs)..." -ForegroundColor Cyan -NoNewline
    $swSys = [System.Diagnostics.Stopwatch]::StartNew()
    $sysSrc = Join-Path $resolvedUtPath "System"
    $sysDst = Join-Path $stageDir "System"
    New-Item -ItemType Directory -Path $sysDst -Force | Out-Null

    $hasDefaultIni = Test-Path -LiteralPath (Join-Path $sysSrc "Default.ini") -PathType Leaf
    $hasDefUserIni = Test-Path -LiteralPath (Join-Path $sysSrc "DefUser.ini") -PathType Leaf
    $sysCopied = 0

    Get-ChildItem -LiteralPath $sysSrc -File | ForEach-Object {
        if ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            return
        }
        $ext = $_.Extension.ToLowerInvariant()
        $nameLower = $_.Name.ToLowerInvariant()

        if ($ext -in @(".exe", ".dll", ".so", ".dylib", ".log", ".dmp", ".mdmp", ".pdb", ".bat", ".cmd", ".sh")) {
            return
        }
        if ($nameLower -eq "cdkey" -or $nameLower -like "cdkey*" -or $nameLower -eq "running.ini") {
            return
        }
        if ($nameLower -eq "ucc" -or $nameLower -like "ucc-bin*" -or $nameLower -like "ut2004-bin*") {
            return
        }
        if ($ext -eq ".ini") {
            $keepDefault = ($nameLower -eq "default.ini") -or ((-not $hasDefaultIni) -and ($nameLower -eq "ut2004.ini"))
            $keepDefUser = ($nameLower -eq "defuser.ini") -or ((-not $hasDefUserIni) -and ($nameLower -eq "user.ini"))
            if (-not ($keepDefault -or $keepDefUser)) {
                return
            }
        }
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $sysDst $_.Name) -Force
        $sysCopied++
    }
    $swSys.Stop()
    $sysElapsed = [Math]::Round($swSys.Elapsed.TotalSeconds, 1)
    Write-Host " done ($sysCopied files, ${sysElapsed}s)" -ForegroundColor Green

    Write-Host "Creating compressed archive (this may take a few minutes)..." -ForegroundColor Cyan
    $tarPath = (Get-Command tar.exe).Source
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $tarPath
    $psi.Arguments = "-czf `"$archivePath`" -C `"$stageDir`" ."
    $psi.UseShellExecute = $false
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardOutput = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $swTar = [System.Diagnostics.Stopwatch]::StartNew()
    $null = $proc.Start()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()

    $lastReportSec = -5
    while (-not $proc.WaitForExit(2000)) {
        $elapsedSec = [int]$swTar.Elapsed.TotalSeconds
        if (($elapsedSec - $lastReportSec) -ge 5) {
            $curMb = 0.0
            if (Test-Path -LiteralPath $archivePath -PathType Leaf) {
                $curMb = [Math]::Round(((Get-Item -LiteralPath $archivePath).Length / 1MB), 1)
            }
            $elapsedStr = $swTar.Elapsed.ToString("mm\:ss")
            Write-Host "  ...compressing archive: $curMb MB written ($elapsedStr elapsed)" -ForegroundColor DarkGray
            $lastReportSec = $elapsedSec
        }
    }
    $proc.WaitForExit()
    $swTar.Stop()
    $tarStderr = $stderrTask.Result
    $null = $stdoutTask.Result
    if ($proc.ExitCode -ne 0) {
        if (-not [string]::IsNullOrWhiteSpace($tarStderr)) {
            Write-Host $tarStderr -ForegroundColor Red
        }
        throw "tar.exe failed with exit code $($proc.ExitCode)."
    }

    $sizeMb = [Math]::Round(((Get-Item -LiteralPath $archivePath).Length / 1MB), 1)
    $tarElapsedStr = $swTar.Elapsed.ToString("mm\:ss")
    Write-Host "Archive created: $sizeMb MB in $tarElapsedStr." -ForegroundColor Green
    $destUri = "gs://$BucketName/base/ut2004-base.tar.gz"
    Write-Host "Uploading $sizeMb MB to $destUri..." -ForegroundColor Cyan
    & gcloud storage cp $archivePath $destUri
    if ($LASTEXITCODE -ne 0) {
        throw "gcloud storage cp failed with exit code $LASTEXITCODE."
    }

    Write-Host ""
    Write-Host "Upload complete: $destUri" -ForegroundColor Green
    Write-Host "Next steps:" -ForegroundColor Yellow
    Write-Host "  - Start or restart the server with live progress:"
    Write-Host "      .\scripts\restart-server.ps1"
    Write-Host "  - Or run the full guided first-run walkthrough:"
    Write-Host "      .\scripts\setup.ps1"
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
