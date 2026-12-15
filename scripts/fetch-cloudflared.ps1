# Keep the bundled cloudflared baseline reproducible.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\fetch-cloudflared.ps1
#       -> use the version + SHA-256 already committed in
#          src-tauri\resources\cloudflared-baseline.json (no network if the exe
#          is present and matches; otherwise downloads that exact pinned tag).
#          Never modifies source files when everything is in sync.
#
#   ... -UpdateBaseline
#       -> query GitHub for the latest cloudflared release, verify + replace
#          cloudflared.exe, refresh the license and rewrite the baseline JSON.
#          Do this when intentionally bumping the bundled baseline.
#
# Output:
#   src-tauri\resources\cloudflared.exe
#   src-tauri\resources\cloudflared-baseline.json   (committed)
#   src-tauri\resources\cloudflared-LICENSE.txt
#
# The binary itself is gitignored. ASCII-only (PS 5.1 parses .ps1 as ANSI).

param(
  [switch]$UpdateBaseline
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$resDir = Join-Path $root 'src-tauri\resources'
$exe = Join-Path $resDir 'cloudflared.exe'
$meta = Join-Path $resDir 'cloudflared-baseline.json'
$lic = Join-Path $resDir 'cloudflared-LICENSE.txt'
$assetName = 'cloudflared-windows-amd64.exe'
$latestApi = 'https://api.github.com/repos/cloudflare/cloudflared/releases/latest'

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

function Read-Baseline {
  if (-not (Test-Path $meta)) { return $null }
  return Get-Content -Path $meta -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Get-LatestRelease {
  $tmp = Join-Path $env:TEMP "cf-release-$([guid]::NewGuid().ToString('N')).json"
  & curl.exe -sS --fail --ssl-no-revoke --connect-timeout 10 --max-time 25 -H 'User-Agent: LocalDanMu' -o $tmp $latestApi
  if ($LASTEXITCODE -ne 0) { throw 'cannot reach GitHub release API' }
  $release = Get-Content -Path $tmp -Raw -Encoding UTF8 | ConvertFrom-Json
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
  $tag = [string]$release.tag_name
  $asset = $release.assets | Where-Object { $_.name -eq $assetName } | Select-Object -First 1
  if (-not $asset) { throw "release $tag has no $assetName" }
  $digest = ([string]$asset.digest) -replace '^sha256:', ''
  $digest = $digest.Trim().ToLowerInvariant()
  if ($digest.Length -ne 64) { throw "release $tag has no usable SHA-256 digest" }
  return @{ tag = $tag; sha256 = $digest; size = [int64]$asset.size }
}

function Test-Sha([string]$Path, [string]$Sha256) {
  return (Test-Path $Path) -and ((Get-Sha256 $Path) -eq $Sha256)
}

function Assert-Version([string]$Path, [string]$Tag) {
  $verOut = (& $Path --version 2>&1 | Select-Object -First 1 | Out-String).Trim()
  if ($verOut -notmatch "\b$([regex]::Escape($Tag))\b") {
    throw "unexpected version output: $verOut (expected $Tag)"
  }
}

function Get-PinnedBinary([string]$Tag, [string]$Sha256) {
  if (Test-Sha $exe $Sha256) {
    Assert-Version $exe $Tag
    Write-Host "cloudflared baseline already current: $Tag ($Sha256)"
    return
  }
  $url = "https://github.com/cloudflare/cloudflared/releases/download/$Tag/$assetName"
  $sources = @(
    @{ label = 'github direct'; url = $url },
    @{ label = 'ghfast.top'; url = "https://ghfast.top/$url" },
    @{ label = 'gh-proxy.com'; url = "https://gh-proxy.com/$url" },
    @{ label = 'moeyy'; url = "https://github.moeyy.xyz/$url" }
  )
  $part = Join-Path $resDir 'cloudflared.part'
  # `& $path` refuses non-.exe extensions ("Cannot run a document in the
  # middle of a pipeline"), so run the smoke check on a temporary .exe name.
  $probe = Join-Path $resDir 'cloudflared.pending.exe'
  $ok = $false
  foreach ($s in $sources) {
    try {
      Write-Host "downloading $($s.label): $($s.url)"
      Remove-Item $part -Force -ErrorAction SilentlyContinue
      Remove-Item $probe -Force -ErrorAction SilentlyContinue
      Invoke-Download -Url $s.url -OutFile $part
      $got = Get-Sha256 $part
      if ($got -ne $Sha256) { throw "sha256 mismatch (got $got)" }
      $len = (Get-Item $part).Length
      if ($len -lt 10MB) { throw "file too small ($len)" }
      $fs = [System.IO.File]::OpenRead($part)
      try {
        $b1 = $fs.ReadByte(); $b2 = $fs.ReadByte()
        if ($b1 -ne 0x4D -or $b2 -ne 0x5A) { throw 'not a PE file (no MZ header)' }
      } finally { $fs.Dispose() }
      Move-Item -Force $part $probe
      Assert-Version $probe $Tag
      Move-Item -Force $probe $exe
      Write-Host "verified $Tag ($got)"
      $ok = $true
      break
    } catch {
      Write-Host "  failed: $($_.Exception.Message)" -ForegroundColor Yellow
      Remove-Item $probe -Force -ErrorAction SilentlyContinue
    }
  }
  if (-not $ok) {
    Remove-Item $part -Force -ErrorAction SilentlyContinue
    Remove-Item $probe -Force -ErrorAction SilentlyContinue
    throw "all download sources failed; no baseline written"
  }
}

function Get-License([string]$Tag, [string]$Sha256, [string]$Version, [switch]$Force) {
  if ((Test-Path $lic) -and (-not $Force)) {
    # Already fetched for this baseline version.
    $cur = Read-Baseline
    if ($cur -and $cur.licenseVersion -eq $Version) { return }
  }
  $url = "https://api.github.com/repos/cloudflare/cloudflared/contents/LICENSE?ref=$Tag"
  $t = Join-Path $env:TEMP "cf-license-$([guid]::NewGuid().ToString('N')).json"
  & curl.exe -sS --fail --ssl-no-revoke --max-time 25 -H 'User-Agent: LocalDanMu' -o $t $url
  if ($LASTEXITCODE -ne 0) { throw "cannot fetch cloudflared LICENSE for $Tag" }
  $j = Get-Content -Path $t -Raw -Encoding UTF8 | ConvertFrom-Json
  Remove-Item $t -Force -ErrorAction SilentlyContinue
  if (-not $j.content) { throw "cloudflared LICENSE response for $Tag has no content" }
  [System.IO.File]::WriteAllText($lic, [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($j.content)), (New-Object System.Text.UTF8Encoding($false)))
  Write-Host "wrote cloudflared-LICENSE.txt ($Version)"
  Write-Baseline -Tag $Version -Sha256 $Sha256 -Size ([int64](Get-Item $exe).Length) -FetchedAt ((Read-Baseline).fetchedAt)
}

function Write-Baseline([string]$Tag, [string]$Sha256, [int64]$Size, [string]$FetchedAt) {
  if (-not $FetchedAt) { $FetchedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ") }
  $json = [ordered]@{
    version = $Tag
    asset = $assetName
    sha256 = $Sha256
    size = $Size
    fetchedAt = $FetchedAt
    license = 'Apache-2.0'
    licenseVersion = $Tag
  } | ConvertTo-Json
  [System.IO.File]::WriteAllText($meta, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
}

$current = Read-Baseline

if ($UpdateBaseline) {
  $latest = Get-LatestRelease
  Get-PinnedBinary -Tag $latest.tag -Sha256 $latest.sha256
  Get-License -Tag $latest.tag -Sha256 $latest.sha256 -Version $latest.tag -Force
  Write-Baseline -Tag $latest.tag -Sha256 $latest.sha256 -Size ([int64](Get-Item $exe).Length) -FetchedAt ((Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ"))
  Write-Host "baseline updated: $($latest.tag)"
  exit 0
}

if (-not $current) {
  throw "missing $meta; run with -UpdateBaseline once to create the baseline"
}
$tag = [string]$current.version
$sha = ([string]$current.sha256).Trim().ToLowerInvariant()
if ($tag -notmatch '^\d+\.\d+\.\d+$') { throw "baseline version is invalid: '$tag'" }
if ($sha.Length -ne 64) { throw "baseline sha256 is invalid for version $tag" }

Get-PinnedBinary -Tag $tag -Sha256 $sha
Get-License -Tag $tag -Sha256 $sha -Version $tag
Write-Host "baseline ready: $tag"
