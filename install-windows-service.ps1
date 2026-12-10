[CmdletBinding()]
param(
    [string]$ServiceName = 'DigipinApi',
    [string]$NodeExePath,
    [switch]$SkipDependencyInstall
)

$ErrorActionPreference = 'Stop'
$projectRoot = $PSScriptRoot
$serverScript = Join-Path $projectRoot 'server.js'
$packageJson = Join-Path $projectRoot 'package.json'
$packageLock = Join-Path $projectRoot 'package-lock.json'
$logDirectory = Join-Path $projectRoot 'logs'

if ($ServiceName -notmatch '^[A-Za-z0-9_.-]+$') {
    throw 'ServiceName may contain only letters, numbers, periods, underscores, and hyphens.'
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object -TypeName Security.Principal.WindowsPrincipal -ArgumentList $identity
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script from an elevated PowerShell window (Run as administrator).'
}

if (-not (Test-Path -LiteralPath $serverScript -PathType Leaf) -or
    -not (Test-Path -LiteralPath $packageJson -PathType Leaf)) {
    throw "Expected server.js and package.json in the script directory: $projectRoot"
}

if ([string]::IsNullOrWhiteSpace($NodeExePath)) {
    $nodeCommand = Get-Command node.exe -ErrorAction SilentlyContinue
    if ($nodeCommand) {
        $NodeExePath = $nodeCommand.Source
    }
    else {
        $commonNodePaths = @(
            (Join-Path $env:ProgramFiles 'nodejs\node.exe'),
            (Join-Path ${env:ProgramFiles(x86)} 'nodejs\node.exe')
        )
        $NodeExePath = $commonNodePaths |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
            Select-Object -First 1
    }
}

if ([string]::IsNullOrWhiteSpace($NodeExePath) -or
    -not (Test-Path -LiteralPath $NodeExePath -PathType Leaf)) {
    throw 'Node.js was not found. Install Node.js 18 or later, or pass its path with -NodeExePath.'
}

$NodeExePath = (Resolve-Path -LiteralPath $NodeExePath).Path
$nodeVersion = & $NodeExePath --version
if ($LASTEXITCODE -ne 0 -or $nodeVersion -notmatch '^v(?<Major>\d+)\.') {
    throw "Could not determine the Node.js version from $NodeExePath."
}
if ([int]$Matches.Major -lt 18) {
    throw "Node.js 18 or later is required by this project's Express 5 dependency. Found $nodeVersion."
}

$npmCommand = Get-Command npm.cmd -ErrorAction SilentlyContinue
$npmPath = if ($npmCommand) {
    $npmCommand.Source
}
else {
    Join-Path (Split-Path -Parent $NodeExePath) 'npm.cmd'
}

if (-not $SkipDependencyInstall) {
    if (-not (Test-Path -LiteralPath $packageLock -PathType Leaf)) {
        throw 'package-lock.json was not found; cannot install dependencies reproducibly.'
    }
    if (-not (Test-Path -LiteralPath $npmPath -PathType Leaf)) {
        throw "npm.cmd was not found beside Node.js. Install npm or use -SkipDependencyInstall."
    }

    Push-Location $projectRoot
    try {
        & $npmPath ci --omit=dev
        if ($LASTEXITCODE -ne 0) {
            throw "npm ci failed with exit code $LASTEXITCODE."
        }
    }
    finally {
        Pop-Location
    }
}

$nssmDirectory = if ([Environment]::Is64BitOperatingSystem) {
    'win64'
}
else {
    'win32'
}
$nssmPath = Join-Path $projectRoot "nssm-2.24\nssm-2.24\$nssmDirectory\nssm.exe"
while (-not (Test-Path -LiteralPath $nssmPath -PathType Leaf)) {
    Write-Host "NSSM executable not found: $nssmPath"
    $nssmPath = (Read-Host 'Enter the full path to nssm.exe').Trim().Trim('"')
}

New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
$stdoutLog = Join-Path $logDirectory 'digipin-service.log'
$stderrLog = Join-Path $logDirectory 'digipin-service-error.log'

function Invoke-Nssm {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)

    & $nssmPath @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "NSSM command failed (exit code $LASTEXITCODE): $($Arguments -join ' ')"
    }
}

$existingService = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if ($existingService) {
    $serviceRegistryPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    $serviceImagePath = (Get-ItemProperty -LiteralPath $serviceRegistryPath -Name ImagePath -ErrorAction SilentlyContinue).ImagePath
    if ($serviceImagePath -notmatch '(?i)nssm\.exe') {
        throw "A non-NSSM Windows service named '$ServiceName' already exists. Choose another -ServiceName."
    }

    if ($existingService.Status -ne 'Stopped') {
        Invoke-Nssm -Arguments @('stop', $ServiceName)
        $existingService = Get-Service -Name $ServiceName
        $existingService.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
    }
}
else {
    $quotedServerScript = '"' + $serverScript + '"'
    Invoke-Nssm -Arguments @('install', $ServiceName, $NodeExePath, $quotedServerScript)
}

Invoke-Nssm -Arguments @('set', $ServiceName, 'AppDirectory', $projectRoot)
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppEnvironmentExtra', 'PORT=15001', 'NODE_ENV=production')
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppExit', 'Default', 'Restart')
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppRestartDelay', '5000')
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppStdout', $stdoutLog)
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppStderr', $stderrLog)
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppRotateFiles', '1')
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppRotateOnline', '1')
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppRotateBytes', '10485760')
Invoke-Nssm -Arguments @('set', $ServiceName, 'DisplayName', 'DIGIPIN API')
Invoke-Nssm -Arguments @('set', $ServiceName, 'Description', 'DIGIPIN API service for the IIS reverse proxy.')
Invoke-Nssm -Arguments @('set', $ServiceName, 'Start', 'SERVICE_AUTO_START')
Invoke-Nssm -Arguments @('start', $ServiceName)

$healthUri = 'http://127.0.0.1:15001/api-docs'
$healthy = $false
for ($attempt = 0; $attempt -lt 30; $attempt++) {
    try {
        $response = Invoke-WebRequest -Uri $healthUri -UseBasicParsing -TimeoutSec 3
        if ($response.StatusCode -eq 200) {
            $healthy = $true
            break
        }
    }
    catch {
        Start-Sleep -Seconds 1
    }
}

if (-not $healthy) {
    throw "The service did not respond successfully at $healthUri. Check $stderrLog and $stdoutLog."
}

Write-Host "DIGIPIN API service '$ServiceName' is installed and responding at $healthUri."
Write-Host "IIS can proxy digipin.hybrsoft.com to http://127.0.0.1:15001."
Write-Host "Service logs: $logDirectory"
