<#
.SYNOPSIS
  Authenticode-sign Matrix Windows files (SHA-256, RFC 3161 timestamp) and verify them.

.DESCRIPTION
  release      Decodes WINDOWS_CERTIFICATE_PFX (base64 of the .pfx) with WINDOWS_CERTIFICATE_PASSWORD
               into Cert:\CurrentUser\My, signs with signtool.exe (required: /tr + /td SHA256 is the
               RFC 3161 guarantee), verifies (status Valid, timestamp present), and removes again
               exactly the certificates this run added, with their keys. Any missing secret is a
               hard failure.
  development  Uses a throwaway self-signed code-signing certificate, timestamped, verified (signature
               and timestamp present; an untrusted root is expected). With -DevCertificatePfx the
               certificate is kept in that file between calls, so every file of one build (the
               executables and the MSI) has the same signer, as the installed updater requires. The
               file is throwaway; build.ps1 deletes it. NOT FOR DISTRIBUTION.
  -VerifyOnly  Signs nothing: checks that every file is signed and timestamped (release: status
               Valid), and that all of them have the same signer certificate.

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

$TimestampServers = @('http://timestamp.digicert.com', 'http://timestamp.sectigo.com')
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

function Test-CodeSigningUsage($c) {
    foreach ($ext in $c.Extensions) {
        if ($ext -is [System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]) {
            foreach ($oid in $ext.EnhancedKeyUsages) { if ($oid.Value -eq '1.3.6.1.5.5.7.3.3') { return $true } }
        }
    }
    return $false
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

# Returns the signer thumbprint; throws with every problem found.
function Test-Signed([string]$file, [string]$expectedThumbprint) {
    $sig = Get-AuthenticodeSignature -FilePath $file
    $problems = @()
    if (-not $sig.SignerCertificate) { $problems += 'no signature' }
    elseif ($expectedThumbprint -and $sig.SignerCertificate.Thumbprint -ne $expectedThumbprint) {
        $problems += "signer $($sig.SignerCertificate.Subject) ($($sig.SignerCertificate.Thumbprint)) differs from $expectedThumbprint"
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
    Write-Host ("  verified {0}: {1}, signer {2} ({3}), timestamped by {4}" -f (Split-Path $file -Leaf), $sig.Status, $sig.SignerCertificate.Subject, $sig.SignerCertificate.Thumbprint, $sig.TimeStamperCertificate.Subject)
    return $sig.SignerCertificate.Thumbprint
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
        $t = Test-Signed $file $first
        if (-not $first) { $first = $t }
    }
    Write-Host "all $($resolved.Count) files signed by $first"
    return
}

if ($Mode -eq 'release' -and $NoSignTool) { throw '-NoSignTool is for development only' }

$before = Get-CertificateSnapshot
$cert = $null
$pfxPath = $null
try {
    if ($Mode -eq 'release') {
        $missing = @()
        foreach ($name in @('WINDOWS_CERTIFICATE_PFX', 'WINDOWS_CERTIFICATE_PASSWORD')) {
            if ([string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($name))) { $missing += $name }
        }
        if ($missing.Count -gt 0) {
            throw "release signing needs these secrets, which are empty or missing: $($missing -join ', ')"
        }
        $signtool = Find-SignTool
        if (-not $signtool) { throw 'release signing needs signtool.exe (Windows SDK); not found' }
        $pfxBytes = [Convert]::FromBase64String(($env:WINDOWS_CERTIFICATE_PFX -replace '\s', ''))
        $pfxPath = Join-Path ([IO.Path]::GetTempPath()) ("matrix-sign-{0}.pfx" -f [guid]::NewGuid())
        [IO.File]::WriteAllBytes($pfxPath, $pfxBytes)
        $password = ConvertTo-SecureString -String $env:WINDOWS_CERTIFICATE_PASSWORD -AsPlainText -Force
        $imported = @(Import-PfxCertificate -FilePath $pfxPath -CertStoreLocation Cert:\CurrentUser\My -Password $password)
        Remove-Item -LiteralPath $pfxPath -Force; $pfxPath = $null
        # A .pfx may carry the chain too; sign with the one certificate that has a key and code-signing use.
        $codeSigning = @($imported | Where-Object { $_.HasPrivateKey -and (Test-CodeSigningUsage $_) })
        if ($codeSigning.Count -ne 1) {
            throw "WINDOWS_CERTIFICATE_PFX must hold exactly one code-signing certificate with its private key; found $($codeSigning.Count)"
        }
        $cert = $codeSigning[0]
        Write-Host "release signing with $($cert.Subject) (thumbprint $($cert.Thumbprint), expires $($cert.NotAfter.ToString('yyyy-MM-dd')))"
    } else {
        Write-Banner 'DEVELOPMENT SIGNING: throwaway self-signed certificate. NOT FOR DISTRIBUTION.'
        if ($env:GITHUB_STEP_SUMMARY) {
            Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value "> **Windows files are development-signed (self-signed, untrusted). Not for distribution.**"
        }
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
    }

    if ($signtool) { Write-Host "using $signtool" } else { Write-Host 'signtool.exe not found; using Set-AuthenticodeSignature (development only)' }

    foreach ($file in $resolved) {
        Write-Host "signing $file"
        Invoke-Sign $file $cert $signtool
        [void](Test-Signed $file $cert.Thumbprint)
    }
}
finally {
    if ($pfxPath -and (Test-Path -LiteralPath $pfxPath)) { Remove-Item -LiteralPath $pfxPath -Force }
    Remove-AddedCertificates $before
}
