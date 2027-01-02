<#
.SYNOPSIS
    Zero-Pixi Windows PowerShell installer for Malphas Win64 ZIP bundles.
.DESCRIPTION
    Installs an extracted Malphas Win64 bundle or a Malphas Win64 .zip archive into
    $env:LOCALAPPDATA\Programs\Malphas (or a custom -Prefix), verifies SHA256SUMS when
    present, creates command shims in <Prefix>\bin, and optionally adds <Prefix>\bin
    to the current user's PATH.
.PARAMETER Prefix
    Installation directory (default: $env:LOCALAPPDATA\Programs\Malphas).
.PARAMETER ZipPath
    Path to a downloaded Malphas Win64 .zip archive. If omitted, installs from the
    extracted bundle folder containing this script.
.PARAMETER Uninstall
    Removes the installed Malphas directory and cleans up the user PATH entry.
.PARAMETER AddToPath
    Adds <Prefix>\bin to the current user's PATH environment variable.
.PARAMETER Help
    Prints usage instructions and exits.
#>
[CmdletBinding()]
param(
    [string]$Prefix = $(Join-Path $env:LOCALAPPDATA "Programs\Malphas"),
    [string]$ZipPath = "",
    [switch]$Uninstall,
    [switch]$AddToPath,
    [switch]$Help
)

$ErrorActionPreference = "Stop"

function Show-Usage {
    @"
Usage: install.ps1 [-Prefix DIR] [-ZipPath FILE.zip] [-AddToPath] [-Uninstall] [-Help]

Install or uninstall a Malphas Win64 ZIP bundle without Pixi.

Examples:
  powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -ZipPath .\dist\malphas-player-0.10.0-win64-x86_64.zip -AddToPath
  powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Prefix C:\Tools\Malphas
  powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Uninstall
"@ | Write-Host
}

# The registry API keeps entries such as %USERPROFILE%\bin unexpanded. [Environment] expands them on read.
function Get-UserPathParts {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("Environment")
    try {
        $value = $key.GetValue("Path", "", [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    } finally {
        $key.Close()
    }
    return @($value.Split(";") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

function Set-UserPathParts {
    param([string[]]$Parts)
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("Environment", $true)
    try {
        $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
        if ($key.GetValueNames() -contains "Path") { $kind = $key.GetValueKind("Path") }
        $key.SetValue("Path", ($Parts -join ";"), $kind)
    } finally {
        $key.Close()
    }
    # Clearing an unused variable makes Windows announce the change to running programs.
    [Environment]::SetEnvironmentVariable("MALPHAS_PATH_CHANGED", $null, "User")
}

function Remove-FromUserPath {
    param([string]$Entry)
    $normalized = $Entry.TrimEnd("\")
    $parts = @(Get-UserPathParts)
    $kept = @($parts | Where-Object { $_.TrimEnd("\") -ine $normalized })
    if ($kept.Count -lt $parts.Count) { Set-UserPathParts -Parts $kept }
}

function Add-ToUserPath {
    param([string]$Entry)
    $normalized = $Entry.TrimEnd("\")
    $parts = @(Get-UserPathParts)
    if (-not ($parts | Where-Object { $_.TrimEnd("\") -ieq $normalized })) {
        Set-UserPathParts -Parts ($parts + $normalized)
    }
}

function Remove-Runtime {
    if (-not (Test-Path -LiteralPath $RuntimeDir)) { return $false }
    if (-not (Test-Path -LiteralPath (Join-Path $RuntimeDir "pal_win32.exe") -PathType Leaf)) {
        throw "$RuntimeDir exists and is not a Malphas installation. Nothing in it was changed."
    }
    Remove-Item -LiteralPath $RuntimeDir -Recurse -Force
    return $true
}

function Verify-Checksums {
    param([string]$BundleRoot)
    $sumsFile = Join-Path $BundleRoot "SHA256SUMS"
    if (-not (Test-Path -LiteralPath $sumsFile -PathType Leaf)) {
        return
    }
    Write-Host "Verifying SHA256SUMS..."
    foreach ($line in Get-Content -LiteralPath $sumsFile) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $split = $line -split "\s+", 2
        if ($split.Count -ne 2) { continue }
        $expected = $split[0].ToLowerInvariant()
        $relPath = $split[1].Replace("/", "\")
        $target = Join-Path $BundleRoot $relPath
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
            throw "Missing file listed in SHA256SUMS: $relPath"
        }
        $actual = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $expected) {
            throw "SHA-256 mismatch for ${relPath}: expected $expected, got $actual"
        }
    }
    Write-Host "SHA256SUMS verified."
}

if ($Help) {
    Show-Usage
    exit 0
}

$BinDir = Join-Path $Prefix "bin"
$RuntimeDir = Join-Path $Prefix "runtime"

if ($Uninstall) {
    $removedAny = Remove-Runtime
    if ($removedAny) { Write-Host "Removed runtime: $RuntimeDir" }
    foreach ($shim in @("malphas-player.cmd", "malphas.cmd")) {
        $shimPath = Join-Path $BinDir $shim
        if (Test-Path -LiteralPath $shimPath -PathType Leaf) {
            Remove-Item -LiteralPath $shimPath -Force
            Write-Host "Removed shim: $shimPath"
            $removedAny = $true
        }
    }
    if (Test-Path -LiteralPath $BinDir -PathType Container) {
        $remainingBin = Get-ChildItem -LiteralPath $BinDir -Force
        if (-not $remainingBin) {
            Remove-Item -LiteralPath $BinDir -Force
            Remove-FromUserPath -Entry $BinDir
        }
    } else {
        Remove-FromUserPath -Entry $BinDir
    }
    if (Test-Path -LiteralPath $Prefix -PathType Container) {
        $remainingPrefix = Get-ChildItem -LiteralPath $Prefix -Force
        if (-not $remainingPrefix) {
            Remove-Item -LiteralPath $Prefix -Force
            Write-Host "Removed empty directory: $Prefix"
        }
    }
    if (-not $removedAny) {
        Write-Host "No Malphas files found under $Prefix."
    }
    Write-Host "Malphas uninstalled."
    exit 0
}

$TempDir = $null
try {
    $SourceRoot = ""
    if (-not [string]::IsNullOrWhiteSpace($ZipPath)) {
        if (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) {
            throw "Win64 ZIP archive not found: $ZipPath"
        }
        $TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("malphas-install-" + [Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
        Write-Host "Extracting $ZipPath..."
        Expand-Archive -LiteralPath $ZipPath -DestinationPath $TempDir -Force
        $dirs = Get-ChildItem -LiteralPath $TempDir -Directory
        if ($dirs.Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $dirs[0].FullName "pal_win32.exe"))) {
            $SourceRoot = $dirs[0].FullName
        } elseif (Test-Path -LiteralPath (Join-Path $TempDir "pal_win32.exe")) {
            $SourceRoot = $TempDir
        } else {
            throw "Archive does not contain pal_win32.exe at its root."
        }
    } else {
        $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
        if (Test-Path -LiteralPath (Join-Path $ScriptDir "pal_win32.exe")) {
            $SourceRoot = $ScriptDir
        } else {
            throw "No pal_win32.exe found next to install.ps1. Pass -ZipPath <path\to\malphas-win64.zip>."
        }
    }

    Verify-Checksums -BundleRoot $SourceRoot

    [void](Remove-Runtime)
    New-Item -ItemType Directory -Path $BinDir -Force | Out-Null
    New-Item -ItemType Directory -Path $RuntimeDir -Force | Out-Null
    Copy-Item -Path (Join-Path $SourceRoot "*") -Destination $RuntimeDir -Recurse -Force

    # Create relocatable .cmd shims in <Prefix>\bin
    $PlayerShim = @"
@echo off
setlocal
call "%~dp0..\runtime\run-player.bat" %*
exit /b %ERRORLEVEL%
"@
    Set-Content -LiteralPath (Join-Path $BinDir "malphas-player.cmd") -Value $PlayerShim -Encoding ASCII

    $CliPy = Join-Path $RuntimeDir "bin\malphas"
    if (Test-Path -LiteralPath $CliPy -PathType Leaf) {
        $CliShim = @"
@echo off
setlocal
set "MALPHAS_HOME=%~dp0..\runtime"
python "%~dp0..\runtime\bin\malphas" %*
exit /b %ERRORLEVEL%
"@
        Set-Content -LiteralPath (Join-Path $BinDir "malphas.cmd") -Value $CliShim -Encoding ASCII
    }

    if ($AddToPath) {
        Add-ToUserPath -Entry $BinDir
        Write-Host "Added $BinDir to user PATH (open a new terminal to pick up PATH changes)."
    } else {
        Write-Host "Add $BinDir to PATH or re-run with -AddToPath."
    }

    Write-Host ""
    Write-Host "Malphas Win64 bundle installed to $RuntimeDir"
    Write-Host "Run: `"$BinDir\malphas-player.cmd`" --headless-check"
} finally {
    if ($TempDir -and (Test-Path -LiteralPath $TempDir)) {
        Remove-Item -LiteralPath $TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
