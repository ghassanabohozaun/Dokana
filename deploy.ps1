param(
    [string]$Since = '',
    [switch]$DryRun,
    [switch]$Yes,
    [switch]$SkipCacheClear
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $RepoRoot

$EnvFile = Join-Path $RepoRoot '.deploy.env'
$StateFile = Join-Path $RepoRoot '.git\last-deployed-commit'
$LogFile = Join-Path $RepoRoot 'deploy.log'

function Write-Log {
    param([string]$Message, [string]$Color = 'White')
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message"
    Write-Host $line -ForegroundColor $Color
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

function Read-DeployEnv {
    param([string]$Path)
    if (-not (Test-Path $Path)) {
        throw "Missing .deploy.env file. Copy .deploy.env.example to .deploy.env and fill in your FTP credentials."
    }
    $cfg = @{}
    foreach ($rawLine in Get-Content -Path $Path -Encoding UTF8) {
        $line = $rawLine.Trim()
        if ($line -eq '' -or $line.StartsWith('#')) { continue }
        $idx = $line.IndexOf('=')
        if ($idx -lt 1) { continue }
        $key = $line.Substring(0, $idx).Trim()
        $val = $line.Substring($idx + 1).Trim()
        $cfg[$key] = $val
    }
    foreach ($required in @('FTP_SERVER', 'FTP_USERNAME', 'FTP_PASSWORD')) {
        if (-not $cfg.ContainsKey($required) -or [string]::IsNullOrWhiteSpace($cfg[$required]) -or $cfg[$required] -eq 'CHANGE_ME') {
            throw "Missing or placeholder value for $required in .deploy.env"
        }
    }
    if (-not $cfg.ContainsKey('FTP_PORT') -or [string]::IsNullOrWhiteSpace($cfg['FTP_PORT'])) { $cfg['FTP_PORT'] = '21' }
    if (-not $cfg.ContainsKey('FTP_USE_SSL')) { $cfg['FTP_USE_SSL'] = 'false' }
    if (-not $cfg.ContainsKey('FTP_BASE_DIR') -or [string]::IsNullOrWhiteSpace($cfg['FTP_BASE_DIR'])) { $cfg['FTP_BASE_DIR'] = 'auto' }
    return $cfg
}

function Is-BlockedPath {
    param([string]$RelPath)
    $norm = $RelPath.Replace('\', '/').TrimStart('/')
    $exactBlocked = @(
        '.env', '.env.example', '.env.backup', '.env.production',
        '.deploy.env', '.deploy.env.example', '.gitignore', '.gitattributes',
        '.editorconfig', 'deploy.ps1', 'deploy.bat', 'deploy.log', 'phpunit.xml'
    )
    if ($exactBlocked -contains $norm) { return $true }
    if ($norm -match '^\.env(\.|$)') { return $true }
    $prefixBlocked = @(
        '.git/', '.github/', 'vendor/', 'node_modules/', 'storage/',
        'bootstrap/cache/', 'public/uploads/', 'public/storage/',
        'tests/', 'scratch/'
    )
    foreach ($prefix in $prefixBlocked) {
        if ($norm.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    if ($norm -match '\.(log|sqlite|db)$') { return $true }
    return $false
}

function New-FtpRequest {
    param(
        [hashtable]$Config,
        [string]$RemotePath,
        [string]$Method
    )
    $cleanPath = '/' + $RemotePath.Replace('\', '/').TrimStart('/')
    $hostPart = if ($Config['FTP_PORT'] -eq '21') { $Config['FTP_SERVER'] } else { "$($Config['FTP_SERVER']):$($Config['FTP_PORT'])" }
    $uri = "ftp://$hostPart$cleanPath"
    $req = [System.Net.FtpWebRequest]::Create($uri)
    $req.Method = $Method
    $req.Credentials = New-Object System.Net.NetworkCredential($Config['FTP_USERNAME'], $Config['FTP_PASSWORD'])
    $req.UsePassive = $true
    $req.UseBinary = $true
    $req.KeepAlive = $false
    $req.Timeout = 30000
    $req.ReadWriteTimeout = 30000
    $req.EnableSsl = ($Config['FTP_USE_SSL'] -eq 'true')
    return $req
}

function Get-FtpList {
    param([hashtable]$Config, [string]$RemoteDir)
    $dirPath = if ($RemoteDir -eq '/' -or $RemoteDir -eq '') { '/' } else { '/' + $RemoteDir.Trim('/') + '/' }
    $req = New-FtpRequest -Config $Config -RemotePath $dirPath -Method ([System.Net.WebRequestMethods+Ftp]::ListDirectory)
    $resp = $req.GetResponse()
    try {
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
        $content = $reader.ReadToEnd()
        $reader.Close()
        $items = @()
        foreach ($entry in ($content -split "`r?`n")) {
            $name = $entry.Trim()
            if ($name -ne '' -and $name -ne '.' -and $name -ne '..') {
                # Strip directory prefix if server returns "public_html/artisan"
                if ($name.Contains('/')) { $name = $name.Split('/')[-1] }
                $items += $name
            }
        }
        return $items
    } finally {
        $resp.Close()
    }
}

function Resolve-LaravelBaseDir {
    param([hashtable]$Config)
    $baseSetting = $Config['FTP_BASE_DIR'].Trim()
    $candidates = if ($baseSetting -eq 'auto') { @('/', '/public_html', '/domains/dokkanah.store/public_html') } else { @('/' + $baseSetting.Trim('/')) }

    $diagnostics = @()
    foreach ($candidate in $candidates) {
        try {
            $items = Get-FtpList -Config $Config -RemoteDir $candidate
            if (($items -contains 'artisan') -and ($items -contains 'app')) {
                return ($candidate.TrimEnd('/'))
            }
            $preview = ($items | Select-Object -First 15) -join ', '
            $diagnostics += "$candidate -> listed: [$preview]"
        } catch {
            $diagnostics += "$candidate -> error: $($_.Exception.Message)"
        }
    }
    throw "SAFETY ABORT: Could not verify Laravel root ('artisan' and 'app' folder). Diagnostics: $($diagnostics -join ' | '). Zero files uploaded."
}

function Ensure-FtpDirectory {
    param([hashtable]$Config, [string]$BaseDir, [string]$RelDir, [hashtable]$CreatedCache)
    $parts = $RelDir.Replace('\', '/').Trim('/').Split('/') | Where-Object { $_ -ne '' }
    $current = $BaseDir
    foreach ($part in $parts) {
        $current = "$current/$part"
        if ($CreatedCache.ContainsKey($current)) { continue }
        try {
            $req = New-FtpRequest -Config $Config -RemotePath $current -Method ([System.Net.WebRequestMethods+Ftp]::MakeDirectory)
            $resp = $req.GetResponse()
            $resp.Close()
        } catch [System.Net.WebException] {
            # 550 typically means directory already exists; verify via listing
            $null = Get-FtpList -Config $Config -RemoteDir $current
        }
        $CreatedCache[$current] = $true
    }
}

function Upload-FtpFileVerified {
    param([hashtable]$Config, [string]$LocalFile, [string]$RemoteFile)
    $bytes = [System.IO.File]::ReadAllBytes($LocalFile)
    $req = New-FtpRequest -Config $Config -RemotePath $RemoteFile -Method ([System.Net.WebRequestMethods+Ftp]::UploadFile)
    $req.ContentLength = $bytes.Length
    $stream = $req.GetRequestStream()
    try {
        $stream.Write($bytes, 0, $bytes.Length)
    } finally {
        $stream.Close()
    }
    $resp = $req.GetResponse()
    try {
        $statusCode = [int]$resp.StatusCode
        if ($statusCode -lt 200 -or $statusCode -ge 300) {
            throw "Unexpected FTP upload status for ${RemoteFile}: $statusCode $($resp.StatusDescription)"
        }
    } finally {
        $resp.Close()
    }

    # Verify uploaded size via GetFileSize, falling back to ListDirectoryDetails if SIZE is unsupported/delayed
    try {
        $sizeReq = New-FtpRequest -Config $Config -RemotePath $RemoteFile -Method ([System.Net.WebRequestMethods+Ftp]::GetFileSize)
        $sizeResp = $sizeReq.GetResponse()
        try {
            if ($sizeResp.ContentLength -ne $bytes.Length) {
                throw "Size mismatch for $RemoteFile (local: $($bytes.Length) bytes, remote: $($sizeResp.ContentLength) bytes)"
            }
        } finally {
            $sizeResp.Close()
        }
    } catch [System.Net.WebException] {
        $parentDir = ($RemoteFile.Substring(0, $RemoteFile.LastIndexOf('/')))
        $fileName = ($RemoteFile.Substring($RemoteFile.LastIndexOf('/') + 1))
        $listReq = New-FtpRequest -Config $Config -RemotePath ($parentDir + '/') -Method ([System.Net.WebRequestMethods+Ftp]::ListDirectoryDetails)
        $listResp = $listReq.GetResponse()
        try {
            $reader = New-Object System.IO.StreamReader($listResp.GetResponseStream())
            $listing = $reader.ReadToEnd()
            $reader.Close()
            $matched = ($listing -split "`r?`n") | Where-Object { $_ -match "\s$([regex]::Escape($fileName))$" } | Select-Object -First 1
            if (-not $matched) {
                throw "Verification failed: $RemoteFile not found in remote directory listing."
            }
            if ($matched -match "\s(\d+)\s+\w+\s+\d+\s+[\d:]+\s+$([regex]::Escape($fileName))$") {
                $remoteBytes = [int64]$Matches[1]
                if ($remoteBytes -ne $bytes.Length) {
                    throw "Size mismatch for $RemoteFile (local: $($bytes.Length) bytes, remote: $remoteBytes bytes)"
                }
            }
        } finally {
            $listResp.Close()
        }
    }
    return $bytes.Length
}

# --- Main ---
$config = Read-DeployEnv -Path $EnvFile

$headCommit = (git rev-parse HEAD).Trim()
if (-not $headCommit) { throw "Could not resolve git HEAD." }

$baseCommit = $Since
if ([string]::IsNullOrWhiteSpace($baseCommit)) {
    if (Test-Path $StateFile) {
        $baseCommit = (Get-Content $StateFile -Raw).Trim()
    } else {
        throw "No previous deploy state found (.git/last-deployed-commit). Run the first deploy with: .\deploy.ps1 -Since <commit-before-your-changes> -DryRun"
    }
}

$diffLines = git -c core.quotepath=false diff --name-status "$baseCommit..$headCommit"
$toUpload = @()
$deletedWarnings = @()
$skippedFiles = @()

foreach ($line in $diffLines) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $parts = $line -split "`t"
    $status = $parts[0]
    $relPath = if ($status.StartsWith('R') -or $status.StartsWith('C')) { $parts[2] } else { $parts[1] }

    if ($status -eq 'D') {
        if (-not (Is-BlockedPath $relPath)) { $deletedWarnings += $relPath }
        continue
    }

    if (Is-BlockedPath $relPath) {
        $skippedFiles += $relPath
        continue
    }

    $fullLocal = Join-Path $RepoRoot ($relPath.Replace('/', '\'))
    if (-not (Test-Path $fullLocal -PathType Leaf)) {
        throw "Expected file missing locally: $relPath"
    }
    $toUpload += $relPath
}

Write-Log "=== Dokana Safe Deploy ===" 'Cyan'
Write-Log "Commit range : $baseCommit -> $headCommit" 'Gray'
Write-Log "FTP target   : $($config['FTP_SERVER']):$($config['FTP_PORT']) (SSL=$($config['FTP_USE_SSL']))" 'Gray'

if ($skippedFiles.Count -gt 0) {
    Write-Log "Protected/excluded files skipped: $($skippedFiles -join ', ')" 'DarkGray'
}
if ($deletedWarnings.Count -gt 0) {
    Write-Log "WARNING - Files deleted in git (NOT auto-deleted on server for safety): $($deletedWarnings -join ', ')" 'Yellow'
}

if ($toUpload.Count -eq 0) {
    Write-Log "Nothing to upload. Server is already up to date with $headCommit." 'Green'
    exit 0
}

Write-Host ""
Write-Log "Files queued for upload ($($toUpload.Count)):" 'Yellow'
foreach ($f in $toUpload) {
    $len = (Get-Item (Join-Path $RepoRoot ($f.Replace('/', '\')))).Length
    Write-Host "  + $f ($len bytes)" -ForegroundColor White
}
Write-Host ""

Write-Log "Verifying remote Laravel root via FTP..." 'Cyan'
$remoteBase = Resolve-LaravelBaseDir -Config $config
$displayBase = if ($remoteBase -eq '') { '/' } else { $remoteBase }
Write-Log "Verified remote Laravel root: $displayBase" 'Green'

if ($DryRun) {
    Write-Log "DRY RUN COMPLETE: Connection & remote Laravel root verified. No files were uploaded." 'Green'
    exit 0
}

if (-not $Yes) {
    $confirm = Read-Host "Proceed with uploading $($toUpload.Count) file(s) to $displayBase? (y/N)"
    if ($confirm -notin @('y', 'Y', 'yes', 'YES')) {
        Write-Log "Deploy cancelled by user." 'Yellow'
        exit 0
    }
}

$dirCache = @{}
foreach ($relPath in $toUpload) {
    $norm = $relPath.Replace('\', '/').TrimStart('/')
    $parentDir = Split-Path -Parent $norm
    if ($parentDir -and $parentDir -ne '.') {
        Ensure-FtpDirectory -Config $config -BaseDir $remoteBase -RelDir $parentDir -CreatedCache $dirCache
    }
    $localFile = Join-Path $RepoRoot ($norm.Replace('/', '\'))
    $remoteFile = "$remoteBase/$norm"
    $uploadedBytes = Upload-FtpFileVerified -Config $config -LocalFile $localFile -RemoteFile $remoteFile
    Write-Log "  Uploaded & verified: $norm ($uploadedBytes bytes)" 'Green'
}

Set-Content -Path $StateFile -Value $headCommit -NoNewline -Encoding ASCII
Write-Log "Saved last-deployed commit: $headCommit" 'Gray'

if (-not $SkipCacheClear -and $config.ContainsKey('CLEAR_CACHE_URL') -and -not [string]::IsNullOrWhiteSpace($config['CLEAR_CACHE_URL'])) {
    Write-Log "Clearing production Laravel cache..." 'Cyan'
    try {
        $resp = Invoke-WebRequest -Uri $config['CLEAR_CACHE_URL'] -UseBasicParsing -TimeoutSec 30
        Write-Log "Cache cleared (HTTP $($resp.StatusCode))." 'Green'
    } catch {
        Write-Log "WARNING: Upload succeeded, but cache clear URL returned an error: $($_.Exception.Message)" 'Yellow'
        Write-Log "Open manually: $($config['CLEAR_CACHE_URL'])" 'Yellow'
    }
}

Write-Log "=== DEPLOY SUCCEEDED ===" 'Green'
