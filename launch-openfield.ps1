[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$Overfield,

    [Parameter(Mandatory = $false)]
    [string]$OfpdParserRepo,

    [Parameter(Mandatory = $false)]
    [string]$OpenFieldRepo,

    [Parameter(DontShow = $true)]
    [switch]$IsElevatedLaunch
)

$ErrorActionPreference = 'Stop'

# Default GitHub repository locations (can be overridden via -OfpdParserRepo / -OpenFieldRepo)
$DefaultOfpdParserRepo = 'https://github.com/MarchSnow-1/OFPD-Parser'
$DefaultOpenFieldRepo  = 'https://github.com/MarchSnow-1/OpenField'

# Ensure TLS 1.2+ for GitHub API calls (important on Windows PowerShell 5.1)
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

function Exit-Script {
    param([int]$Code = 0)
    if ($IsElevatedLaunch) {
        Write-Host ""
        Read-Host "Press Enter to close this window"
    }
    exit $Code
}

# ---------------------------------------------------------------------------
# 0. Ensure Administrator privileges
# ---------------------------------------------------------------------------
function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdministrator)) {
    Write-Host "[*] Administrator privileges are required. Requesting elevation..." -ForegroundColor Yellow
    $pwshPath = (Get-Process -Id $PID).Path
    $argList = @(
        '-NoProfile'
        '-ExecutionPolicy', 'Bypass'
        '-File', ('"{0}"' -f $PSCommandPath)
        '-IsElevatedLaunch'
    )
    if (-not [string]::IsNullOrWhiteSpace($Overfield)) {
        $argList += @('-Overfield', ('"{0}"' -f $Overfield))
    }
    if (-not [string]::IsNullOrWhiteSpace($OfpdParserRepo)) {
        $argList += @('-OfpdParserRepo', ('"{0}"' -f $OfpdParserRepo))
    }
    if (-not [string]::IsNullOrWhiteSpace($OpenFieldRepo)) {
        $argList += @('-OpenFieldRepo', ('"{0}"' -f $OpenFieldRepo))
    }

    try {
        Start-Process -FilePath $pwshPath -ArgumentList $argList -Verb RunAs | Out-Null
        exit 0
    }
    catch {
        Write-Host "[!] Failed to elevate privileges: $_" -ForegroundColor Red
        exit 1
    }
}

# Elevated shells default to System32; switch back to script directory
Set-Location -LiteralPath $ScriptDir

try {
    # -----------------------------------------------------------------------
    # Load .env file (without overriding already-set process env variables)
    # -----------------------------------------------------------------------
    function Import-DotEnv {
        param([string]$Path)
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }

        Write-Host "[*] Loading environment variables from $Path" -ForegroundColor Cyan
        foreach ($rawLine in Get-Content -LiteralPath $Path -Encoding UTF8) {
            $line = $rawLine.Trim()
            if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith('#')) { continue }
            if ($line -match '^export\s+(.+)$') { $line = $Matches[1].Trim() }

            $eqIndex = $line.IndexOf('=')
            if ($eqIndex -lt 1) { continue }

            $key = $line.Substring(0, $eqIndex).Trim()
            $val = $line.Substring($eqIndex + 1).Trim()

            if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                if ($val.Length -ge 2) {
                    $val = $val.Substring(1, $val.Length - 2)
                }
            }

            if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($key, 'Process'))) {
                [Environment]::SetEnvironmentVariable($key, $val, 'Process')
            }
        }
    }

    Import-DotEnv -Path (Join-Path $ScriptDir '.env')

    # GitHub token lookup: GITHUB_TOKEN -> GH_TOKEN
    $GitHubToken = if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)) {
        $env:GITHUB_TOKEN.Trim()
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:GH_TOKEN)) {
        $env:GH_TOKEN.Trim()
    }
    else {
        $null
    }

    $GitHubHeaders = @{
        'Accept'     = 'application/vnd.github+json'
        'User-Agent' = 'OpenField-LocalServer-Installer'
    }
    if ($GitHubToken) {
        $GitHubHeaders['Authorization'] = "Bearer $GitHubToken"
        Write-Host "[*] Using GitHub token from environment/.env." -ForegroundColor DarkGray
    }

    # -----------------------------------------------------------------------
    # Metadata & GitHub Release Helpers
    # -----------------------------------------------------------------------
    $MetaPath = Join-Path $ScriptDir '.openfield-meta.json'

    function Get-Metadata {
        if (Test-Path -LiteralPath $MetaPath -PathType Leaf) {
            try {
                return (Get-Content -LiteralPath $MetaPath -Raw -Encoding UTF8 | ConvertFrom-Json)
            }
            catch {
                return [PSCustomObject]@{}
            }
        }
        return [PSCustomObject]@{}
    }

    function Save-Metadata {
        param([PSCustomObject]$Meta)
        $json = $Meta | ConvertTo-Json -Depth 5
        [System.IO.File]::WriteAllText($MetaPath, $json, [System.Text.UTF8Encoding]::new($false))
    }

    function Get-NormalizedSha256FromDigest {
        param([string]$Digest)
        if ([string]::IsNullOrWhiteSpace($Digest)) { return $null }
        return ($Digest -replace '^sha256:', '').Trim().ToLowerInvariant()
    }

    function Get-LocalSha256 {
        param([string]$FilePath)
        if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return $null }
        return (Get-FileHash -LiteralPath $FilePath -Algorithm SHA256).Hash.ToLowerInvariant()
    }

    function Resolve-GitHubRepoSlug {
        param(
            [Parameter(Mandatory = $true)]
            [string]$RepoInput
        )

        $value = $RepoInput.Trim().TrimEnd('/')
        if ($value -match '^https?://github\.com/([^/]+/[^/]+?)(?:\.git)?(?:/.*)?$') {
            return $Matches[1]
        }
        if ($value -match '^[^/\s]+/[^/\s]+$') {
            return ($value -replace '\.git$', '')
        }
        throw "Invalid GitHub repository location '$RepoInput'. Expected 'owner/repo' or 'https://github.com/owner/repo'."
    }

    function Get-LatestGitHubRelease {
        param([string]$Repo)
        $uri = "https://api.github.com/repos/$Repo/releases/latest"
        try {
            return Invoke-RestMethod -Uri $uri -Headers $GitHubHeaders -Method Get
        }
        catch {
            $status = $null
            if ($_.Exception.Response) {
                $status = [int]$_.Exception.Response.StatusCode
            }
            if ($status -eq 403 -or $status -eq 429) {
                throw "GitHub API rate limit reached while querying $Repo. Set GITHUB_TOKEN (or GH_TOKEN) in your environment or .env file and try again."
            }
            throw "Failed to fetch latest release for ${Repo}: $_"
        }
    }

    function Download-FileWithVerification {
        param(
            [string]$Url,
            [string]$Destination,
            [string]$ExpectedSha256
        )
        $prevProgress = $ProgressPreference
        $ProgressPreference = 'SilentlyContinue'
        try {
            $dlHeaders = @{ 'User-Agent' = 'OpenField-LocalServer-Installer' }
            if ($GitHubToken) {
                $dlHeaders['Authorization'] = "Bearer $GitHubToken"
            }
            Invoke-WebRequest -Uri $Url -OutFile $Destination -Headers $dlHeaders -UseBasicParsing
        }
        finally {
            $ProgressPreference = $prevProgress
        }

        if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
            $actual = Get-LocalSha256 -FilePath $Destination
            if ($actual -ne $ExpectedSha256) {
                Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
                throw "SHA256 mismatch for downloaded file '$Destination'. Expected: $ExpectedSha256, Actual: $actual"
            }
        }
    }

    # Resolve repository locations (CLI overrides -> defaults)
    $parserRepoRaw = if (-not [string]::IsNullOrWhiteSpace($OfpdParserRepo)) { $OfpdParserRepo } else { $DefaultOfpdParserRepo }
    $openFieldRepoRaw = if (-not [string]::IsNullOrWhiteSpace($OpenFieldRepo)) { $OpenFieldRepo } else { $DefaultOpenFieldRepo }

    $parserRepoSlug = Resolve-GitHubRepoSlug -RepoInput $parserRepoRaw
    $openFieldRepoSlug = Resolve-GitHubRepoSlug -RepoInput $openFieldRepoRaw

    # -----------------------------------------------------------------------
    # 1. Download / Update OFPD-Parser and OpenField
    # -----------------------------------------------------------------------
    $meta = Get-Metadata

    # --- 1A. OFPD-Parser -> ofpd-parser.exe ---
    Write-Host "`n[1/6] Checking OFPD-Parser release ($parserRepoSlug)..." -ForegroundColor Cyan
    $parserRelease = Get-LatestGitHubRelease -Repo $parserRepoSlug
    $parserAsset = $parserRelease.assets | Where-Object { $_.name -match 'windows-amd64\.exe$' } | Select-Object -First 1
    if (-not $parserAsset) {
        $parserAsset = $parserRelease.assets | Where-Object { $_.name -match 'windows.*\.exe$' } | Select-Object -First 1
    }
    if (-not $parserAsset) {
        throw "Could not find a Windows .exe asset in $parserRepoSlug release '$($parserRelease.tag_name)'."
    }

    $parserTarget = Join-Path $ScriptDir 'ofpd-parser.exe'
    $parserRemoteSha = Get-NormalizedSha256FromDigest -Digest $parserAsset.digest
    $parserLocalSha = Get-LocalSha256 -FilePath $parserTarget

    $needParserUpdate = $true
    if (Test-Path -LiteralPath $parserTarget -PathType Leaf) {
        if ($parserRemoteSha -and ($parserLocalSha -eq $parserRemoteSha)) {
            Write-Host "  [OK] ofpd-parser.exe is up to date ($($parserRelease.tag_name), SHA256 matched)." -ForegroundColor Green
            $needParserUpdate = $false
        }
        elseif (-not $parserRemoteSha -and $meta.ofpd_parser -and ($meta.ofpd_parser.tag -eq $parserRelease.tag_name) -and ($meta.ofpd_parser.repo -eq $parserRepoSlug)) {
            Write-Host "  [OK] ofpd-parser.exe is up to date ($($parserRelease.tag_name))." -ForegroundColor Green
            $needParserUpdate = $false
        }
        else {
            Write-Host "  [*] Update available for ofpd-parser.exe ($($parserRelease.tag_name))." -ForegroundColor Yellow
        }
    }
    else {
        Write-Host "  [*] ofpd-parser.exe not found. Downloading $($parserRelease.tag_name)..." -ForegroundColor Yellow
    }

    if ($needParserUpdate) {
        $tmpParser = Join-Path ([IO.Path]::GetTempPath()) ("ofpd-parser-{0}.exe" -f [Guid]::NewGuid().ToString('N'))
        try {
            Download-FileWithVerification -Url $parserAsset.browser_download_url -Destination $tmpParser -ExpectedSha256 $parserRemoteSha
            Move-Item -LiteralPath $tmpParser -Destination $parserTarget -Force
            $parserFinalSha = Get-LocalSha256 -FilePath $parserTarget

            $meta | Add-Member -NotePropertyName 'ofpd_parser' -NotePropertyValue ([PSCustomObject]@{
                repo       = $parserRepoSlug
                tag        = $parserRelease.tag_name
                asset_name = $parserAsset.name
                sha256     = $parserFinalSha
            }) -Force
            $tablesPathForMeta = Join-Path $ScriptDir 'tables.ofpd'
            if ((Test-Path -LiteralPath $tablesPathForMeta -PathType Leaf) -and ((Get-Item -LiteralPath $tablesPathForMeta).Length -gt 0)) {
                $staleSha = Get-LocalSha256 -FilePath $tablesPathForMeta
                $meta | Add-Member -NotePropertyName 'stale_tables_sha' -NotePropertyValue $staleSha -Force
            }
            else {
                $meta.PSObject.Properties.Remove('stale_tables_sha')
            }
            $meta.PSObject.Properties.Remove('tables_needs_rebuild')
            Save-Metadata -Meta $meta
            Write-Host "  [OK] Installed ofpd-parser.exe ($($parserRelease.tag_name))." -ForegroundColor Green
        }
        finally {
            Remove-Item -LiteralPath $tmpParser -Force -ErrorAction SilentlyContinue
        }
    }

    # --- 1B. OpenField -> openfield.exe ---
    Write-Host "`n      Checking OpenField release ($openFieldRepoSlug)..." -ForegroundColor Cyan
    $openFieldRelease = Get-LatestGitHubRelease -Repo $openFieldRepoSlug
    $openFieldAsset = $openFieldRelease.assets | Where-Object { $_.name -match 'windows-amd64\.zip$' } | Select-Object -First 1
    if (-not $openFieldAsset) {
        $openFieldAsset = $openFieldRelease.assets | Where-Object { $_.name -match 'windows.*\.zip$' } | Select-Object -First 1
    }
    if (-not $openFieldAsset) {
        throw "Could not find a Windows .zip asset in $openFieldRepoSlug release '$($openFieldRelease.tag_name)'."
    }

    $openFieldTarget = Join-Path $ScriptDir 'openfield.exe'
    $openFieldRemoteZipSha = Get-NormalizedSha256FromDigest -Digest $openFieldAsset.digest
    $openFieldLocalExeSha = Get-LocalSha256 -FilePath $openFieldTarget

    $needOpenFieldUpdate = $true
    if ((Test-Path -LiteralPath $openFieldTarget -PathType Leaf) -and $meta.openfield) {
        $exeIntact = ($meta.openfield.exe_sha256 -eq $openFieldLocalExeSha)
        if ($openFieldRemoteZipSha -and ($meta.openfield.zip_sha256 -eq $openFieldRemoteZipSha) -and $exeIntact) {
            Write-Host "  [OK] openfield.exe is up to date ($($openFieldRelease.tag_name), SHA256 matched)." -ForegroundColor Green
            $needOpenFieldUpdate = $false
        }
        elseif (-not $openFieldRemoteZipSha -and ($meta.openfield.tag -eq $openFieldRelease.tag_name) -and ($meta.openfield.repo -eq $openFieldRepoSlug) -and $exeIntact) {
            Write-Host "  [OK] openfield.exe is up to date ($($openFieldRelease.tag_name))." -ForegroundColor Green
            $needOpenFieldUpdate = $false
        }
        else {
            Write-Host "  [*] Update available for openfield.exe ($($openFieldRelease.tag_name))." -ForegroundColor Yellow
        }
    }
    else {
        Write-Host "  [*] openfield.exe not found (or missing metadata). Downloading $($openFieldRelease.tag_name)..." -ForegroundColor Yellow
    }

    if ($needOpenFieldUpdate) {
        $workTmp = Join-Path ([IO.Path]::GetTempPath()) ("openfield-{0}" -f [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $workTmp -Force | Out-Null
        $tmpZip = Join-Path $workTmp $openFieldAsset.name
        $extractDir = Join-Path $workTmp 'extracted'

        try {
            Download-FileWithVerification -Url $openFieldAsset.browser_download_url -Destination $tmpZip -ExpectedSha256 $openFieldRemoteZipSha
            $downloadedZipSha = Get-LocalSha256 -FilePath $tmpZip

            Expand-Archive -LiteralPath $tmpZip -DestinationPath $extractDir -Force
            $extractedExe = Get-ChildItem -LiteralPath $extractDir -Filter '*.exe' -File -Recurse | Select-Object -First 1
            if (-not $extractedExe) {
                throw "No .exe file found inside '$($openFieldAsset.name)'."
            }

            # If openfield.exe is currently running, stop it before replacing in place
            $runningProc = Get-Process -Name 'openfield' -ErrorAction SilentlyContinue | Where-Object {
                try { $_.Path -eq $openFieldTarget } catch { $true }
            }
            if ($runningProc) {
                Write-Host "  [*] Stopping running openfield.exe to update in place..." -ForegroundColor Yellow
                $runningProc | Stop-Process -Force
                Start-Sleep -Milliseconds 800
            }

            Move-Item -LiteralPath $extractedExe.FullName -Destination $openFieldTarget -Force
            $extractedExeSha = Get-LocalSha256 -FilePath $openFieldTarget

            $meta | Add-Member -NotePropertyName 'openfield' -NotePropertyValue ([PSCustomObject]@{
                repo       = $openFieldRepoSlug
                tag        = $openFieldRelease.tag_name
                asset_name = $openFieldAsset.name
                zip_sha256 = $downloadedZipSha
                exe_sha256 = $extractedExeSha
            }) -Force
            Save-Metadata -Meta $meta
            Write-Host "  [OK] Installed openfield.exe ($($openFieldRelease.tag_name))." -ForegroundColor Green
        }
        finally {
            Remove-Item -LiteralPath $workTmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # -----------------------------------------------------------------------
    # 2. Generate tables.ofpd (if not exists)
    # -----------------------------------------------------------------------
    function Find-OverfieldPath {
        param([string]$CliPath)

        # 1. Explicit CLI argument (-Overfield)
        if (-not [string]::IsNullOrWhiteSpace($CliPath)) {
            $cleaned = $CliPath.Trim().Trim('"')
            if (Test-Path -LiteralPath $cleaned -PathType Container) {
                return (Resolve-Path -LiteralPath $cleaned).Path
            }
            throw "Supplied -Overfield path does not exist or is not a directory: '$cleaned'"
        }

        # 2. Auto-detect via Steam registry & libraryfolders.vdf
        $steamRoots = [System.Collections.Generic.List[string]]::new()
        $regCandidates = @(
            @{ Path = 'HKCU:\Software\Valve\Steam';             Key = 'SteamPath' },
            @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam'; Key = 'InstallPath' },
            @{ Path = 'HKLM:\SOFTWARE\Valve\Steam';             Key = 'InstallPath' }
        )
        foreach ($reg in $regCandidates) {
            if (Test-Path -LiteralPath $reg.Path) {
                $val = (Get-ItemProperty -LiteralPath $reg.Path -Name $reg.Key -ErrorAction SilentlyContinue).($reg.Key)
                if (-not [string]::IsNullOrWhiteSpace($val)) {
                    $norm = $val.Replace('/', '\').TrimEnd('\')
                    if ((Test-Path -LiteralPath $norm -PathType Container) -and -not $steamRoots.Contains($norm)) {
                        $steamRoots.Add($norm)
                    }
                }
            }
        }

        foreach ($fallbackSteam in @("${env:ProgramFiles(x86)}\Steam", "$env:ProgramFiles\Steam")) {
            if (-not [string]::IsNullOrWhiteSpace($fallbackSteam) -and (Test-Path -LiteralPath $fallbackSteam -PathType Container)) {
                if (-not $steamRoots.Contains($fallbackSteam)) {
                    $steamRoots.Add($fallbackSteam)
                }
            }
        }

        $libraries = [System.Collections.Generic.List[string]]::new()
        foreach ($root in $steamRoots) {
            if (-not $libraries.Contains($root)) { $libraries.Add($root) }
            $vdfPath = Join-Path $root 'steamapps\libraryfolders.vdf'
            if (Test-Path -LiteralPath $vdfPath -PathType Leaf) {
                $vdfContent = Get-Content -LiteralPath $vdfPath -Raw -Encoding UTF8
                $matches = [regex]::Matches($vdfContent, '"path"\s+"([^"]+)"')
                foreach ($m in $matches) {
                    $libPath = $m.Groups[1].Value.Replace('\\', '\').TrimEnd('\')
                    if ((Test-Path -LiteralPath $libPath -PathType Container) -and -not $libraries.Contains($libPath)) {
                        $libraries.Add($libPath)
                    }
                }
            }
        }

        foreach ($lib in $libraries) {
            $directCandidate = Join-Path $lib 'steamapps\common\Overfield'
            if (Test-Path -LiteralPath $directCandidate -PathType Container) {
                return $directCandidate
            }

            # Fallback: inspect appmanifest_*.acf in case installdir differs
            $steamappsDir = Join-Path $lib 'steamapps'
            if (Test-Path -LiteralPath $steamappsDir -PathType Container) {
                foreach ($acf in Get-ChildItem -LiteralPath $steamappsDir -Filter 'appmanifest_*.acf' -File -ErrorAction SilentlyContinue) {
                    $acfText = Get-Content -LiteralPath $acf.FullName -Raw -Encoding UTF8
                    if ($acfText -match '"name"\s+"Overfield"' -and $acfText -match '"installdir"\s+"([^"]+)"') {
                        $installDir = Join-Path $steamappsDir ("common\" + $Matches[1])
                        if (Test-Path -LiteralPath $installDir -PathType Container) {
                            return $installDir
                        }
                    }
                }
            }
        }

        # 3. Environment variable OVERFIELD_PATH (or .env)
        if (-not [string]::IsNullOrWhiteSpace($env:OVERFIELD_PATH)) {
            $envPath = $env:OVERFIELD_PATH.Trim().Trim('"')
            if (Test-Path -LiteralPath $envPath -PathType Container) {
                return (Resolve-Path -LiteralPath $envPath).Path
            }
            throw "OVERFIELD_PATH is set to '$envPath', but that directory does not exist."
        }

        return $null
    }

    Write-Host "`n[2/6] Checking tables.ofpd..." -ForegroundColor Cyan
    $tablesPath = Join-Path $ScriptDir 'tables.ofpd'
    $tablesBakPath = Join-Path $ScriptDir 'tables.ofpd.bak'
    $tablesTmpPath = Join-Path $ScriptDir 'tables.ofpd.tmp'
    $tablesExists = (Test-Path -LiteralPath $tablesPath -PathType Leaf) -and ((Get-Item -LiteralPath $tablesPath).Length -gt 0)
    $staleTablesSha = if ($meta.PSObject.Properties['stale_tables_sha']) { [string]$meta.stale_tables_sha } else { '' }
    $needTablesRebuild = $false

    if ($tablesExists) {
        if ($needParserUpdate) {
            $needTablesRebuild = $true
        }
        elseif (-not [string]::IsNullOrWhiteSpace($staleTablesSha)) {
            $currentTablesSha = Get-LocalSha256 -FilePath $tablesPath
            if ($currentTablesSha -eq $staleTablesSha) {
                $needTablesRebuild = $true
            }
            else {
                # User replaced tables.ofpd manually (e.g. copied from another machine)
                $meta.PSObject.Properties.Remove('stale_tables_sha')
                Save-Metadata -Meta $meta
            }
        }
    }

    if ($tablesExists -and -not $needTablesRebuild) {
        Write-Host "  [OK] tables.ofpd already exists. Skipping parse." -ForegroundColor Green
    }
    else {
        if ($tablesExists -and $needTablesRebuild) {
            Write-Host "  [*] New ofpd-parser.exe version detected. Rebuilding tables.ofpd..." -ForegroundColor Yellow
        }

        $overfieldDir = Find-OverfieldPath -CliPath $Overfield
        if (-not $overfieldDir) {
            Write-Host "[!] Could not locate the Overfield game folder via Steam or OVERFIELD_PATH." -ForegroundColor Red
            Write-Host "    Please set OVERFIELD_PATH (in environment or .env) or run with:" -ForegroundColor Yellow
            Write-Host "    .\launch-openfield.ps1 -Overfield `"C:\path\to\steamapps\common\Overfield`"" -ForegroundColor Yellow
            Exit-Script -Code 1
        }

        Write-Host "  [*] Found Overfield at: $overfieldDir" -ForegroundColor DarkGray
        Write-Host "  [*] Running ofpd-parser.exe..." -ForegroundColor Yellow
        Remove-Item -LiteralPath $tablesTmpPath -Force -ErrorAction SilentlyContinue
        try {
            & $parserTarget -client $overfieldDir -out $tablesTmpPath
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tablesTmpPath -PathType Leaf) -or ((Get-Item -LiteralPath $tablesTmpPath).Length -le 0)) {
                throw "ofpd-parser.exe failed (exit code: $LASTEXITCODE)."
            }

            if ($tablesExists) {
                Move-Item -LiteralPath $tablesPath -Destination $tablesBakPath -Force
                Write-Host "  [*] Backed up existing tables.ofpd to tables.ofpd.bak." -ForegroundColor Yellow
            }

            Move-Item -LiteralPath $tablesTmpPath -Destination $tablesPath -Force
        }
        finally {
            Remove-Item -LiteralPath $tablesTmpPath -Force -ErrorAction SilentlyContinue
        }

        if ($meta.PSObject.Properties['stale_tables_sha'] -or $meta.PSObject.Properties['tables_needs_rebuild']) {
            $meta.PSObject.Properties.Remove('stale_tables_sha')
            $meta.PSObject.Properties.Remove('tables_needs_rebuild')
            Save-Metadata -Meta $meta
        }
        Write-Host "  [OK] Generated tables.ofpd." -ForegroundColor Green
    }

    # -----------------------------------------------------------------------
    # 3. Write configs/config.yaml (if not exists)
    # -----------------------------------------------------------------------
    Write-Host "`n[3/6] Checking configs/config.yaml..." -ForegroundColor Cyan
    $configDir = Join-Path $ScriptDir 'configs'
    $configPath = Join-Path $configDir 'config.yaml'

    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        Write-Host "  [OK] configs/config.yaml already exists. Skipping." -ForegroundColor Green
    }
    else {
        if (-not (Test-Path -LiteralPath $configDir -PathType Container)) {
            New-Item -ItemType Directory -Path $configDir -Force | Out-Null
        }

        $yamlContent = @'
dispatch:
  listen_addr: "0.0.0.0:18881"       # HTTP Dispatch (hardcoded in the client; do not change the port)
  oauth_listen_addr: "0.0.0.0:443"   # HTTPS OAuth login window (hardcoded in the client; do not change the port)
  public_gate_ip: "127.0.0.1"        # IP of the machine hosting the server (use 127.0.0.1 for local play, or the actual IP for LAN/public)
  public_log_ip: "127.0.0.1"         # Same as above
  tls_extra_hosts:                   # Must include the actual SDK domain accessed by the client, or connection will fail due to certificate mismatch
  - "sdkapi-of-global.inutan.com"
  oauth_callback_hosts:              # Required, otherwise the login page will return "400 untrusted redirect url"
  - "sdkapi-of-global.inutan.com"

gateway:
  listen_addr: "0.0.0.0:11001"       # Main game TCP connection
  log_listen_addr: "0.0.0.0:21001"   # Client log upload (optional)
'@
        [System.IO.File]::WriteAllText($configPath, $yamlContent + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
        Write-Host "  [OK] Created configs/config.yaml." -ForegroundColor Green
    }

    # -----------------------------------------------------------------------
    # 4. Run openfield.exe in a new terminal (if not already running)
    # -----------------------------------------------------------------------
    Write-Host "`n[4/6] Launching openfield.exe..." -ForegroundColor Cyan
    $existingServer = Get-Process -Name 'openfield' -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -eq $openFieldTarget } catch { $true }
    }

    if ($existingServer) {
        Write-Host "  [OK] openfield.exe is already running (PID: $($existingServer[0].Id)). Skipping launch." -ForegroundColor Green
    }
    else {
        Start-Process -FilePath $openFieldTarget -WorkingDirectory $ScriptDir | Out-Null
        Write-Host "  [OK] Started openfield.exe in a new terminal window." -ForegroundColor Green
    }

    # -----------------------------------------------------------------------
    # 5. Check data/tls/server.crt & install into Local Machine Trusted Root
    # -----------------------------------------------------------------------
    Write-Host "`n[5/6] Checking TLS certificate (data/tls/server.crt)..." -ForegroundColor Cyan
    $certPath = Join-Path $ScriptDir 'data\tls\server.crt'

    $timeoutSeconds = 10
    $elapsedMs = 0
    while ((-not (Test-Path -LiteralPath $certPath -PathType Leaf) -or ((Get-Item -LiteralPath $certPath).Length -eq 0)) -and ($elapsedMs -lt ($timeoutSeconds * 1000))) {
        Start-Sleep -Milliseconds 500
        $elapsedMs += 500
    }

    if (-not (Test-Path -LiteralPath $certPath -PathType Leaf) -or ((Get-Item -LiteralPath $certPath).Length -eq 0)) {
        throw "Timed out after ${timeoutSeconds}s waiting for '$certPath' to be generated by openfield.exe."
    }

    Start-Sleep -Milliseconds 200
    $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($certPath)
    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store(
        [System.Security.Cryptography.X509Certificates.StoreName]::Root,
        [System.Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine
    )

    try {
        $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
        $alreadyInstalled = $store.Certificates | Where-Object { $_.Thumbprint -eq $cert.Thumbprint } | Select-Object -First 1
        if ($alreadyInstalled) {
            Write-Host "  [OK] Certificate already installed in LocalMachine\Root (Thumbprint: $($cert.Thumbprint))." -ForegroundColor Green
        }
        else {
            $store.Add($cert)
            Write-Host "  [OK] Installed certificate into LocalMachine\Root (Thumbprint: $($cert.Thumbprint))." -ForegroundColor Green
        }
    }
    finally {
        $store.Close()
        $cert.Dispose()
    }

    # -----------------------------------------------------------------------
    # 6. Update hosts file (if entries missing) & flush DNS
    # -----------------------------------------------------------------------
    Write-Host "`n[6/6] Checking Windows hosts file..." -ForegroundColor Cyan
    $hostsPath = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
    $requiredEntries = @(
        @{ Ip = '127.0.0.1'; Host = 'dsp-global-of.inutan.com' },
        @{ Ip = '127.0.0.1'; Host = 'sdkapi-of-global.inutan.com' }
    )

    $hostsContent = if (Test-Path -LiteralPath $hostsPath -PathType Leaf) {
        Get-Content -LiteralPath $hostsPath -Raw -Encoding UTF8
    }
    else {
        ''
    }

    $linesToAdd = [System.Collections.Generic.List[string]]::new()
    $existingLines = $hostsContent -split "`r?`n"

    foreach ($entry in $requiredEntries) {
        $pattern = '^\s*{0}\s+{1}(\s|$|#)' -f [regex]::Escape($entry.Ip), [regex]::Escape($entry.Host)
        $found = $false
        foreach ($line in $existingLines) {
            if ($line -match '^\s*#') { continue }
            if ($line -imatch $pattern) {
                $found = $true
                break
            }
        }
        if (-not $found) {
            $linesToAdd.Add("$($entry.Ip) $($entry.Host)")
        }
    }

    if ($linesToAdd.Count -eq 0) {
        Write-Host "  [OK] Hosts file already contains all required entries." -ForegroundColor Green
    }
    else {
        $newContent = $hostsContent
        if ($newContent.Length -gt 0 -and -not $newContent.EndsWith("`n")) {
            $newContent += [Environment]::NewLine
        }
        $newContent += ($linesToAdd -join [Environment]::NewLine) + [Environment]::NewLine

        [System.IO.File]::WriteAllText($hostsPath, $newContent, [System.Text.UTF8Encoding]::new($false))
        Write-Host "  [OK] Appended missing entries to hosts file." -ForegroundColor Green

        Write-Host "  [*] Flushing DNS cache..." -ForegroundColor Yellow
        & ipconfig /flushdns | Out-Null
        Write-Host "  [OK] DNS cache flushed." -ForegroundColor Green
    }

    Write-Host "`n[Done] Local OpenField server setup completed successfully." -ForegroundColor Green
    Exit-Script -Code 0
}
catch {
    Write-Host "`n[Error] $_" -ForegroundColor Red
    Exit-Script -Code 1
}