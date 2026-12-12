<#
.SYNOPSIS
  Authenticode-sign Matrix Windows files (SHA-256, RFC 3161 timestamp) and verify them.

.DESCRIPTION
  release      Azure Trusted Signing through trusted-signing-cli 0.9.0 (which drives signtool with the
               pinned Microsoft.Trusted.Signing.Client 1.0.95 dlib): SHA-256 file digest, RFC 3161
               timestamp from http://timestamp.acs.microsoft.com, SHA-256 timestamp digest. Needs
               AZURE_TENANT_ID, AZURE_CLIENT_ID, AZURE_CLIENT_SECRET, AZURE_SIGNING_ENDPOINT,
               AZURE_SIGNING_ACCOUNT, AZURE_SIGNING_PROFILE, AZURE_CONFIG_DIR (where the Azure CLI keeps
               the login, removed by the workflow afterwards), trusted-signing-cli on PATH, signtool
               (SIGNTOOL_PATH or the Windows SDK) and the pinned dlib already in
               %USERPROFILE%\.trusted-signing-cli\lib (otherwise the CLI would download an unpinned
               copy). Anything missing is a hard failure naming every missing item; never unsigned.
               Then verifies every file: status Valid, timestamp present.
  development  Uses a throwaway self-signed code-signing certificate, timestamped, verified (signature
               and timestamp present; an untrusted root is expected). With -DevCertificatePfx the
               certificate is kept in that file between calls, so every file of one build (the
               executables and the MSI) has the same signer, as the installed updater requires. The
               file is throwaway; build.ps1 deletes it. No Azure, no network credentials.
               NOT FOR DISTRIBUTION.
  -VerifyOnly  Signs nothing: checks that every file is signed and timestamped (release: status
               Valid) and that all have one signer, compared as the installed updater compares:
               release, the same certificate subject (Trusted Signing certificates are renewed every
               few days, so two signing calls may legitimately use different certificates with the
               same subject; a differing thumbprint is reported); development, the same certificate.

  Works in Windows PowerShell 5.1 and PowerShell 7.

.EXAMPLE
  ./sign.ps1 -Mode development -Files a.exe, b.exe -DevCertificatePfx stage\dev-signing.pfx
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet('development', 'release')][string]$Mode,
    [Parameter(Mandatory = $true)][string[]]$Files,
    [string]$Description = 'Matrix',
    [string]$DevCertificatePfx,
    [switch]$VerifyOnly,
    # Development only: skip signtool even when installed (exercises Set-AuthenticodeSignature).
    [switch]$NoSignTool
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# Development signing (self-signed) timestamps here; release signing always uses Microsoft's.
$TimestampServers = @('http://timestamp.digicert.com', 'http://timestamp.sectigo.com')
$AzureTimestamp = 'http://timestamp.acs.microsoft.com'
$AzureEnvironment = @('AZURE_TENANT_ID', 'AZURE_CLIENT_ID', 'AZURE_CLIENT_SECRET',
                      'AZURE_SIGNING_ENDPOINT', 'AZURE_SIGNING_ACCOUNT', 'AZURE_SIGNING_PROFILE', 'AZURE_CONFIG_DIR')
$DevPfxPassword = 'matrix-development-throwaway'   # protects nothing; the key is throwaway

function Write-Banner([string]$text) {
    $line = '!' * 78
    Write-Host $line
    Write-Host "!!  $text"
    Write-Host $line
}

function Find-SignTool {
    $cmd = Get-Command signtool.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($base in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) {
        if (-not $base) { continue }
        $root = Join-Path $base 'Windows Kits\10\bin'
        if (-not (Test-Path $root)) { continue }
        $found = Get-ChildItem -Path $root -Filter signtool.exe -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Directory.Name -eq 'x64' } |
            Sort-Object { $v = $null; if ([version]::TryParse($_.Directory.Parent.Name, [ref]$v)) { $v } else { [version]'0.0' } } -Descending |
            Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

# Every certificate in every CurrentUser store, as "Store\Thumbprint". (New-SelfSignedCertificate
# also drops a copy into CurrentUser\CA, so looking at My alone is not enough.)
function Get-CertificateSnapshot {
    return @(Get-ChildItem Cert:\CurrentUser | ForEach-Object {
        $store = $_.PSChildName
        Get-ChildItem "Cert:\CurrentUser\$store" -ErrorAction SilentlyContinue | ForEach-Object { "$store\$($_.Thumbprint)" }
    })
}

# Remove the certificates this run added, in whatever CurrentUser store they landed, with their
# private keys. Certificates that were there before are never touched. A key that cannot be deleted
# is an error, not a warning.
function Remove-AddedCertificates([string[]]$before) {
    $failures = @()
    foreach ($entry in @(Get-CertificateSnapshot)) {
        if ($before -contains $entry) { continue }
        $path = "Cert:\CurrentUser\$entry"
        $c = Get-Item -Path $path -ErrorAction SilentlyContinue
        if (-not $c) { continue }
        if ($c.HasPrivateKey) {
            try { Remove-Item -Path $path -DeleteKey -ErrorAction Stop }
            catch {
                Remove-Item -Path $path -ErrorAction SilentlyContinue
                $failures += "$entry ($($c.Subject)): $($_.Exception.Message)"
            }
        } else {
            Remove-Item -Path $path -ErrorAction SilentlyContinue
        }
        if (Test-Path -Path $path) { $failures += "$entry ($($c.Subject)): still present" }
    }
    if ($failures.Count -gt 0) { throw "could not remove what this run added to the certificate stores: $($failures -join '; ')" }
}

function Invoke-Sign([string]$file, $cert, [string]$signtool) {
    $lastError = $null
    foreach ($server in $TimestampServers) {
        for ($attempt = 1; $attempt -le 2; $attempt++) {
            if ($signtool) {
                # Windows PowerShell 5.1 turns redirected native stderr into terminating errors under 'Stop'.
                $saved = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
                $output = & $signtool sign /fd SHA256 /sha1 $cert.Thumbprint /s My /tr $server /td SHA256 /d $Description $file 2>&1
                $code = $LASTEXITCODE; $ErrorActionPreference = $saved
                if ($code -eq 0) { return }
                $lastError = ($output | Out-String).Trim()
            } else {
                $sig = Set-AuthenticodeSignature -FilePath $file -Certificate $cert -HashAlgorithm SHA256 -TimestampServer $server -ErrorAction Continue
                if ($sig -and $sig.SignerCertificate -and $sig.TimeStamperCertificate) { return }
                if ($sig) { $lastError = "$($sig.Status): $($sig.StatusMessage)" } else { $lastError = 'no signature returned' }
            }
            Write-Host "  timestamp/sign attempt $attempt with $server failed: $lastError"
            Start-Sleep -Seconds (3 * $attempt)
        }
    }
    throw "could not sign and timestamp ${file}: $lastError"
}

function Find-ReleaseSignTool {
    if ($env:SIGNTOOL_PATH) {
        if (Test-Path -LiteralPath $env:SIGNTOOL_PATH -PathType Leaf) { return $env:SIGNTOOL_PATH }
        return $null
    }
    return Find-SignTool
}

# Every prerequisite of release signing, as a list of what is missing.
function Get-ReleaseSigningProblems {
    $problems = @()
    foreach ($name in $AzureEnvironment) {
        $v = [Environment]::GetEnvironmentVariable($name)
        if ([string]::IsNullOrWhiteSpace($v)) { $problems += "environment variable $name" }
    }
    if (-not (Get-Command trusted-signing-cli -ErrorAction SilentlyContinue)) {
        $problems += 'trusted-signing-cli on PATH (cargo install --locked trusted-signing-cli --version 0.9.0)'
    }
    if (-not (Find-ReleaseSignTool)) { $problems += 'signtool.exe (SIGNTOOL_PATH or the Windows SDK)' }
    $dlib = Join-Path $env:USERPROFILE '.trusted-signing-cli\lib\bin\x64\Azure.CodeSigning.Dlib.dll'
    if (-not (Test-Path -LiteralPath $dlib)) { $problems += "the pinned Trusted Signing dlib at $dlib" }
    return $problems
}

function Invoke-AzureSign([string[]]$files) {
    $signtool = Find-ReleaseSignTool
    $env:SIGNTOOL_PATH = $signtool   # trusted-signing-cli reads it
    Write-Host "Azure Trusted Signing: account $($env:AZURE_SIGNING_ACCOUNT), profile $($env:AZURE_SIGNING_PROFILE), $($env:AZURE_SIGNING_ENDPOINT), signtool $signtool"
    $arguments = @('--endpoint', $env:AZURE_SIGNING_ENDPOINT, '--account', $env:AZURE_SIGNING_ACCOUNT,
                   '--certificate', $env:AZURE_SIGNING_PROFILE, '--fd', 'SHA256', '--tr', $AzureTimestamp,
                   '--td', 'SHA256', '--description', $Description) + $files
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        # The CLI reads the Azure credentials from the environment; nothing secret is on this command line.
        $saved = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        & trusted-signing-cli @arguments 2>&1 | ForEach-Object { Write-Host "  $_" }
        $code = $LASTEXITCODE; $ErrorActionPreference = $saved
        if ($code -eq 0) { return }
        Write-Host "  trusted-signing-cli attempt $attempt failed with exit code $code"
        if ($attempt -lt 2) { Start-Sleep -Seconds 10 }
    }
    throw 'Azure Trusted Signing failed; nothing was released unsigned'
}

# Returns the signer certificate; throws with every problem found.
function Test-Signed([string]$file, $expected) {
    $sig = Get-AuthenticodeSignature -FilePath $file
    $problems = @()
    $signer = $sig.SignerCertificate
    if (-not $signer) { $problems += 'no signature' }
    elseif ($expected) {
        if ($Mode -eq 'release') {
            if ($signer.Subject -ne $expected.Subject) { $problems += "signer subject '$($signer.Subject)' differs from '$($expected.Subject)'" }
            elseif ($signer.Thumbprint -ne $expected.Thumbprint) {
                Write-Host "  note: $(Split-Path $file -Leaf) has another certificate ($($signer.Thumbprint)) with the same subject (Trusted Signing renewal)"
            }
        } elseif ($signer.Thumbprint -ne $expected.Thumbprint) {
            $problems += "signer $($signer.Subject) ($($signer.Thumbprint)) differs from $($expected.Thumbprint)"
        }
    }
    if (-not $sig.TimeStamperCertificate) { $problems += 'no timestamp' }
    if ($Mode -eq 'release') {
        if ($sig.Status -ne 'Valid') { $problems += "status $($sig.Status): $($sig.StatusMessage)" }
    } else {
        # A self-signed root is untrusted on purpose; anything else (hash mismatch, ...) is a failure.
        if (@('Valid', 'UnknownError', 'NotTrusted') -notcontains [string]$sig.Status) {
            $problems += "status $($sig.Status): $($sig.StatusMessage)"
        }
    }
    if ($problems.Count -gt 0) { throw "verification failed for ${file}: $($problems -join '; ')" }
    Write-Host ("  verified {0}: {1}, signer {2} ({3}), timestamped by {4}" -f (Split-Path $file -Leaf), $sig.Status, $signer.Subject, $signer.Thumbprint, $sig.TimeStamperCertificate.Subject)
    return $signer
}

# --- inputs -------------------------------------------------------------------------------------

# `powershell -File sign.ps1 -Files a,b` passes "a,b" as one string; accept that form too.
$Files = @($Files | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$resolved = @()
$missingFiles = @()
foreach ($f in $Files) {
    if (Test-Path -LiteralPath $f -PathType Leaf) { $resolved += (Resolve-Path -LiteralPath $f).ProviderPath }
    else { $missingFiles += $f }
}
if ($missingFiles.Count -gt 0) { throw "files to sign not found: $($missingFiles -join ', ')" }

if ($VerifyOnly) {
    $first = $null
    foreach ($file in $resolved) {
        $c = Test-Signed $file $first
        if (-not $first) { $first = $c }
    }
    Write-Host "all $($resolved.Count) files signed by $($first.Subject) (first certificate $($first.Thumbprint))"
    return
}

if ($Mode -eq 'release') {
    if ($NoSignTool) { throw '-NoSignTool is for development only' }
    $problems = @(Get-ReleaseSigningProblems)
    if ($problems.Count -gt 0) {
        throw "release signing (Azure Trusted Signing) is missing: $($problems -join '; ')"
    }
    Invoke-AzureSign $resolved
    $first = $null
    foreach ($file in $resolved) {
        $c = Test-Signed $file $first
        if (-not $first) { $first = $c }
    }
    return
}

# --- development: a throwaway self-signed certificate, kept only in the build's stage directory ---
Write-Banner 'DEVELOPMENT SIGNING: throwaway self-signed certificate. NOT FOR DISTRIBUTION.'
if ($env:GITHUB_STEP_SUMMARY) {
    Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value "> **Windows files are development-signed (self-signed, untrusted). Not for distribution.**"
}
$before = Get-CertificateSnapshot
try {
    $devPassword = ConvertTo-SecureString -String $DevPfxPassword -AsPlainText -Force
    if ($DevCertificatePfx -and (Test-Path -LiteralPath $DevCertificatePfx)) {
        $cert = @(Import-PfxCertificate -FilePath $DevCertificatePfx -CertStoreLocation Cert:\CurrentUser\My -Password $devPassword) |
            Where-Object { $_.HasPrivateKey } | Select-Object -First 1
        Write-Host "development signing with the build's certificate from $DevCertificatePfx"
    } else {
        $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=Matrix Development Signing (not for distribution)' `
            -CertStoreLocation Cert:\CurrentUser\My -KeyAlgorithm RSA -KeyLength 3072 -HashAlgorithm SHA256 `
            -KeyExportPolicy Exportable -NotAfter (Get-Date).AddDays(7)
        if ($DevCertificatePfx) {
            Export-PfxCertificate -Cert $cert -FilePath $DevCertificatePfx -Password $devPassword | Out-Null
        }
    }
    if (-not $cert) { throw 'no development certificate' }
    Write-Host "development signing with $($cert.Subject) (thumbprint $($cert.Thumbprint))"
    $signtool = $null
    if (-not $NoSignTool) { $signtool = Find-SignTool }
    if ($signtool) { Write-Host "using $signtool" } else { Write-Host 'signtool.exe not found; using Set-AuthenticodeSignature (development only)' }

    foreach ($file in $resolved) {
        Write-Host "signing $file"
        Invoke-Sign $file $cert $signtool
        [void](Test-Signed $file $cert)
    }
}
finally {
    Remove-AddedCertificates $before
}
