#Requires -Version 5.1
<#
.SYNOPSIS
    Stops the ldplayer-api.exe process and verifies the port is released.
.EXAMPLE
    .\stop-ldplayer-api.ps1
.EXAMPLE
    .\stop-ldplayer-api.ps1 -CurrentDirOnly -RemoveTempLogs
.EXAMPLE
    .\stop-ldplayer-api.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ListenAddr = '127.0.0.1:18080',
    [string]$ProcessName = 'ldplayer-api',
    [int]$TimeoutSeconds = 5,
    [switch]$CurrentDirOnly,
    [switch]$RemoveTempLogs
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Summary = New-Object System.Collections.Generic.List[object]

function Add-CheckResult {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('PASS', 'WARN', 'FAIL', 'SKIP')][string]$Status,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Detail
    )
    $script:Summary.Add([pscustomobject]@{
        Check  = $Name
        Status = $Status
        Detail = $Detail
    })
    $color = switch ($Status) {
        'PASS' { 'Green' }
        'WARN' { 'Yellow' }
        'FAIL' { 'Red' }
        default { 'Gray' }
    }
    Write-Host "[$Status] $Name - $Detail" -ForegroundColor $color
}

function Write-Section {
    param([Parameter(Mandatory)][string]$Title)
    Write-Host ''
    Write-Host "=== $Title ===" -ForegroundColor Cyan
}

function Invoke-NativeCapture {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @()
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $global:LASTEXITCODE = 0
        $out = (& $FilePath @Arguments 2>&1 | Out-String).Trim()
        $code = if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { 0 }
        return [pscustomobject]@{
            ExitCode = $code
            Output   = $out
        }
    }
    finally {
        $ErrorActionPreference = $prev
    }
}

function Get-AnyEnv {
    param([Parameter(Mandatory)][string]$Name)
    $u = [Environment]::GetEnvironmentVariable($Name, 'User')
    if (-not [string]::IsNullOrWhiteSpace($u)) { return $u.Trim() }
    $m = [Environment]::GetEnvironmentVariable($Name, 'Machine')
    if (-not [string]::IsNullOrWhiteSpace($m)) { return $m.Trim() }
    $p = [Environment]::GetEnvironmentVariable($Name, 'Process')
    if (-not [string]::IsNullOrWhiteSpace($p)) { return $p.Trim() }
    return ''
}

function Test-TcpPortListening {
    param(
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutMs = 400
    )
    $parsedIp = $null
    $client = if ([System.Net.IPAddress]::TryParse($HostName, [ref]$parsedIp)) {
        New-Object System.Net.Sockets.TcpClient($parsedIp.AddressFamily)
    }
    else {
        New-Object System.Net.Sockets.TcpClient
    }
    try {
        $ar = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            return $false
        }
        $client.EndConnect($ar)
        return $true
    }
    catch {
        return $false
    }
    finally {
        $client.Close()
    }
}

function Get-ListeningPortOwner {
    param([Parameter(Mandatory)][int]$Port)
    $owners = New-Object System.Collections.Generic.List[string]
    try {
        $conns = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
        $pids = @($conns | Select-Object -ExpandProperty OwningProcess -Unique)
        foreach ($procId in $pids) {
            if ($procId -le 0) { continue }
            $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
            if ($p) {
                $owners.Add("PID $procId ($($p.ProcessName))")
            }
            else {
                $owners.Add("PID $procId")
            }
        }
    }
    catch {
        Write-Verbose "Get-NetTCPConnection failed: $($_.Exception.Message)"
    }
    return @($owners)
}

function Get-ProcessPathSafe {
    param([Parameter(Mandatory)][System.Diagnostics.Process]$Process)
    try {
        if ($Process.Path) {
            return [string]$Process.Path
        }
    }
    catch {
        Write-Verbose "Could not read path for PID $($Process.Id): $($_.Exception.Message)"
    }
    return ''
}

# === Main scenario ===

$workDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$expectedExe = Join-Path $workDir 'ldplayer-api.exe'
$procNameClean = ($ProcessName -replace '\.exe$', '').Trim()
$hasFailure = $false
$simulatedOnly = $false

if (-not $PSBoundParameters.ContainsKey('ListenAddr')) {
    $envAddr = Get-AnyEnv -Name 'LD_ADDR'
    if ($envAddr) { $ListenAddr = $envAddr }
}

$listenHost = ''
$listenPort = 0
$addrValid = $false
if ($ListenAddr -match '^\[([^\]]+)\]:(\d+)$') {
    $listenHost = $Matches[1].Trim()
    $listenPort = [int]$Matches[2]
    $addrValid = $true
}
elseif ($ListenAddr -match '^([^:]+):(\d+)$') {
    $listenHost = $Matches[1].Trim()
    $listenPort = [int]$Matches[2]
    $addrValid = $true
}

Write-Section -Title '1. Finding and stopping the process'
if ([string]::IsNullOrWhiteSpace($procNameClean)) {
    Add-CheckResult -Name 'Process name' -Status 'FAIL' -Detail 'ProcessName is empty'
    $hasFailure = $true
    $targets = @()
}
else {
    $allMatching = @(Get-Process -Name $procNameClean -ErrorAction SilentlyContinue)
    if ($CurrentDirOnly) {
        $targets = @($allMatching | Where-Object {
            $pPath = Get-ProcessPathSafe -Process $_
            $pPath -and ($pPath -ieq $expectedExe)
        })
        $skippedCount = $allMatching.Count - $targets.Count
        if ($skippedCount -gt 0) {
            Add-CheckResult -Name 'Other instances' -Status 'WARN' -Detail "Skipped $skippedCount process(es) outside $workDir"
        }
    }
    else {
        $targets = $allMatching
    }
}

if ($targets.Count -eq 0 -and (-not $hasFailure)) {
    Add-CheckResult -Name 'Server process' -Status 'PASS' -Detail "No running '$procNameClean' process found"
}
else {
    foreach ($proc in $targets) {
        $procId = $proc.Id
        $procPath = Get-ProcessPathSafe -Process $proc
        $pathLabel = if ($procPath) { $procPath } else { '<path unavailable>' }

        if (-not $PSCmdlet.ShouldProcess("PID $procId ($pathLabel)", 'Stop process')) {
            $simulatedOnly = $true
            Add-CheckResult -Name "Stop PID $procId" -Status 'SKIP' -Detail "WhatIf: would stop $pathLabel"
            continue
        }

        try {
            Stop-Process -Id $procId -ErrorAction Stop
        }
        catch {
            if (Get-Process -Id $procId -ErrorAction SilentlyContinue) {
                try {
                    Stop-Process -Id $procId -Force -ErrorAction Stop
                }
                catch {
                    if (Get-Process -Id $procId -ErrorAction SilentlyContinue) {
                        $hasFailure = $true
                        Add-CheckResult -Name "Stop PID $procId" -Status 'FAIL' -Detail "Failed to stop ($pathLabel): $($_.Exception.Message). Try running PowerShell as Administrator."
                        continue
                    }
                }
            }
        }

        $deadline = (Get-Date).AddSeconds([math]::Max(1, $TimeoutSeconds))
        $exited = $false
        while ((Get-Date) -lt $deadline) {
            if (-not (Get-Process -Id $procId -ErrorAction SilentlyContinue)) {
                $exited = $true
                break
            }
            Start-Sleep -Milliseconds 150
        }

        if (-not $exited) {
            try {
                Stop-Process -Id $procId -Force -ErrorAction Stop
                Start-Sleep -Milliseconds 300
            }
            catch {
                Write-Verbose "Forced stop attempt on PID $procId failed: $($_.Exception.Message)"
            }
            $exited = -not (Get-Process -Id $procId -ErrorAction SilentlyContinue)
        }

        if ($exited) {
            Add-CheckResult -Name "Stop PID $procId" -Status 'PASS' -Detail "Stopped ($pathLabel)"
        }
        else {
            $hasFailure = $true
            Add-CheckResult -Name "Stop PID $procId" -Status 'FAIL' -Detail "Process still running after ${TimeoutSeconds}s ($pathLabel)"
        }
    }
}

Write-Section -Title '2. Port check'
if (-not $addrValid) {
    Add-CheckResult -Name 'ListenAddr format' -Status 'WARN' -Detail "Could not parse '$ListenAddr' (expected host:port); port check skipped"
}
elseif ($simulatedOnly) {
    Add-CheckResult -Name "Port $listenPort" -Status 'SKIP' -Detail 'WhatIf mode: skipped waiting for port release'
}
else {
    $portDeadline = (Get-Date).AddSeconds([math]::Max(1, $TimeoutSeconds))
    $stillListening = Test-TcpPortListening -HostName $listenHost -Port $listenPort
    while ($stillListening -and ((Get-Date) -lt $portDeadline)) {
        Start-Sleep -Milliseconds 200
        $stillListening = Test-TcpPortListening -HostName $listenHost -Port $listenPort
    }

    if (-not $stillListening) {
        Add-CheckResult -Name "Port $listenPort" -Status 'PASS' -Detail "$ListenAddr is free"
    }
    else {
        $owners = @(Get-ListeningPortOwner -Port $listenPort)
        $ownerText = if ($owners.Count -gt 0) { $owners -join ', ' } else { 'unknown process' }
        $hasFailure = $true
        Add-CheckResult -Name "Port $listenPort" -Status 'FAIL' -Detail "$ListenAddr is still listening by $ownerText"
    }
}

Write-Section -Title '3. Temporary logs'
if ($RemoveTempLogs) {
    $tempDir = [System.IO.Path]::GetTempPath()
    $logFiles = @(
        Get-ChildItem -LiteralPath $tempDir -Filter 'ldplayer-api-out-*.log' -File -ErrorAction SilentlyContinue
        Get-ChildItem -LiteralPath $tempDir -Filter 'ldplayer-api-err-*.log' -File -ErrorAction SilentlyContinue
    )
    if ($logFiles.Count -eq 0) {
        Add-CheckResult -Name 'Temp logs' -Status 'PASS' -Detail 'No temporary ldplayer-api logs found'
    }
    else {
        $removed = 0
        foreach ($f in $logFiles) {
            if (-not $PSCmdlet.ShouldProcess($f.FullName, 'Remove temporary log file')) {
                continue
            }
            try {
                Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
                $removed++
            }
            catch {
                Add-CheckResult -Name 'Temp logs' -Status 'WARN' -Detail "Could not remove $($f.Name): $($_.Exception.Message)"
            }
        }
        if ($removed -gt 0) {
            Add-CheckResult -Name 'Temp logs' -Status 'PASS' -Detail "Removed $removed file(s) from $tempDir"
        }
    }
}
else {
    Add-CheckResult -Name 'Temp logs' -Status 'SKIP' -Detail 'Pass -RemoveTempLogs to clean %TEMP%\ldplayer-api-*.log'
}

Write-Section -Title 'Summary'
$script:Summary | Format-Table -AutoSize | Out-Host

if ($hasFailure) {
    exit 1
}