# leads-background update script (Windows / PowerShell) - GitHub API + local baseline protection
# Reads version metadata and file content through the GitHub Contents API (no auth needed for public repos).
# Downloaded content is verified against the API's git blob SHA before anything is replaced.
# Local policy lives in update-config.json:
#   baseline unchanged + local edits -> keep local; baseline changed + protect -> save <file>.new (no overwrite);
#   baseline changed + sync -> back up <file>.bak then replace. update.ps1 never overwrites itself.
# API/network failures always keep local files and exit with code 2.
# Exit codes: 0 = nothing to do, 1 = <file>.new pending human review, 2 = API/network error.
# Usage:
#   powershell -ExecutionPolicy Bypass -File update.ps1             update all installed Agents
#   powershell -ExecutionPolicy Bypass -File update.ps1 -q          quiet mode
#   powershell -ExecutionPolicy Bypass -File update.ps1 codex       update only the specified Agent
#   powershell -ExecutionPolicy Bypass -File update.ps1 -dir C:\custom\path
#   powershell -ExecutionPolicy Bypass -File update.ps1 -repo owner/name -branch main
# Env overrides: LEADS_BACKGROUND_REPO / LEADS_BACKGROUND_BRANCH
# NOTE: this script was authored to match update.sh; PowerShell was not available in the authoring environment,
#       so it has not been executed locally. Review the first run output before relying on it.
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

# GitHub requires TLS 1.2+. Windows PowerShell 5.1 may default to TLS 1.0/1.1 on older builds,
# which makes every API call fail before any HTTP status is returned.
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
} catch {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}
$UserAgent = "leads-background-updater"

$files = @("SKILL.md", "README.md", "update.sh", "update.ps1")

# Known Agent skill directories
$AgentDirs = @{
    "workbuddy" = "$env:USERPROFILE\.workbuddy\skills\leads-background"
    "codex"     = "$env:USERPROFILE\.codex\skills\leads-background"
    "claude"    = "$env:USERPROFILE\.claude\skills\leads-background"
    "cursor"    = "$env:USERPROFILE\.cursor\skills\leads-background"
}

$Quiet = $false
$Targets = @()
$CliRepo = ""
$CliBranch = ""

$i = 0
while ($i -lt $args.Count) {
    $a = $args[$i]
    if ($a -eq "-q" -or $a -eq "--quiet") {
        $Quiet = $true
    } elseif ($a -eq "-dir" -or $a -eq "--dir") {
        $i++
        if ($i -lt $args.Count) { $Targets += $args[$i] }
    } elseif ($a -eq "-repo" -or $a -eq "--repo") {
        $i++
        if ($i -lt $args.Count) { $CliRepo = $args[$i] }
    } elseif ($a -eq "-branch" -or $a -eq "--branch") {
        $i++
        if ($i -lt $args.Count) { $CliBranch = $args[$i] }
    } elseif ($AgentDirs.ContainsKey($a)) {
        $Targets += $AgentDirs[$a]
    } else {
        Write-Host "WARNING: unknown Agent: $a (available: $($AgentDirs.Keys -join ', '))" -ForegroundColor Yellow
    }
    $i++
}

if ($Targets.Count -eq 0) {
    foreach ($name in $AgentDirs.Keys) {
        if (Test-Path $AgentDirs[$name]) { $Targets += $AgentDirs[$name] }
    }
    if ($Targets.Count -eq 0) { $Targets += $AgentDirs["workbuddy"] }
}

function Info($m) { if (-not $Quiet) { Write-Host $m } }

function GitBlobSha([string]$path) {
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $prefix = [System.Text.Encoding]::ASCII.GetBytes("blob $($bytes.Length)`0")
    $all = New-Object byte[] ($prefix.Length + $bytes.Length)
    [Array]::Copy($prefix, 0, $all, 0, $prefix.Length)
    [Array]::Copy($bytes, 0, $all, $prefix.Length, $bytes.Length)
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $hash = $sha.ComputeHash($all)
    $sha.Dispose()
    return ([BitConverter]::ToString($hash) -replace "-", "").ToLowerInvariant()
}

function NewDefaultConfig([string]$cfg) {
    $filesObj = @{}
    foreach ($f in $files) { $filesObj[$f] = @{ mode = "sync"; baseline = "" } }
    $obj = @{
        version = 1
        source  = @{ repo = "DennisTOS/leads-background"; branch = "main" }
        files   = $filesObj
    }
    ($obj | ConvertTo-Json -Depth 8) | Set-Content -Path $cfg -Encoding UTF8
}

function SaveBaseline([string]$cfg, [string]$name, [string]$sha) {
    $d = Get-Content -Raw -Path $cfg | ConvertFrom-Json
    if (-not $d.files) { $d | Add-Member -NotePropertyName files -NotePropertyValue @{} }
    if (-not $d.files.PSObject.Properties[$name]) {
        $d.files | Add-Member -NotePropertyName $name -NotePropertyValue (@{ mode = "sync"; baseline = "" })
    }
    $d.files.$name.baseline = $sha
    ($d | ConvertTo-Json -Depth 8) | Set-Content -Path $cfg -Encoding UTF8
}

function GetMeta([string]$api, [string]$f, [string]$branch) {
    try {
        return Invoke-RestMethod -Uri "$api/$f`?ref=$branch" -Headers @{ Accept = "application/vnd.github+json"; 'User-Agent' = $UserAgent } -UseBasicParsing -TimeoutSec 90 -ErrorAction Stop
    } catch {
        $code = ""
        if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        throw "meta HTTP $code $($_.Exception.Message)"
    }
}

function DownloadRaw([string]$api, [string]$f, [string]$branch, [string]$url, [string]$dest) {
    $targets = @()
    if ($url) { $targets += $url }
    $targets += "$api/$f`?ref=$branch"
    foreach ($u in $targets) {
        try {
            Invoke-WebRequest -Uri $u -Headers @{ Accept = "application/vnd.github.raw"; 'User-Agent' = $UserAgent } -OutFile $dest -UseBasicParsing -TimeoutSec 90 -ErrorAction Stop
            if ((Get-Item $dest).Length -ge 100) { return }
        } catch {
            Remove-Item $dest -Force -ErrorAction SilentlyContinue
        }
    }
    throw "content download failed"
}

Write-Host "leads-background update script (GitHub API)"
$hadGlobalError = $false
$changedGlobal = $false
$pendingGlobal = $false

foreach ($target in $Targets) {
    Write-Host ""
    Write-Host "==> $target"
    $changed = $false
    $hadError = $false
    try {
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        $cfg = Join-Path $target "update-config.json"
        if (-not (Test-Path $cfg)) { NewDefaultConfig $cfg; Info "  created default config: $cfg" }

        $d = Get-Content -Raw -Path $cfg | ConvertFrom-Json
        $envRepo = $env:LEADS_BACKGROUND_REPO
        $envBranch = $env:LEADS_BACKGROUND_BRANCH
        $repo = $CliRepo
        if (-not $repo) { $repo = $envRepo }
        if (-not $repo) { $repo = $d.source.repo }
        if (-not $repo) { $repo = "DennisTOS/leads-background" }
        $branch = $CliBranch
        if (-not $branch) { $branch = $envBranch }
        if (-not $branch) { $branch = $d.source.branch }
        if (-not $branch) { $branch = "main" }
        $api = "https://api.github.com/repos/$repo/contents"
        Info "  source: $repo@$branch"

        foreach ($f in $files) {
            $localPath = Join-Path $target $f
            $tmp = [System.IO.Path]::GetTempFileName()
            try {
                $meta = GetMeta $api $f $branch
                if (-not $meta.sha -or -not ($meta.size -is [int] -or $meta.size -is [long])) {
                    throw "API missing sha/size"
                }
                DownloadRaw $api $f $branch $meta.download_url $tmp
                $newSha = GitBlobSha $tmp
                if ($newSha -ne $meta.sha) { throw "content SHA mismatch (expected $($meta.sha.Substring(0,8)))" }

                $entry = $d.files.PSObject.Properties[$f]
                $baseline = ""
                $mode = "sync"
                if ($entry) {
                    if ($entry.Value.baseline) { $baseline = [string]$entry.Value.baseline }
                    if ($entry.Value.mode) { $mode = [string]$entry.Value.mode }
                }
                if ($f -eq "update.ps1") { $mode = "protect" }

                if (-not (Test-Path $localPath)) {
                    Move-Item -Force $tmp $localPath
                    SaveBaseline $cfg $f $meta.sha
                    Write-Host "  OK: $f installed ($($meta.size) bytes)"
                    $changed = $true
                    continue
                }

                if ($meta.sha -eq $baseline) {
                    $localSha = GitBlobSha $localPath
                    if ($localSha -eq $meta.sha) {
                        Info "  OK: $f already up to date"
                    } else {
                        Info "  LOCK: $f local edits preserved (upstream unchanged)"
                    }
                    continue
                }

                if ($mode -eq "protect") {
                    Copy-Item -Force $tmp "$localPath.new"
                    SaveBaseline $cfg $f $meta.sha
                    Write-Host "  PENDING: $f upstream changed; saved as $f.new (local file kept)" -ForegroundColor Yellow
                    $changed = $true
                    $pendingGlobal = $true
                } else {
                    Copy-Item -Force $localPath "$localPath.bak"
                    Move-Item -Force $tmp $localPath
                    SaveBaseline $cfg $f $meta.sha
                    Write-Host "  SYNC: $f updated from upstream (backup: $f.bak)"
                    $changed = $true
                }
            } catch {
                Write-Host "  ERROR: $f - $($_.Exception.Message); local file kept" -ForegroundColor Red
                $hadError = $true
            } finally {
                Remove-Item $tmp -Force -ErrorAction SilentlyContinue
            }
        }
    } catch {
        Write-Host "  ERROR: $($_.Exception.Message)" -ForegroundColor Red
        $hadError = $true
    }

    if ($hadError) { $hadGlobalError = $true }
    if ($changed) {
        Write-Host "  $target changed. Restart the corresponding Agent conversation to load the new version."
        $changedGlobal = $true
    } else {
        Info "  $target all up to date."
    }
}

Write-Host ""
if (-not $changedGlobal) { Info "All targets are up to date, nothing to do." }
if ($hadGlobalError) { exit 2 }
if ($pendingGlobal) { exit 1 }
exit 0
