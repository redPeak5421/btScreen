[CmdletBinding()]
param(
    [string]$Version = "",
    [switch]$SkipInstaller
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RootDir = Split-Path -Parent $ScriptDir
$WindowsDir = Join-Path $RootDir "windows"
$CargoToml = Join-Path $WindowsDir "Cargo.toml"
$IssScript = Join-Path $WindowsDir "installer\btScreen.iss"
$DistDir = Join-Path $RootDir "build\dist"

if (-not (Test-Path $CargoToml)) {
    throw "Cargo.toml not found at $CargoToml"
}

if ([string]::IsNullOrWhiteSpace($Version)) {
    if (-not [string]::IsNullOrWhiteSpace($env:APP_VERSION)) {
        $Version = $env:APP_VERSION
    } else {
        $versionLine = Select-String -Path $CargoToml -Pattern '^\s*version\s*=\s*"([^"]+)"' | Select-Object -First 1
        if ($null -ne $versionLine -and $versionLine.Matches.Count -gt 0) {
            $Version = $versionLine.Matches[0].Groups[1].Value
        } else {
            $Version = "1.4.0"
        }
    }
}

$Version = $Version.Trim().TrimStart('v', 'V')

# Extract 4-part numeric version (e.g. 1.4.0-rc.1 -> 1.4.0.0) for Inno Setup VersionInfoVersion
$CoreVersion = ($Version -split '[-+]')[0]
$CoreParts = @($CoreVersion -split '\.' | Where-Object { $_ -match '^\d+$' })
while ($CoreParts.Count -lt 4) { $CoreParts += "0" }
$NumericVersion = ($CoreParts[0..3] -join '.')

function Find-InnoSetupCompiler {
    $cmd = Get-Command iscc -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $candidates = @(
        "C:\Program Files (x86)\Inno Setup 6\ISCC.exe",
        "C:\Program Files\Inno Setup 6\ISCC.exe",
        (Join-Path $env:LOCALAPPDATA "Programs\Inno Setup 6\ISCC.exe")
    )
    foreach ($candidate in $candidates) {
        if (Test-Path $candidate) { return $candidate }
    }
    return $null
}

function Get-Sha256Hex {
    param([string]$FilePath)
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($FilePath)
    try {
        $hashBytes = $sha256.ComputeHash($fs)
    } finally {
        $fs.Dispose()
        $sha256.Dispose()
    }
    return ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
}

Write-Host "========================================================"
Write-Host "  Building btScreen Windows Installer v$Version (x64)"
Write-Host "========================================================"

if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    throw "Rust 'cargo' toolchain not found in PATH. Install from https://rustup.rs/"
}

Write-Host "==> [1/3] Running cargo build --release in $WindowsDir..."
& cargo build --release --manifest-path $CargoToml
if ($LASTEXITCODE -ne 0) {
    throw "cargo build --release failed with exit code $LASTEXITCODE"
}

$BuiltExe = Join-Path $WindowsDir "target\release\btScreen-WinAgent.exe"
if (-not (Test-Path $BuiltExe)) {
    throw "Built binary not found at $BuiltExe"
}

New-Item -ItemType Directory -Path $DistDir -Force | Out-Null

$Artifacts = New-Object System.Collections.Generic.List[string]

if (-not $SkipInstaller) {
    if (-not (Test-Path $IssScript)) {
        throw "Inno Setup script not found at $IssScript"
    }
    $Iscc = Find-InnoSetupCompiler
    if (-not $Iscc) {
        throw "Inno Setup 6 compiler (ISCC.exe) not found. Install via 'winget install JRSoftware.InnoSetup' or pass -SkipInstaller."
    }

    Write-Host "==> [2/3] Compiling Inno Setup 6 installer via $Iscc..."
    & $Iscc `
        "/Q" `
        "/DMyAppVersion=$Version" `
        "/DMyNumericVersion=$NumericVersion" `
        "/DMyAppExeSource=$BuiltExe" `
        "/DMyOutputDir=$DistDir" `
        $IssScript
    if ($LASTEXITCODE -ne 0) {
        throw "ISCC.exe failed with exit code $LASTEXITCODE"
    }

    $InstallerName = "btScreen-Setup-$Version-windows-x64.exe"
    $InstallerPath = Join-Path $DistDir $InstallerName
    if (-not (Test-Path $InstallerPath)) {
        throw "Expected installer output not found at $InstallerPath"
    }
    $Artifacts.Add($InstallerPath)
} else {
    Write-Host "==> [2/3] -SkipInstaller set; staging standalone executable..."
    $PortableName = "btScreen-$Version-windows-x64-portable.exe"
    $PortablePath = Join-Path $DistDir $PortableName
    Copy-Item -Path $BuiltExe -Destination $PortablePath -Force
    $Artifacts.Add($PortablePath)
}

Write-Host "==> [3/3] Generating SHA-256 checksums..."
$ChecksumLines = New-Object System.Collections.Generic.List[string]
foreach ($ArtifactPath in $Artifacts) {
    $FileName = Split-Path -Leaf $ArtifactPath
    $Hash = Get-Sha256Hex -FilePath $ArtifactPath
    $ChecksumLines.Add("$Hash  $FileName")
}

$ChecksumPath = Join-Path $DistDir "SHA256SUMS-windows.txt"
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($ChecksumPath, (($ChecksumLines -join "`n") + "`n"), $Utf8NoBom)

Write-Host ""
Write-Host "Build succeeded!"
foreach ($ArtifactPath in $Artifacts) {
    $SizeMB = [Math]::Round((Get-Item $ArtifactPath).Length / 1MB, 2)
    Write-Host "  Artifact: $ArtifactPath ($SizeMB MB)"
}
foreach ($Line in $ChecksumLines) {
    Write-Host "  SHA-256:  $Line"
}
Write-Host "  Checksum: $ChecksumPath"
