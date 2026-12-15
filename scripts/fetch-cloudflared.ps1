# Fetch/refresh the bundled cloudflared baseline.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\fetch-cloudflared.ps1
#   ... -Force      # ignore the existing baseline, always look for the latest release
#
# Output:
#   src-tauri\resources\cloudflared.exe
#   src-tauri\resources\cloudflared-baseline.json
#   src-tauri\resources\cloudflared-LICENSE.txt
#
# The binary itself is gitignored; the JSON (version + sha256) is committed so
# the app can verify the bundled copy at runtime. ASCII-only (PS 5.1 parses
# .ps1 as ANSI).

param(
  [switch]$Force
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$resDir = Join-Path $root 'src-tauri\resources'
$exe = Join-Path $resDir 'cloudflared.exe'
$meta = Join-Path $resDir 'cloudflared-baseline.json'
$lic = Join-Path $resDir 'cloudflared-LICENSE.txt'
$assetName = 'cloudflared-windows-amd64.exe'
$api = 'https://api.github.com/repos/cloudflare/cloudflared/releases/latest'

$env:HTTP_PROXY = ''
$env:HTTPS_PROXY = ''

New-Item -ItemType Directory -Force -Path $resDir | Out-Null

function Get-Sha256([string]$Path) {
  return (Get-FileHash -Path $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Invoke-Download([string]$Url, [string]$OutFile, [int]$TimeoutSec = 900) {
  $code = & curl.exe -L --fail --ssl-no-revoke --connect-timeout 20 --max-time $TimeoutSec -s -o $OutFile -w '%{http_code}' $Url 2>$null
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path $OutFile)) {
    throw "download failed ($code) from $Url"
  }
}

# ---- 1) latest release metadata (curl, same as the app) --------------------
$tmp = Join-Path $env:TEMP "cf-release-$([guid]::NewGuid().ToString('N')).json"
& curl.exe -sS --fail --ssl-no-revoke --connect-timeout 10 --max-time 25 -H 'User-Agent: LocalDanMu' -o $tmp $api
if ($LASTEXITCODE -ne 0) { throw "cannot reach GitHub release API" }
$release = Get-Content -Path $tmp -Raw -Encoding UTF8 | ConvertFrom-Json
Remove-Item $tmp -Force -ErrorAction SilentlyContinue
$tag = [string]$release.tag_name
$asset = $release.assets | Where-Object { $_.name -eq $assetName } | Select-Object -First 1
if (-not $asset) { throw "release $tag has no $assetName" }
$digest = ([string]$asset.digest) -replace '^sha256:', ''
$digest = $digest.Trim().ToLowerInvariant()
if ($digest.Length -ne 64) { throw "release $tag has no usable SHA-256 digest" }

# ---- 2) skip when the bundled copy is already this exact release ----------
$existingOk = $false
if ((Test-Path $exe) -and (Test-Path $meta)) {
  $old = Get-Content -Path $meta -Raw -Encoding UTF8 | ConvertFrom-Json
  if ((-not $Force) -and $old.version -eq $tag -and $old.sha256 -eq $digest) {
    $existingOk = (Get-Sha256 $exe) -eq $digest
  }
}
if ($existingOk) {
  Write-Host "cloudflared baseline already current: $tag ($digest)"
} else {
  $url = "https://github.com/cloudflare/cloudflared/releases/download/$tag/$assetName"
  $sources = @(
    @{ label = 'github direct'; url = $url },
    @{ label = 'ghfast.top'; url = "https://ghfast.top/$url" },
    @{ label = 'gh-proxy.com'; url = "https://gh-proxy.com/$url" }
  )
  $part = Join-Path $resDir 'cloudflared.part'
  $ok = $false
  foreach ($s in $sources) {
    try {
      Write-Host "downloading $($s.label): $($s.url)"
      Remove-Item $part -Force -ErrorAction SilentlyContinue
      Invoke-Download -Url $s.url -OutFile $part
      $got = Get-Sha256 $part
      if ($got -ne $digest) { throw "sha256 mismatch (got $got)" }
      $len = (Get-Item $part).Length
      if ($len -lt 10MB) { throw "file too small ($len)" }
      $fs = [System.IO.File]::OpenRead($part)
      try {
        $b1 = $fs.ReadByte(); $b2 = $fs.ReadByte()
        if ($b1 -ne 0x4D -or $b2 -ne 0x5A) { throw 'not a PE file (no MZ header)' }
      } finally { $fs.Dispose() }
      $verOut = (& $part --version 2>&1 | Select-Object -First 1 | Out-String).Trim()
      if ($verOut -notmatch "\b$([regex]::Escape($tag))\b") { throw "unexpected version output: $verOut" }
      Move-Item -Force $part $exe
      Write-Host "verified $tag ($got)"
      $ok = $true
      break
    } catch {
      Write-Host "  failed: $($_.Exception.Message)" -ForegroundColor Yellow
    }
  }
  if (-not $ok) {
    Remove-Item $part -Force -ErrorAction SilentlyContinue
    throw "all download sources failed; no baseline written"
  }

  $json = [ordered]@{
    version = $tag
    asset = $assetName
    sha256 = $digest
    size = [int64](Get-Item $exe).Length
    fetchedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
  } | ConvertTo-Json
  [System.IO.File]::WriteAllText($meta, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
}

# ---- 3) license (Apache-2.0) via the contents API (raw.githubusercontent is often blocked) ----
if (-not (Test-Path $lic)) {
  $url = "https://api.github.com/repos/cloudflare/cloudflared/contents/LICENSE?ref=$tag"
  $t = Join-Path $env:TEMP "cf-license-$([guid]::NewGuid().ToString('N')).json"
  & curl.exe -sS --fail --ssl-no-revoke --max-time 25 -H 'User-Agent: LocalDanMu' -o $t $url
  if ($LASTEXITCODE -ne 0) { throw "cannot fetch cloudflared LICENSE" }
  $j = Get-Content -Path $t -Raw -Encoding UTF8 | ConvertFrom-Json
  Remove-Item $t -Force -ErrorAction SilentlyContinue
  [System.IO.File]::WriteAllText($lic, [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($j.content)), (New-Object System.Text.UTF8Encoding($false)))
  Write-Host "wrote cloudflared-LICENSE.txt"
}

Write-Host "baseline ready: $tag"
