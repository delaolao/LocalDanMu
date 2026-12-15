# Smoke-check the built artifacts:
#   * green zip contains LocalDanMu.exe, portable.txt, cloudflared.exe
#     (SHA-256 == cloudflared-baseline.json) and cloudflared-LICENSE.txt
#   * NSIS installer installs the same cloudflared.exe + license next to the exe
#
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File scripts\verify-packaged.ps1
# ASCII-only (PS 5.1 parses .ps1 as ANSI).

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$manifest = Join-Path $root 'src-tauri\Cargo.toml'
$version = (Select-String -Path $manifest -Pattern '^version\s*=\s*"([^"]+)"' | Select-Object -First 1).Matches[0].Groups[1].Value
if (-not $version) { throw "cannot read version from $manifest" }

$baselinePath = Join-Path $root 'src-tauri\resources\cloudflared-baseline.json'
$baseline = Get-Content -Path $baselinePath -Raw -Encoding UTF8 | ConvertFrom-Json
$expectedSha = ([string]$baseline.sha256).Trim().ToLowerInvariant()
if ($expectedSha.Length -ne 64) { throw "invalid baseline sha256 in $baselinePath" }

$setup = Join-Path $root "dist\LocalDanMu-Setup-$version.exe"
$zip = Join-Path $root "dist\LocalDanMu-$version-green.zip"
if (-not (Test-Path $setup)) { throw "missing $setup" }
if (-not (Test-Path $zip)) { throw "missing $zip" }

function Assert-File([string]$Dir, [string]$Name) {
  $p = Join-Path $Dir $Name
  if (-not (Test-Path $p)) { throw "missing $Name in $Dir" }
  return $p
}

function Assert-Cloudflared([string]$Dir) {
  $cf = Assert-File $Dir 'cloudflared.exe'
  $hash = (Get-FileHash $cf -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($hash -ne $expectedSha) {
    throw "cloudflared.exe sha256 mismatch in ${Dir}: got $hash, expected $expectedSha"
  }
}

Write-Host "verifying version $version (cloudflared $($baseline.version))"

# ---- green zip --------------------------------------------------------------
$expand = Join-Path $env:TEMP "ldm-verify-green-$([guid]::NewGuid().ToString('N'))"
try {
  Expand-Archive -Path $zip -DestinationPath $expand -Force
  $null = Assert-File $expand 'LocalDanMu.exe'
  $null = Assert-File $expand 'portable.txt'
  $null = Assert-File $expand 'cloudflared-LICENSE.txt'
  Assert-Cloudflared $expand
  Write-Host "green zip OK: cloudflared.exe sha256 matches baseline"
} finally {
  Remove-Item $expand -Recurse -Force -ErrorAction SilentlyContinue
}

# ---- NSIS installer (silent) ------------------------------------------------
$installDir = Join-Path $env:TEMP "ldm-verify-install-$([guid]::NewGuid().ToString('N'))"
try {
  $p = Start-Process -FilePath $setup -ArgumentList '/S', "/D=$installDir" -PassThru -Wait
  if ($p.ExitCode -ne 0) { throw "installer exit code $($p.ExitCode)" }
  $null = Assert-File $installDir 'localdanmu.exe'
  $null = Assert-File $installDir 'cloudflared-LICENSE.txt'
  Assert-Cloudflared $installDir
  Write-Host "installer OK: cloudflared.exe installed next to localdanmu.exe, sha256 matches baseline"
} finally {
  $uninst = Join-Path $installDir 'uninstall.exe'
  if (Test-Path $uninst) {
    try {
      $u = Start-Process -FilePath $uninst -ArgumentList '/S' -PassThru -Wait
      Write-Host "uninstaller exit code $($u.ExitCode)"
    } catch {
      Write-Host "uninstall failed: $($_.Exception.Message)" -ForegroundColor Yellow
    }
  }
  Start-Sleep -Seconds 1
  Remove-Item $installDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "package verification passed"
