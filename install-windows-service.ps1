[CmdletBinding()]
param(
    [ValidateSet('Install', 'Uninstall', 'Restart')]
    [string]$Action = 'Install',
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

function Test-DigipinHealth {
    $healthUri = 'http://127.0.0.1:15001/api-docs'
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        try {
            $response = Invoke-WebRequest -Uri $healthUri -UseBasicParsing -TimeoutSec 3 -ErrorAction Stop
            if ($response.StatusCode -eq 200) {
                return $true
            }
        }
        catch {
            Start-Sleep -Seconds 1
        }
    }

    return $false
}

$nssmDirectory = if ([Environment]::Is64BitOperatingSystem) {
    'win64'
}
else {
    'win32'
}
$bundledNssmPath = Join-Path $projectRoot "nssm-2.24\nssm-2.24\$nssmDirectory\nssm.exe"

if ($Action -ne 'Install') {
    $existingService = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if (-not $existingService) {
        if ($Action -eq 'Uninstall') {
            Write-Host "Service '$ServiceName' is not installed."
            return
        }
        throw "Cannot restart '$ServiceName': the service is not installed."
    }

    $serviceRegistryPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    $serviceImagePath = (Get-ItemProperty -LiteralPath $serviceRegistryPath -Name ImagePath -ErrorAction SilentlyContinue).ImagePath
    if ($serviceImagePath -notmatch '(?i)nssm\.exe') {
        throw "Service '$ServiceName' is not managed by NSSM; refusing to $($Action.ToLowerInvariant()) it."
    }

    if ($Action -eq 'Restart') {
        if ((Get-Service -Name $ServiceName).Status -ne 'Stopped') {
            Stop-Service -Name $ServiceName -ErrorAction Stop
            (Get-Service -Name $ServiceName).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
        }
        Start-Service -Name $ServiceName -ErrorAction Stop
        (Get-Service -Name $ServiceName).WaitForStatus('Running', [TimeSpan]::FromSeconds(30))

        if (-not (Test-DigipinHealth)) {
            throw 'Service restarted, but the health check failed at http://127.0.0.1:15001/api-docs.'
        }

        Write-Host "Service '$ServiceName' restarted and passed its health check."
        return
    }

    if ($existingService.Status -ne 'Stopped') {
        Stop-Service -Name $ServiceName -ErrorAction Stop
        (Get-Service -Name $ServiceName).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
    }

    & "$env:SystemRoot\System32\sc.exe" delete $ServiceName
    if ($LASTEXITCODE -ne 0) {
        throw "Windows failed to uninstall service '$ServiceName' (exit code $LASTEXITCODE)."
    }

    for ($attempt = 0; $attempt -lt 30 -and (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue); $attempt++) {
        Start-Sleep -Seconds 1
    }
    Write-Host "Service '$ServiceName' uninstalled. Application files and logs were left in place."
    return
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

$nssmPath = $bundledNssmPath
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

if (-not (Test-DigipinHealth)) {
    throw 'The service did not respond successfully at http://127.0.0.1:15001/api-docs. Check the service logs.'
}

Write-Host "DIGIPIN API service '$ServiceName' is installed and responding at http://127.0.0.1:15001/api-docs."
Write-Host "IIS can proxy digipin.hybrsoft.com to http://127.0.0.1:15001."
Write-Host "Service logs: $logDirectory"
