<#
.SYNOPSIS
  Build the Matrix Windows installer: sign the executables, build the MSI with WiX v5, sign the MSI.

.DESCRIPTION
  Expects the Rust binaries to be built already (cargo build --release in daemon/ and update/).
  Writes dist/release/Matrix-<version>-windows-x64.msi and Matrix-<version>-windows-x64.msi.sha384.
  ProductVersion is exactly -Version (X.Y.Z); the updater checks it against the manifest.

  -Phase all (default) does everything, calling sign.ps1 itself. CI runs the phases separately so
  that the signing secrets are only in the environment of the two signing steps:
     stage     copy the executables to <StageDir>\bin, task definitions to <StageDir>
     (sign.ps1 -Files <StageDir>\bin\*.exe -DevCertificatePfx <StageDir>\dev-signing.pfx)
     package   wix build -> <StageDir>\Matrix-<version>-windows-x64.msi
     (sign.ps1 -Files <that msi> -DevCertificatePfx <StageDir>\dev-signing.pfx)
     finish    verify every signature and a common signer, copy the MSI to OutDir with its
               SHA-384, delete StageDir (including the development certificate file)

  Needs `wix` 5.0.2 on PATH: dotnet tool install --global wix --version 5.0.2
  Works in Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet('development', 'release')][string]$Mode,
    [Parameter(Mandatory = $true)][string]$Version,
    [ValidateSet('all', 'stage', 'package', 'finish')][string]$Phase = 'all',
    [string]$StageDir,
    [string]$OutDir
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# WiX v5: the last major version without the Open Source Maintenance Fee terms (v6 added them, v7
# enforces acceptance). Keep the extension on the same version as the tool.
$WixVersion = '5.0.2'

$here = $PSScriptRoot
$root = (Resolve-Path (Join-Path $here '..\..')).ProviderPath
if (-not $OutDir) { $OutDir = Join-Path $root 'dist\release' }
if (-not $StageDir) { $StageDir = Join-Path $root 'dist\windows-stage' }
$binDir = Join-Path $StageDir 'bin'
$devPfx = Join-Path $StageDir 'dev-signing.pfx'
$msiName = "Matrix-$Version-windows-x64.msi"
$msi = Join-Path $StageDir $msiName
$sign = Join-Path $here 'sign.ps1'

# Every executable that goes into the MSI. Each is signed, then packaged by Matrix.wxs.
# FUTURE WINDOWS CLIENT: add its line here (and its Component in Matrix.wxs).
$Executables = @(
    @{ Name = 'matrix-clipd.exe';   From = 'daemon\target\release' },
    @{ Name = 'matrix-updater.exe'; From = 'update\target\release' }
)
$TaskDefinitions = @('matrix-update-task.xml', 'matrix-clipboard-task.xml')

function Invoke-Native([string]$exe, [string[]]$arguments) {
    # Windows PowerShell 5.1 turns native stderr into terminating errors under 'Stop'.
    $saved = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & $exe @arguments 2>&1 | ForEach-Object { Write-Host "  $_" }; $code = $LASTEXITCODE }
    finally { $ErrorActionPreference = $saved }
    if ($code -ne 0) { throw "$exe $($arguments -join ' ') failed with exit code $code" }
}

function Get-StagedExecutables { return @($Executables | ForEach-Object { Join-Path $binDir $_.Name }) }

function Invoke-Stage {
    if (Test-Path -LiteralPath $StageDir) { Remove-Item -LiteralPath $StageDir -Recurse -Force }
    New-Item -ItemType Directory -Path $binDir | Out-Null
    $missing = @()
    foreach ($e in $Executables) {
        $src = Join-Path (Join-Path $root $e.From) $e.Name
        if (Test-Path -LiteralPath $src -PathType Leaf) { Copy-Item -LiteralPath $src -Destination (Join-Path $binDir $e.Name) }
        else { $missing += $src }
    }
    if ($missing.Count -gt 0) { throw "executables not built: $($missing -join ', ')" }
    # Task definitions, re-encoded as UTF-16 for schtasks /XML.
    foreach ($t in $TaskDefinitions) {
        $text = [IO.File]::ReadAllText((Join-Path $here $t), [Text.Encoding]::UTF8)
        $text = $text -replace 'encoding="UTF-8"', 'encoding="UTF-16"'
        [IO.File]::WriteAllText((Join-Path $StageDir $t), $text, [Text.Encoding]::Unicode)
    }
    Write-Host "staged in $StageDir"
}

function Invoke-Package {
    $wix = Get-Command wix -ErrorAction SilentlyContinue
    if (-not $wix) { throw "wix not found; install it with: dotnet tool install --global wix --version $WixVersion" }
    $saved = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $wixReported = (& wix --version 2>&1 | Out-String).Trim()
    $ErrorActionPreference = $saved
    if ($wixReported -notlike "$WixVersion*") { throw "wix $WixVersion required, found '$wixReported'" }
    Invoke-Native 'wix' @('extension', 'add', '-g', "WixToolset.Util.wixext/$WixVersion")
    Invoke-Native 'wix' @('build', (Join-Path $here 'Matrix.wxs'),
        '-arch', 'x64',
        '-ext', 'WixToolset.Util.wixext',
        '-d', "Version=$Version",
        '-d', "BinDir=$binDir",
        '-d', "UpdateTaskXml=$(Join-Path $StageDir 'matrix-update-task.xml')",
        '-d', "ClipTaskXml=$(Join-Path $StageDir 'matrix-clipboard-task.xml')",
        '-o', $msi)
}

function Invoke-Finish {
    # Every file signed, timestamped, and by one certificate (the updater compares signers).
    & $sign -Mode $Mode -VerifyOnly -Files (@(Get-StagedExecutables) + @($msi))
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    $out = Join-Path $OutDir $msiName
    Copy-Item -LiteralPath $msi -Destination $out -Force
    $hash = (Get-FileHash -LiteralPath $out -Algorithm SHA384).Hash.ToLowerInvariant()
    # sha384sum format: "<hex>  <name>", LF line ending, no BOM.
    [IO.File]::WriteAllText("$out.sha384", "$hash  $msiName`n", (New-Object Text.UTF8Encoding $false))
    Remove-Item -LiteralPath $StageDir -Recurse -Force
    Write-Host "built $out"
    Write-Host "sha384 $hash"
    if ($Mode -eq 'development') { Write-Host '!! development-signed: NOT FOR DISTRIBUTION' }
}

# --- version: X.Y.Z within the MSI ProductVersion limits --------------------------------------------
if ($Version -notmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$') { throw "version must be X.Y.Z, got '$Version'" }
if ([int64]$Matches[1] -gt 255 -or [int64]$Matches[2] -gt 255 -or [int64]$Matches[3] -gt 65535) {
    throw "version $Version exceeds the MSI ProductVersion limits (255.255.65535)"
}

switch ($Phase) {
    'stage'   { Invoke-Stage }
    'package' { Invoke-Package }
    'finish'  { Invoke-Finish }
    'all' {
        try {
            Invoke-Stage
            & $sign -Mode $Mode -Files (Get-StagedExecutables) -DevCertificatePfx $devPfx
            Invoke-Package
            & $sign -Mode $Mode -Files @($msi) -DevCertificatePfx $devPfx
            Invoke-Finish
        }
        finally {
            if (Test-Path -LiteralPath $StageDir) { Remove-Item -LiteralPath $StageDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}
