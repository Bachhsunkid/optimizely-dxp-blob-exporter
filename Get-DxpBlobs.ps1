#Requires -Version 5.1

<#
.SYNOPSIS
    Download Optimizely DXP media blobs to a local folder, for FileBlobProvider.

.DESCRIPTION
    Gets a short-lived, read-only SAS link for the DXP storage container through the
    EpiCloud module, then downloads the container with AzCopy. In Sync mode (default)
    repeated runs only fetch new or changed files and never delete local files.

    The script does not change your site. At the end it prints the FileBlobProvider
    setting to put in your appsettings file.

    Settings are resolved in this order:
        parameter  >  environment variable  >  .env file next to this script  >  default
    If the project id, key or secret is missing, the script asks for it and offers to
    save it in .env. See .env.example for all the names.

    Runs on Windows (Windows PowerShell 5.1 or PowerShell 7) and macOS/Linux (PowerShell 7).
    Needs AzCopy v10 (offers to install it) and the EpiCloud module (installed if missing).

.PARAMETER ProjectId
    DXP project id (GUID), or a PaaS Portal address that contains it. Setting: DXP_PROJECT_ID.

.PARAMETER Environment
    Integration (default), Preproduction, Production, or an ADE name. Setting: DXP_ENVIRONMENT.

.PARAMETER Container
    Storage container that holds the media. Setting: DXP_BLOB_CONTAINER. If omitted, the
    script skips the known non-media ones (logs, bacpacs, sourcemaps) and asks if several are left.

.PARAMETER Destination
    Local folder to download into. Setting: DXP_BLOB_DESTINATION. The GUID-named folders are
    placed directly inside it. Tokens {home}, {env}, {container} and {project} are replaced,
    and a leading ~ means the home folder. Default: {home}/dxp-blobs/{project}/{env}
    A relative path starts from the current folder (parameter) or this script's folder (setting).

.PARAMETER RetentionHours
    Lifetime of the SAS link (1-24, default 4). A download that outlives it fails; raise it
    for very large containers.

.PARAMETER Mode
    Sync (default): only new or changed files.
    Copy: download everything again and overwrite the local files.

.PARAMETER ListContainers
    List the environment's storage containers and stop.

.PARAMETER DryRun
    Show what AzCopy would download without downloading or changing any file.

.PARAMETER NoPrompt
    Never ask anything (automation): start without confirmation, and fail with a message
    if a required value is missing. Production also needs -Force. Every question is answered
    "no" (AzCopy is not installed, nothing is saved); the EpiCloud module is still installed
    for the current user if it is missing.

.PARAMETER Force
    Skip the confirmation asked before the download starts, also for Production.

.EXAMPLE
    PS> .\get-blobs.cmd

    Windows: download with the settings from .env.

.EXAMPLE
    $ bash get-blobs.sh

    macOS: same (offers to install PowerShell 7 if it is missing).

.EXAMPLE
    PS> .\Get-DxpBlobs.ps1 -Environment Preproduction -DryRun

    Show what would be downloaded from Preproduction, change nothing.

.EXAMPLE
    PS> .\Get-DxpBlobs.ps1 -Destination 'D:\blobs\my-site' -NoPrompt

    No questions: the project id and credential must be in .env or environment variables.
#>
[CmdletBinding()]
param(
    [string]$ProjectId,
    [string]$Environment,
    [string]$Container,
    [string]$Destination,
    [ValidateRange(1, 24)][int]$RetentionHours = 4,
    [ValidateSet('Sync', 'Copy')][string]$Mode = 'Sync',
    [switch]$ListContainers,
    [switch]$DryRun,
    [switch]$NoPrompt,
    [switch]$Force
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ScriptVersion       = '2.1.0'
$EnvFile             = Join-Path $PSScriptRoot '.env'
$EnvExampleFile      = Join-Path $PSScriptRoot '.env.example'
$PortalUrl           = 'https://paasportal.episerver.net/'
$GuidPattern         = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
$OnWindows           = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
$HomeDir             = [System.Environment]::GetFolderPath('UserProfile')
# Containers DXP creates for other things: logs (azure-web-logs, insights-logs-*, $logs, cloudflarelogpush),
# database exports and source maps. Must not match names such as "blogmedia".
$NotMediaPattern     = '(^|[-$])logs?($|-)|logpush|^bacpacs$|^sourcemaps$'
$DefaultDestination  = '{home}/dxp-blobs/{project}/{env}'

# ---------------------------------------------------------------- output and questions

function Write-Step([string]$Message) { Write-Host ''; Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Ok([string]$Message)   { Write-Host "    $Message" -ForegroundColor Green }
function Write-Info([string]$Message) { Write-Host "    $Message" }
function Write-Hint([string]$Message) { Write-Host "    $Message" -ForegroundColor Yellow }

function Test-Blank($Value) { return [string]::IsNullOrWhiteSpace([string]$Value) }

# With -NoPrompt every question is answered "no": AzCopy is not installed and nothing is saved.
# (The EpiCloud module is the exception: it is installed for the current user without asking.)
function Read-YesNo([string]$Question, [bool]$Default = $true) {
    if ($NoPrompt) { return $false }
    $hint = '[y/N]'
    if ($Default) { $hint = '[Y/n]' }
    while ($true) {
        $answer = ([string](Read-Host "    $Question $hint")).Trim()
        if ($answer -eq '') { return $Default }
        if ($answer -match '^(y|yes)$') { return $true }
        if ($answer -match '^(n|no)$') { return $false }
    }
}

# ---------------------------------------------------------------- settings

# KEY=VALUE lines. A value is everything after the first "=", so secrets may contain = and #.
function Read-EnvFile([string]$Path) {
    $values = @{}
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $values }
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        if ($line -notmatch '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)$') { continue }
        $name  = $Matches[1]
        $value = $Matches[2].Trim()
        if ($value -match '^"(.*)"$' -or $value -match "^'(.*)'$") { $value = $Matches[1] }
        $values[$name] = $value
    }
    return $values
}

# Fills in the given values and keeps every other line. Starts from .env.example if there is no .env.
function Save-EnvFile([string]$Path, [hashtable]$Values) {
    $source = $Path
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { $source = $EnvExampleFile }
    $lines = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $source -PathType Leaf) {
        foreach ($line in [System.IO.File]::ReadAllLines($source)) { $lines.Add($line) }
    }
    foreach ($name in $Values.Keys) {
        $newLine = $name + '=' + $Values[$name]
        $index = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match ('^\s*(?:export\s+)?' + $name + '\s*=')) { $index = $i }
        }
        if ($index -ge 0) { $lines[$index] = $newLine } else { $lines.Add($newLine) }
    }
    [System.IO.File]::WriteAllLines($Path, $lines.ToArray(), (New-Object System.Text.UTF8Encoding -ArgumentList $false))
    if (-not $OnWindows) { & chmod 600 $Path }
    Write-Ok "Saved in $Path (ignored by git)."
}

function Resolve-Setting([string]$ParamValue, [hashtable]$FileValues, [string]$Name, [string]$Default) {
    if (-not (Test-Blank $ParamValue)) { return [pscustomobject]@{ Value = $ParamValue.Trim(); Source = 'parameter' } }
    $fromEnv = [System.Environment]::GetEnvironmentVariable($Name)
    if (-not (Test-Blank $fromEnv)) { return [pscustomobject]@{ Value = $fromEnv.Trim(); Source = "environment variable $Name" } }
    if ($FileValues.ContainsKey($Name) -and -not (Test-Blank $FileValues[$Name])) {
        return [pscustomobject]@{ Value = $FileValues[$Name]; Source = '.env' }
    }
    return [pscustomobject]@{ Value = $Default; Source = 'default' }
}

# Accepts / or \ on every OS, ~ and {home}, and %VAR% (Windows-style env vars).
function Resolve-FullPath([string]$Path, [string]$BaseDir) {
    $p = $Path.Trim().Replace('{home}', $HomeDir)
    if ($p -eq '~' -or $p.StartsWith('~/') -or $p.StartsWith('~\')) { $p = $HomeDir + $p.Substring(1) }
    $p = [System.Environment]::ExpandEnvironmentVariables($p)
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $p = $p.Replace('\', $sep).Replace('/', $sep)
    if (-not [System.IO.Path]::IsPathRooted($p)) { $p = Join-Path $BaseDir $p }
    $full = [System.IO.Path]::GetFullPath($p)
    if ($full.Length -gt 3) { $full = $full.TrimEnd($sep) }   # keep "D:\" and "/"
    return $full
}

function Expand-Tokens([string]$Text, [hashtable]$Tokens) {
    foreach ($key in $Tokens.Keys) { $Text = $Text.Replace('{' + $key + '}', [string]$Tokens[$key]) }
    return $Text
}

function Show-SetupHelp {
    Write-Hint 'Some required settings are missing. You need your own DXP API credential (about a minute, one time):'
    Write-Info "1. Open the PaaS Portal ($PortalUrl) and your project."
    Write-Info '2. On the API tab, click "Add API credentials", tick only the environment you need, and save.'
    Write-Info '3. Copy the key and the secret right away: the secret is shown only once.'
    Write-Info 'No access to the portal? Ask your tech lead to add you to the project.'
    Write-Info 'Answer below, or press Ctrl+C and fill in .env yourself (copy .env.example).'
}

# ---------------------------------------------------------------- tools

function Import-EpiCloud {
    # Windows PowerShell 5.1 may default to TLS 1.0, which PowerShell Gallery and DXP refuse.
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    }
    if (-not (Get-Module -ListAvailable -Name EpiCloud)) {
        Write-Info 'Installing the EpiCloud PowerShell module (Optimizely DXP API) for your user...'
        Install-Module -Name EpiCloud -Scope CurrentUser -Force -AllowClobber -Repository PSGallery
    }
    Import-Module -Name EpiCloud
}

function Find-AzCopy {
    $cmd = Get-Command azcopy -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    # A fresh install is on PATH only in new terminals; look where winget and Homebrew put it.
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($OnWindows) {
        foreach ($root in @($env:LOCALAPPDATA, $env:ProgramFiles)) {
            if (Test-Blank $root) { continue }
            $candidates.Add((Join-Path $root 'Microsoft\WinGet\Links\azcopy.exe'))
            $pkgRoot = Join-Path $root 'Microsoft\WinGet\Packages'
            if (Test-Path -LiteralPath $pkgRoot) {
                Get-ChildItem -LiteralPath $pkgRoot -Directory -Filter 'Microsoft.Azure.AZCopy*' -ErrorAction SilentlyContinue |
                    Get-ChildItem -Filter 'azcopy.exe' -Recurse -ErrorAction SilentlyContinue |
                    Sort-Object LastWriteTime -Descending |
                    ForEach-Object { $candidates.Add($_.FullName) }
            }
        }
    } else {
        $candidates.Add('/opt/homebrew/bin/azcopy')
        $candidates.Add('/usr/local/bin/azcopy')
    }
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c -PathType Leaf) { return $c } }
    return $null
}

function Get-AzCopyPath {
    $path = Find-AzCopy
    if ($path) { return $path }

    $how = 'brew install azcopy'
    $installer = 'brew'
    if ($OnWindows) { $how = 'winget install Microsoft.Azure.AZCopy.10'; $installer = 'winget' }

    Write-Hint 'AzCopy (the Microsoft tool that downloads the files) is not installed.'
    if ((Get-Command $installer -ErrorAction SilentlyContinue) -and (Read-YesNo "Install it now ($how)?")) {
        # Out-Host: keep the installer's output out of this function's return value.
        if ($OnWindows) { & winget install --id Microsoft.Azure.AZCopy.10 --exact --accept-source-agreements --accept-package-agreements | Out-Host }
        else { & brew install azcopy | Out-Host }
        $path = Find-AzCopy
        if ($path) { return $path }
    }
    throw "AzCopy is required. Install it with: $how  (then run this again)."
}

# ---------------------------------------------------------------- DXP and files

function Select-MediaContainer([string[]]$Names, [string]$EnvName) {
    $media = @($Names | Where-Object { $_ -notmatch $NotMediaPattern })
    if ($media.Count -eq 1) { return $media[0] }
    if ($media.Count -eq 0) {
        throw "No media container found in $EnvName. Containers: $($Names -join ', '). Pass -Container explicitly."
    }
    if ($NoPrompt) { throw "Several possible media containers in ${EnvName}: $($media -join ', '). Pass -Container." }
    Write-Hint "Several possible media containers in ${EnvName}:"
    for ($i = 0; $i -lt $media.Count; $i++) { Write-Info ("[{0}] {1}" -f ($i + 1), $media[$i]) }
    $answer = Read-Host '    Choose a number'
    $index = 0
    if (-not [int]::TryParse($answer, [ref]$index) -or $index -lt 1 -or $index -gt $media.Count) {
        throw 'Invalid choice. Pass -Container explicitly.'
    }
    return $media[$index - 1]
}

function Get-BlobRootReport([string]$Path) {
    $dirs  = @(Get-ChildItem -LiteralPath $Path -Directory -ErrorAction SilentlyContinue)
    $guids = @($dirs | Where-Object { $_.Name -match '^[0-9a-fA-F]{32}$' })
    $count = 0
    $bytes = [long]0
    Get-ChildItem -LiteralPath $Path -File -Recurse -ErrorAction SilentlyContinue | ForEach-Object { $count++; $bytes += $_.Length }
    return [pscustomobject]@{ GuidFolders = $guids.Count; Files = $count; SizeMB = [math]::Round($bytes / 1MB, 1) }
}

# ---------------------------------------------------------------- main

function Invoke-Main {
    Write-Host ''
    Write-Host "Get-DxpBlobs $ScriptVersion - download Optimizely DXP media to this machine" -ForegroundColor White

    # ---- 1. settings
    Write-Step '[1/4] Settings'
    $file        = Read-EnvFile $EnvFile
    $project     = Resolve-Setting $ProjectId $file 'DXP_PROJECT_ID' ''
    $key         = Resolve-Setting '' $file 'DXP_CLIENT_KEY' ''
    $secret      = Resolve-Setting '' $file 'DXP_CLIENT_SECRET' ''
    $envName     = (Resolve-Setting $Environment $file 'DXP_ENVIRONMENT' 'Integration').Value
    $media       = (Resolve-Setting $Container $file 'DXP_BLOB_CONTAINER' '').Value
    $destSetting = Resolve-Setting $Destination $file 'DXP_BLOB_DESTINATION' $DefaultDestination

    $missing = @()
    if (Test-Blank $project.Value) { $missing += 'DXP_PROJECT_ID' }
    if (Test-Blank $key.Value)     { $missing += 'DXP_CLIENT_KEY' }
    if (Test-Blank $secret.Value)  { $missing += 'DXP_CLIENT_SECRET' }

    $typed = @{}
    if ($missing.Count -gt 0) {
        if ($NoPrompt) { throw "Missing: $($missing -join ', '). Set them in $EnvFile (copy .env.example) or as environment variables." }
        Show-SetupHelp
        if ($missing -contains 'DXP_PROJECT_ID') {
            $project = [pscustomobject]@{ Value = ([string](Read-Host '    Project id (or portal address)')).Trim(); Source = 'your answer' }
        }
        if ($missing -contains 'DXP_CLIENT_KEY') {
            $key = [pscustomobject]@{ Value = ([string](Read-Host '    Client key')).Trim(); Source = 'your answer' }
            $typed['DXP_CLIENT_KEY'] = $key.Value
        }
        if ($missing -contains 'DXP_CLIENT_SECRET') {
            $secure = Read-Host '    Client secret (hidden)' -AsSecureString
            $plain  = (New-Object System.Management.Automation.PSCredential -ArgumentList 'x', $secure).GetNetworkCredential().Password.Trim()
            $secret = [pscustomobject]@{ Value = $plain; Source = 'your answer' }
            $typed['DXP_CLIENT_SECRET'] = $plain
        }
        if ((Test-Blank $key.Value) -or (Test-Blank $secret.Value)) { throw 'The client key and client secret are required.' }
    }

    if ($project.Value -notmatch $GuidPattern) {
        throw "No project id (GUID) found in '$($project.Value)' (from $($project.Source)). Copy it from the PaaS Portal: address bar or API tab."
    }
    $id = $Matches[0].ToLowerInvariant()
    if ($missing -contains 'DXP_PROJECT_ID') { $typed['DXP_PROJECT_ID'] = $id }

    Write-Ok "Project $id (from $($project.Source)), environment $envName"

    # ---- 2. tools
    Write-Step '[2/4] Tools'
    Import-EpiCloud
    Write-Ok "EpiCloud $((Get-Module EpiCloud).Version)"
    $azcopy = $null
    if (-not $ListContainers) { $azcopy = Get-AzCopyPath; Write-Ok "AzCopy $azcopy" }

    # ---- 3. sign in
    Write-Step '[3/4] Signing in to DXP'
    $auth = @{ ProjectId = $id; ClientKey = $key.Value; ClientSecret = $secret.Value }
    try {
        $result = Get-EpiStorageContainer @auth -Environment $envName
    } catch {
        Write-Hint 'DXP did not accept the request. Check:'
        Write-Info "- the project id (from $($project.Source))"
        Write-Info "- the client key (from $($key.Source)) and secret (from $($secret.Source)): copied completely?"
        Write-Info "- that the credential has '$envName' ticked in the PaaS Portal"
        Write-Info '- your network or VPN, if the message below is about a connection'
        throw "Could not read the storage containers: $($_.Exception.Message)"
    }
    $names = @($result | ForEach-Object { $_.storageContainers } | Where-Object { -not (Test-Blank $_) } | Sort-Object -Unique)
    Write-Ok 'Signed in.'

    if ($typed.Count -gt 0 -and (Read-YesNo 'Save your answers in .env so you are not asked next time? (plain text, ignored by git)')) {
        Save-EnvFile $EnvFile $typed
    }

    if ($ListContainers) {
        Write-Info "Containers in ${envName}:"
        foreach ($n in $names) {
            $tag = ''
            if ($n -match $NotMediaPattern) { $tag = '  (not media)' }
            Write-Info "  $n$tag"
        }
        return
    }

    if (Test-Blank $media) { $media = Select-MediaContainer $names $envName }
    elseif ($names -notcontains $media) {
        throw "Container '$media' does not exist in $envName. Containers: $($names -join ', ')"
    }

    $baseDir = $PSScriptRoot
    if ($destSetting.Source -eq 'parameter') { $baseDir = (Get-Location).ProviderPath }
    $tokens = @{ env = $envName.ToLowerInvariant(); container = $media; project = $id }
    $target = Resolve-FullPath (Expand-Tokens $destSetting.Value $tokens) $baseDir

    $isProduction = $envName -eq 'Production'
    if ($isProduction -and $NoPrompt -and -not $Force -and -not $DryRun) {
        throw 'Production media can contain personal data (GDPR). Add -Force if your project agreed to download it.'
    }

    $link = Get-EpiStorageContainerSasLink @auth -Environment $envName -StorageContainer $media -RetentionHours $RetentionHours
    $sas  = [string](@($link)[0].sasLink)
    if (Test-Blank $sas) { throw 'EpiCloud returned no SAS link.' }

    # The storage account name usually contains the project's short name: easier to recognise than the GUID.
    Write-Host ''
    Write-Info "Project:     $id"
    Write-Info "Storage:     $(([uri]$sas).Host.Split('.')[0])"
    Write-Info "Environment: $envName"
    Write-Info "Container:   $media"
    Write-Info "Save to:     $target"
    if ($Mode -eq 'Sync') { Write-Info 'Mode:        Sync (only new or changed files; local files are never deleted)' }
    else { Write-Info 'Mode:        Copy (every file is downloaded again and overwrites the local one)' }

    if (-not $DryRun -and -not $Force -and -not $NoPrompt) {
        Write-Host ''
        if ($isProduction) { Write-Hint 'This is PRODUCTION. Its media can contain personal data (GDPR): download it only if your project agreed to that.' }
        if (-not (Read-YesNo 'Is this the right project and environment? Start the download?' (-not $isProduction))) {
            Write-Info 'Cancelled, nothing was downloaded. Change the values in .env or pass -ProjectId / -Environment.'
            return
        }
    }

    # ---- 4. download
    $verb = 'Downloading'
    if ($DryRun) { $verb = 'Dry run (nothing is downloaded)' }
    Write-Step "[4/4] $verb"

    if ($Mode -eq 'Sync') {
        $azArgs = @('sync', $sas, $target, '--recursive=true', '--delete-destination=false')
    } else {
        $q = $sas.IndexOf('?')
        $source = $sas.Substring(0, $q).TrimEnd('/') + '/*' + $sas.Substring($q)   # contents only, no container folder
        $azArgs = @('copy', $source, $target, '--recursive=true', '--overwrite=true')
    }
    $azArgs += '--log-level=WARNING'

    if ($DryRun) {
        $azArgs += '--dry-run'
        # AzCopy reports a destination that does not exist yet as "failed"; that is normal here.
        & $azcopy @azArgs | Where-Object { $_ -notmatch '^INFO: Accessing .* failed with error' } |
            ForEach-Object { $_ -replace 'sig=[^&\s"]+', 'sig=REDACTED' } | Out-Host
    } else {
        if (-not (Test-Path -LiteralPath $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
        & $azcopy @azArgs
    }
    if ($LASTEXITCODE -ne 0) {
        throw "AzCopy failed (exit code $LASTEXITCODE). Run this again to resume: in Sync mode finished files are skipped. AzCopy logs: $(Join-Path $HomeDir '.azcopy')"
    }
    if ($DryRun) { Write-Ok 'Dry run finished: nothing was downloaded or changed.'; return }

    $report = Get-BlobRootReport $target
    Write-Host ''
    Write-Host 'Done' -ForegroundColor Green
    Write-Info ("{0} files, {1} MB in {2}" -f $report.Files, $report.SizeMB, $target)
    if ($report.Files -eq 0) {
        Write-Hint "The folder is empty: container '$media' has no files. Is it the right container? See them all with -ListContainers."
        return
    }
    if ($report.GuidFolders -eq 0) {
        Write-Hint 'No GUID-named folders at the top level. FileBlobProvider expects <Path>/<32-hex-guid>/<file>. Is this the media container?'
    }
    Write-Host ''
    Write-Info 'First time? Set this in appsettings.Development.json (merge it into the existing "EPiServer" section), then restart the site:'
    Write-Host ('      "EPiServer": { "Cms": { "FileBlobProvider": { "Path": "' + $target.Replace('\', '\\') + '" } } }') -ForegroundColor White
}

try {
    Invoke-Main
} catch {
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Help: $(Join-Path $PSScriptRoot 'README.md')" -ForegroundColor DarkGray
    exit 1
}
exit 0
