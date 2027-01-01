#Requires -Version 5.1
<#
.SYNOPSIS
    Environment checks, LDPlayer path discovery, environment variable setup, build,
    ADB checks and authorization tests for ldplayer-api.
.EXAMPLE
    .\setup-ldplayer-api.ps1
.EXAMPLE
    .\setup-ldplayer-api.ps1 -LdDir "C:\LDPlayer\LDPlayer14" -TestApkPath "C:\temp\app.apk"
#>
[CmdletBinding()]
param(
    [string]$LdDir = '',
    [string]$AdbExe = '',
    [string]$ListenAddr = '127.0.0.1:18080',
    [int]$InstanceIndex = 0,
    [switch]$RegenerateApiKey,
    [switch]$ShowKey,
    [switch]$Rebuild,
    [switch]$TestOpenUrl,
    [string]$TestApkPath = '',
    [switch]$KeepRunning,
    [switch]$SkipPersistEnv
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

function Get-PersistedEnv {
    param([Parameter(Mandatory)][string]$Name)
    $u = [Environment]::GetEnvironmentVariable($Name, 'User')
    if (-not [string]::IsNullOrWhiteSpace($u)) { return $u.Trim() }
    $m = [Environment]::GetEnvironmentVariable($Name, 'Machine')
    if (-not [string]::IsNullOrWhiteSpace($m)) { return $m.Trim() }
    return ''
}

function Get-AnyEnv {
    param([Parameter(Mandatory)][string]$Name)
    $persisted = Get-PersistedEnv -Name $Name
    if ($persisted) { return $persisted }
    $p = [Environment]::GetEnvironmentVariable($Name, 'Process')
    if (-not [string]::IsNullOrWhiteSpace($p)) { return $p.Trim() }
    return ''
}

function Set-UserAndSessionEnv {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Value,
        [switch]$NoPersist
    )
    if ($PSCmdlet.ShouldProcess($Name, 'Set environment variable')) {
        [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
        if (-not $NoPersist) {
            [Environment]::SetEnvironmentVariable($Name, $Value, 'User')
        }
    }
}

function Get-RandomHexApiKey {
    param([int]$ByteCount = 32)
    $bytes = New-Object byte[] $ByteCount
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    }
    finally {
        $rng.Dispose()
    }
    return ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
}

function Format-MaskedSecret {
    param([string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return '<empty>' }
    if ($Value.Length -le 8) { return ('*' * $Value.Length) }
    return "$($Value.Substring(0, 4))...$($Value.Substring($Value.Length - 4)) (len=$($Value.Length))"
}

function Find-LdPlayerCandidates {
    param([string]$ExplicitDir)
    $found = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $addIfValid = {
        param([string]$PathCandidate)
        if ([string]::IsNullOrWhiteSpace($PathCandidate)) { return }
        $clean = $PathCandidate.Trim().Trim('"').TrimEnd('\')
        if (-not $clean) { return }
        if ((Test-Path -LiteralPath (Join-Path $clean 'ldconsole.exe')) -and $seen.Add($clean)) {
            $found.Add($clean)
        }
    }

    & $addIfValid $ExplicitDir
    & $addIfValid (Get-AnyEnv -Name 'LD_DIR')

    try {
        $procs = @(Get-Process -Name 'dnplayer' -ErrorAction SilentlyContinue)
        foreach ($p in $procs) {
            if ($p.Path) {
                & $addIfValid (Split-Path -Parent $p.Path)
            }
        }
    }
    catch {
        Write-Verbose "Could not inspect dnplayer processes: $($_.Exception.Message)"
    }

    $drives = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)
    $relPaths = @(
        'LDPlayer\LDPlayer14',
        'LDPlayer14',
        'LDPlayer\LDPlayer9',
        'LDPlayer9',
        'LDPlayer\LDPlayer4',
        'Program Files\LDPlayer\LDPlayer14',
        'Program Files (x86)\LDPlayer\LDPlayer14'
    )
    foreach ($d in $drives) {
        foreach ($rel in $relPaths) {
            & $addIfValid (Join-Path $d.Root $rel)
        }
    }

    try {
        $shell = New-Object -ComObject WScript.Shell
        $shortcutDirs = @(
            [Environment]::GetFolderPath('Desktop'),
            [Environment]::GetFolderPath('CommonDesktopDirectory'),
            [Environment]::GetFolderPath('Programs'),
            [Environment]::GetFolderPath('CommonPrograms')
        ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }

        foreach ($sDir in $shortcutDirs) {
            $lnks = @(Get-ChildItem -LiteralPath $sDir -Filter '*LDPlayer*.lnk' -Recurse -ErrorAction SilentlyContinue)
            foreach ($lnk in $lnks) {
                try {
                    $target = $shell.CreateShortcut($lnk.FullName).TargetPath
                    if ($target -and (Test-Path -LiteralPath $target)) {
                        & $addIfValid (Split-Path -Parent $target)
                    }
                }
                catch {
                    Write-Verbose "Could not read shortcut '$($lnk.FullName)': $($_.Exception.Message)"
                }
            }
        }
    }
    catch {
        Write-Verbose "Could not scan shortcuts: $($_.Exception.Message)"
    }

    foreach ($d in $drives) {
        $base = Join-Path $d.Root 'LDPlayer'
        if (Test-Path -LiteralPath $base) {
            $hits = @(Get-ChildItem -LiteralPath $base -Filter 'ldconsole.exe' -Recurse -Depth 2 -ErrorAction SilentlyContinue)
            foreach ($h in $hits) {
                & $addIfValid $h.DirectoryName
            }
        }
    }

    return @($found)
}

function Test-PortInExcludedRange {
    param([Parameter(Mandatory)][int]$Port)
    try {
        $res = Invoke-NativeCapture -FilePath 'netsh' -Arguments @('interface', 'ipv4', 'show', 'excludedportrange', 'protocol=tcp')
        $lines = @($res.Output -split '\r?\n')
        foreach ($line in $lines) {
            if ($line -match '^\s*(\d+)\s+(\d+)') {
                $start = [int]$Matches[1]
                $end = [int]$Matches[2]
                if ($Port -ge $start -and $Port -le $end) {
                    return [pscustomobject]@{ Excluded = $true; Start = $start; End = $end }
                }
            }
        }
    }
    catch {
        Write-Verbose "Could not query excludedportrange: $($_.Exception.Message)"
    }
    return [pscustomobject]@{ Excluded = $false; Start = 0; End = 0 }
}

function Test-TcpPortBindable {
    param(
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][int]$Port
    )
    $ip = [System.Net.IPAddress]::Loopback
    if ($HostName -and $HostName -ne 'localhost') {
        $parsed = $null
        if ([System.Net.IPAddress]::TryParse($HostName, [ref]$parsed)) {
            $ip = $parsed
        }
    }
    $listener = New-Object System.Net.Sockets.TcpListener($ip, $Port)
    try {
        $listener.Start()
        return [pscustomobject]@{ Ok = $true; ErrorCode = 0; Message = 'Free' }
    }
    catch [System.Net.Sockets.SocketException] {
        $ex = $_.Exception
        return [pscustomobject]@{ Ok = $false; ErrorCode = $ex.ErrorCode; Message = $ex.Message }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; ErrorCode = -1; Message = $_.Exception.Message }
    }
    finally {
        $listener.Stop()
    }
}

function Test-TcpPortListening {
    param(
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutMs = 400
    )
    $client = New-Object System.Net.Sockets.TcpClient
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

function Invoke-ApiRequest {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Url,
        [hashtable]$Headers = @{},
        [string]$JsonBody = '',
        [int]$TimeoutSec = 20
    )
    $params = @{
        Method          = $Method
        Uri             = $Url
        Headers         = $Headers
        TimeoutSec      = $TimeoutSec
        UseBasicParsing = $true
        ErrorAction     = 'Stop'
    }
    if ($JsonBody) {
        $params['ContentType'] = 'application/json; charset=utf-8'
        $params['Body'] = [System.Text.Encoding]::UTF8.GetBytes($JsonBody)
    }
    try {
        $resp = Invoke-WebRequest @params
        return [pscustomobject]@{
            StatusCode = [int]$resp.StatusCode
            Body       = [string]$resp.Content
            Error      = ''
        }
    }
    catch {
        $err = $_
        $statusCode = 0
        $body = ''
        $respObj = $null
        if ($err.Exception -and $err.Exception.PSObject.Properties['Response']) {
            $respObj = $err.Exception.Response
        }
        if ($respObj) {
            try {
                $statusCode = [int]$respObj.StatusCode
            }
            catch {
                Write-Verbose "Could not read HTTP status code: $($_.Exception.Message)"
            }
            if ($respObj.PSObject.Methods.Name -contains 'GetResponseStream') {
                try {
                    $stream = $respObj.GetResponseStream()
                    if ($stream) {
                        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
                        try {
                            $body = $reader.ReadToEnd()
                        }
                        finally {
                            $reader.Dispose()
                        }
                    }
                }
                catch {
                    Write-Verbose "Could not read HTTP error body: $($_.Exception.Message)"
                }
            }
        }
        if (-not $body -and $err.ErrorDetails -and $err.ErrorDetails.Message) {
            $body = [string]$err.ErrorDetails.Message
        }
        return [pscustomobject]@{
            StatusCode = $statusCode
            Body       = $body
            Error      = $err.Exception.Message
        }
    }
}

function Invoke-AuthTests {
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [Parameter(Mandatory)][string]$ApiKey,
        [Parameter(Mandatory)][string]$Label
    )
    $allOk = $true
    $targetUrl = "$BaseUrl/instances"

    $rNoKey = Invoke-ApiRequest -Method 'GET' -Url $targetUrl
    if ($rNoKey.StatusCode -eq 401) {
        Add-CheckResult -Name "$Label (no key)" -Status 'PASS' -Detail 'HTTP 401 as expected'
    }
    else {
        $allOk = $false
        Add-CheckResult -Name "$Label (no key)" -Status 'FAIL' -Detail "Expected HTTP 401, got $($rNoKey.StatusCode) $($rNoKey.Body) $($rNoKey.Error)"
    }

    $rBadKey = Invoke-ApiRequest -Method 'GET' -Url $targetUrl -Headers @{ 'X-Api-Key' = 'invalid-test-key-0000' }
    if ($rBadKey.StatusCode -eq 401) {
        Add-CheckResult -Name "$Label (wrong key)" -Status 'PASS' -Detail 'HTTP 401 as expected'
    }
    else {
        $allOk = $false
        Add-CheckResult -Name "$Label (wrong key)" -Status 'FAIL' -Detail "Expected HTTP 401, got $($rBadKey.StatusCode) $($rBadKey.Body) $($rBadKey.Error)"
    }

    $rGood = Invoke-ApiRequest -Method 'GET' -Url $targetUrl -Headers @{ 'X-Api-Key' = $ApiKey }
    if ($rGood.StatusCode -eq 200) {
        try {
            $parsed = $rGood.Body | ConvertFrom-Json
            if (($parsed.PSObject.Properties.Name -contains 'exitCode') -and $null -ne $parsed.exitCode -and [int]$parsed.exitCode -eq 0) {
                $rawText = if ($parsed.PSObject.Properties.Name -contains 'raw') { ([string]$parsed.raw).Trim() } else { '' }
                if ($rawText.Length -gt 80) { $rawText = $rawText.Substring(0, 80) + '...' }
                Add-CheckResult -Name "$Label (valid key)" -Status 'PASS' -Detail "HTTP 200, exitCode=0, raw='$rawText'"
            }
            else {
                $allOk = $false
                Add-CheckResult -Name "$Label (valid key)" -Status 'FAIL' -Detail "HTTP 200, unexpected JSON: $($rGood.Body)"
            }
        }
        catch {
            $allOk = $false
            Add-CheckResult -Name "$Label (valid key)" -Status 'FAIL' -Detail "HTTP 200, invalid JSON: $($rGood.Body)"
        }
    }
    else {
        $allOk = $false
        Add-CheckResult -Name "$Label (valid key)" -Status 'FAIL' -Detail "Expected HTTP 200, got $($rGood.StatusCode) $($rGood.Body) $($rGood.Error)"
    }

    return $allOk
}

# === Main scenario ===

$workDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$tempServerProc = $null
$stdoutLog = ''
$stderrLog = ''
$hasFailure = $false

Push-Location -LiteralPath $workDir
try {
    Write-Section -Title '1. Working directory and Go'
    Add-CheckResult -Name 'Working directory' -Status 'PASS' -Detail $workDir

    $goCmd = Get-Command go -ErrorAction SilentlyContinue
    if (-not $goCmd) {
        Add-CheckResult -Name 'Go toolchain' -Status 'FAIL' -Detail 'go not found in PATH. Install Go 1.22+ from https://go.dev/dl/'
        $hasFailure = $true
    }
    else {
        $goVerRes = Invoke-NativeCapture -FilePath $goCmd.Source -Arguments @('version')
        $goVerRaw = $goVerRes.Output
        if ($goVerRaw -match 'go(\d+)\.(\d+)') {
            $maj = [int]$Matches[1]
            $min = [int]$Matches[2]
            if ($maj -gt 1 -or ($maj -eq 1 -and $min -ge 22)) {
                Add-CheckResult -Name 'Go toolchain' -Status 'PASS' -Detail $goVerRaw
            }
            else {
                Add-CheckResult -Name 'Go toolchain' -Status 'WARN' -Detail "$goVerRaw (recommended Go 1.22+ for ServeMux HTTP method patterns)"
            }
        }
        else {
            Add-CheckResult -Name 'Go toolchain' -Status 'PASS' -Detail $goVerRaw
        }
    }

    $goFiles = @(Get-ChildItem -LiteralPath $workDir -Filter '*.go' -File -ErrorAction SilentlyContinue)
    if ($goFiles.Count -eq 0) {
        Add-CheckResult -Name 'Go source files' -Status 'FAIL' -Detail "No .go files found in $workDir"
        $hasFailure = $true
    }
    else {
        Add-CheckResult -Name 'Go source files' -Status 'PASS' -Detail ('Found: ' + (($goFiles | ForEach-Object { $_.Name }) -join ', '))
    }

    $goModPath = Join-Path $workDir 'go.mod'
    if (-not (Test-Path -LiteralPath $goModPath) -and $goCmd -and $goFiles.Count -gt 0) {
        Write-Host 'Creating go.mod...'
        $modRes = Invoke-NativeCapture -FilePath $goCmd.Source -Arguments @('mod', 'init', 'ldplayer-api')
        if ($modRes.ExitCode -ne 0) {
            Add-CheckResult -Name 'go.mod' -Status 'FAIL' -Detail "go mod init failed (exit $($modRes.ExitCode)): $($modRes.Output)"
            $hasFailure = $true
        }
        else {
            Add-CheckResult -Name 'go.mod' -Status 'PASS' -Detail 'Created go.mod'
        }
    }
    elseif (Test-Path -LiteralPath $goModPath) {
        Add-CheckResult -Name 'go.mod' -Status 'PASS' -Detail 'Already exists'
    }

    Write-Section -Title '2. Locating LDPlayer 14, ldconsole.exe and adb.exe'
    $candidates = @(Find-LdPlayerCandidates -ExplicitDir $LdDir)
    $resolvedLdDir = ''
    if ($candidates.Count -eq 0) {
        Add-CheckResult -Name 'LD_DIR' -Status 'FAIL' -Detail 'ldconsole.exe not found. Re-run with -LdDir "C:\path\to\LDPlayer14"'
        $hasFailure = $true
    }
    else {
        $resolvedLdDir = $candidates[0]
        if ($candidates.Count -gt 1) {
            Add-CheckResult -Name 'LD_DIR candidates' -Status 'WARN' -Detail ('Multiple found, using first: ' + ($candidates -join '; '))
        }
        Set-UserAndSessionEnv -Name 'LD_DIR' -Value $resolvedLdDir -NoPersist:$SkipPersistEnv
        $persistNote = if ($SkipPersistEnv) { ' (session only)' } else { ' (saved to User env)' }
        Add-CheckResult -Name 'LD_DIR' -Status 'PASS' -Detail "$resolvedLdDir$persistNote"
    }

    $ldConsolePath = if ($resolvedLdDir) { Join-Path $resolvedLdDir 'ldconsole.exe' } else { '' }
    $envAdb = Get-AnyEnv -Name 'ADB_EXE'
    $resolvedAdb = ''
    if ($AdbExe -and (Test-Path -LiteralPath $AdbExe)) {
        $resolvedAdb = (Resolve-Path -LiteralPath $AdbExe).Path
    }
    elseif ($envAdb -and (Test-Path -LiteralPath $envAdb)) {
        $resolvedAdb = $envAdb
    }
    elseif ($resolvedLdDir -and (Test-Path -LiteralPath (Join-Path $resolvedLdDir 'adb.exe'))) {
        $resolvedAdb = Join-Path $resolvedLdDir 'adb.exe'
    }
    else {
        $adbInPath = Get-Command adb.exe -ErrorAction SilentlyContinue
        if ($adbInPath) { $resolvedAdb = $adbInPath.Source }
    }

    if ($resolvedAdb) {
        $defaultAdb = if ($resolvedLdDir) { Join-Path $resolvedLdDir 'adb.exe' } else { '' }
        if ($AdbExe -or ($defaultAdb -and ($resolvedAdb -ne $defaultAdb))) {
            Set-UserAndSessionEnv -Name 'ADB_EXE' -Value $resolvedAdb -NoPersist:$SkipPersistEnv
            Add-CheckResult -Name 'ADB_EXE' -Status 'PASS' -Detail "$resolvedAdb (custom override active)"
        }
        else {
            [Environment]::SetEnvironmentVariable('ADB_EXE', $resolvedAdb, 'Process')
            Add-CheckResult -Name 'ADB_EXE' -Status 'PASS' -Detail $resolvedAdb
        }
    }
    else {
        Add-CheckResult -Name 'ADB_EXE' -Status 'FAIL' -Detail 'adb.exe not found. Pass -AdbExe "C:\path\to\adb.exe"'
        $hasFailure = $true
    }

    if ($ldConsolePath -and (Test-Path -LiteralPath $ldConsolePath)) {
        $list2Res = Invoke-NativeCapture -FilePath $ldConsolePath -Arguments @('list2')
        if ($list2Res.ExitCode -eq 0) {
            $preview = if ($list2Res.Output) { ($list2Res.Output -split '\r?\n')[0] } else { '<empty>' }
            Add-CheckResult -Name 'ldconsole list2' -Status 'PASS' -Detail "exit=0, sample='$preview'"
        }
        else {
            Add-CheckResult -Name 'ldconsole list2' -Status 'WARN' -Detail "exit=$($list2Res.ExitCode), output='$($list2Res.Output)'"
        }
    }

    Write-Section -Title '3. LD_API_KEY variable'
    $apiKey = Get-AnyEnv -Name 'LD_API_KEY'
    $isNewKey = $false
    if ($RegenerateApiKey -or [string]::IsNullOrWhiteSpace($apiKey)) {
        $apiKey = Get-RandomHexApiKey -ByteCount 32
        $isNewKey = $true
        Set-UserAndSessionEnv -Name 'LD_API_KEY' -Value $apiKey -NoPersist:$SkipPersistEnv
        $saveMode = if ($SkipPersistEnv) { 'session only' } else { 'saved to User env' }
        Add-CheckResult -Name 'LD_API_KEY' -Status 'PASS' -Detail "Generated new 64-char hex key ($saveMode)"
        Write-Host ''
        Write-Host 'NEW LD_API_KEY (save it to GitHub Secrets as LD_API_KEY, do not commit it to git):' -ForegroundColor Yellow
        Write-Host $apiKey -ForegroundColor White
        if (Get-Command Set-Clipboard -ErrorAction SilentlyContinue) {
            try {
                Set-Clipboard -Value $apiKey
                Write-Host '(The key was also copied to the clipboard.)' -ForegroundColor Gray
            }
            catch {
                Write-Verbose "Clipboard unavailable: $($_.Exception.Message)"
            }
        }
        Write-Host ''
    }
    else {
        Set-UserAndSessionEnv -Name 'LD_API_KEY' -Value $apiKey -NoPersist:$SkipPersistEnv
        $displayKey = if ($ShowKey) { $apiKey } else { Format-MaskedSecret -Value $apiKey }
        Add-CheckResult -Name 'LD_API_KEY' -Status 'PASS' -Detail "Loaded existing key: $displayKey"
    }

    Write-Section -Title '4. Address and port checks'
    if (-not $PSBoundParameters.ContainsKey('ListenAddr')) {
        $envAddr = Get-AnyEnv -Name 'LD_ADDR'
        if ($envAddr) { $ListenAddr = $envAddr }
    }

    $listenHost = '127.0.0.1'
    $listenPort = 18080
    if ($ListenAddr -match '^([^:]+):(\d+)$') {
        $listenHost = $Matches[1].Trim()
        $listenPort = [int]$Matches[2]
    }
    else {
        Add-CheckResult -Name 'ListenAddr format' -Status 'FAIL' -Detail "Invalid format '$ListenAddr'. Use host:port, e.g. 127.0.0.1:18080"
        $hasFailure = $true
    }

    if ($listenHost -eq 'localhost') {
        Add-CheckResult -Name 'ListenAddr loopback' -Status 'WARN' -Detail 'Using localhost may bind IPv6/IPv4 inconsistently; 127.0.0.1 is recommended'
    }

    Set-UserAndSessionEnv -Name 'LD_ADDR' -Value $ListenAddr -NoPersist:$SkipPersistEnv

    if ($goFiles.Count -gt 0) {
        $ldAddrRefs = @(Select-String -Path ($goFiles | ForEach-Object { $_.FullName }) -Pattern 'LD_ADDR' -ErrorAction SilentlyContinue)
        if ($ldAddrRefs.Count -eq 0) {
            Add-CheckResult -Name 'LD_ADDR in Go source' -Status 'WARN' -Detail "main.go does not read LD_ADDR; make sure hardcoded Addr matches $ListenAddr"
        }
        else {
            Add-CheckResult -Name 'LD_ADDR in Go source' -Status 'PASS' -Detail 'Source references LD_ADDR'
        }
    }

    $excl = Test-PortInExcludedRange -Port $listenPort
    if ($excl.Excluded) {
        Add-CheckResult -Name "Port $listenPort excluded" -Status 'FAIL' -Detail "Reserved by Windows ($($excl.Start)-$($excl.End)). Use another port like -ListenAddr 127.0.0.1:28080"
        $hasFailure = $true
    }
    else {
        Add-CheckResult -Name "Port $listenPort excluded" -Status 'PASS' -Detail 'Not in Windows excludedportrange'
    }

    $adbPort = 5555 + ($InstanceIndex * 2)
    $adbExcl = Test-PortInExcludedRange -Port $adbPort
    if ($adbExcl.Excluded) {
        Add-CheckResult -Name "ADB port $adbPort excluded" -Status 'WARN' -Detail "Reserved by Windows ($($adbExcl.Start)-$($adbExcl.End)). Restart winnat as Admin if LDPlayer ADB fails"
    }
    else {
        Add-CheckResult -Name "ADB port $adbPort excluded" -Status 'PASS' -Detail 'Not in Windows excludedportrange'
    }

    $existingServerProcs = @(Get-Process -Name 'ldplayer-api' -ErrorAction SilentlyContinue)
    $portListening = Test-TcpPortListening -HostName $listenHost -Port $listenPort
    $bindCheck = if (-not $portListening -and -not $excl.Excluded) {
        Test-TcpPortBindable -HostName $listenHost -Port $listenPort
    }
    else {
        [pscustomobject]@{ Ok = $true; ErrorCode = 0; Message = 'Already listening or excluded' }
    }

    if ($portListening -and $existingServerProcs.Count -gt 0) {
        Add-CheckResult -Name "Port $listenPort status" -Status 'WARN' -Detail "ldplayer-api.exe is already running (PID $($existingServerProcs[0].Id)); restart it if you changed env vars"
    }
    elseif ($portListening) {
        Add-CheckResult -Name "Port $listenPort status" -Status 'FAIL' -Detail "Port $listenPort is already occupied by another process"
        $hasFailure = $true
    }
    elseif (-not $bindCheck.Ok) {
        Add-CheckResult -Name "Port $listenPort bind test" -Status 'FAIL' -Detail "Error $($bindCheck.ErrorCode): $($bindCheck.Message)"
        $hasFailure = $true
    }
    else {
        Add-CheckResult -Name "Port $listenPort status" -Status 'PASS' -Detail 'Available for binding'
    }

    Write-Section -Title '5. Building ldplayer-api.exe'
    $exePath = Join-Path $workDir 'ldplayer-api.exe'
    $needsBuild = $Rebuild -or (-not (Test-Path -LiteralPath $exePath))
    if (-not $needsBuild -and (Test-Path -LiteralPath $exePath)) {
        $exeTime = (Get-Item -LiteralPath $exePath).LastWriteTimeUtc
        $newerSrc = @($goFiles | Where-Object { $_.LastWriteTimeUtc -gt $exeTime })
        if ((Test-Path -LiteralPath $goModPath) -and ((Get-Item -LiteralPath $goModPath).LastWriteTimeUtc -gt $exeTime)) {
            $needsBuild = $true
        }
        if ($newerSrc.Count -gt 0) {
            $needsBuild = $true
        }
    }

    if ($needsBuild) {
        if ($existingServerProcs.Count -gt 0) {
            Add-CheckResult -Name 'Build ldplayer-api.exe' -Status 'WARN' -Detail 'Running ldplayer-api.exe locks the binary; stop it first to rebuild'
        }
        elseif ($goCmd -and $goFiles.Count -gt 0) {
            $buildRes = Invoke-NativeCapture -FilePath $goCmd.Source -Arguments @('build', '-o', $exePath, '.')
            if ($buildRes.ExitCode -ne 0) {
                Add-CheckResult -Name 'Build ldplayer-api.exe' -Status 'FAIL' -Detail "go build failed (exit $($buildRes.ExitCode)): $($buildRes.Output)"
                $hasFailure = $true
            }
            else {
                $sizeMb = [math]::Round((Get-Item -LiteralPath $exePath).Length / 1MB, 2)
                Add-CheckResult -Name 'Build ldplayer-api.exe' -Status 'PASS' -Detail "Built successfully (${sizeMb} MB)"
            }
        }
    }
    else {
        Add-CheckResult -Name 'Build ldplayer-api.exe' -Status 'PASS' -Detail 'Up to date (use -Rebuild to force)'
    }

    Write-Section -Title "6. ADB check (instance $InstanceIndex, port $adbPort)"
    if ($resolvedAdb) {
        $adbSerial = "127.0.0.1:$adbPort"
        $connRes = Invoke-NativeCapture -FilePath $resolvedAdb -Arguments @('connect', $adbSerial)
        $devRes = Invoke-NativeCapture -FilePath $resolvedAdb -Arguments @('devices')
        $connOut = $connRes.Output
        $devOut = $devRes.Output
        if ($devOut -match "(?m)^$([regex]::Escape($adbSerial))\s+device\b") {
            Add-CheckResult -Name 'ADB connection' -Status 'PASS' -Detail "$adbSerial is online (status: device)"
        }
        elseif ($connOut -match '10061|refused') {
            Add-CheckResult -Name 'ADB connection' -Status 'WARN' -Detail "Connection refused on $adbSerial. Enable Settings -> Other settings -> ADB debugging -> Open local connection and restart instance $InstanceIndex"
        }
        else {
            $devOneLine = $devOut -replace '\r?\n', ' | '
            Add-CheckResult -Name 'ADB connection' -Status 'WARN' -Detail "connect='$connOut'; devices='$devOneLine'"
        }
    }

    Write-Section -Title '7. Authorization and API tests (local)'
    $baseUrl = "http://${listenHost}:${listenPort}"
    $canTestServer = (Test-Path -LiteralPath $exePath) -and (-not $excl.Excluded) -and $bindCheck.Ok

    if ($canTestServer -and (-not $portListening)) {
        $stdoutLog = Join-Path ([System.IO.Path]::GetTempPath()) ("ldplayer-api-out-{0}.log" -f [guid]::NewGuid().ToString('N'))
        $stderrLog = Join-Path ([System.IO.Path]::GetTempPath()) ("ldplayer-api-err-{0}.log" -f [guid]::NewGuid().ToString('N'))
        $tempServerProc = Start-Process -FilePath $exePath `
            -WorkingDirectory $workDir `
            -RedirectStandardOutput $stdoutLog `
            -RedirectStandardError $stderrLog `
            -WindowStyle Hidden `
            -PassThru

        $deadline = (Get-Date).AddSeconds(10)
        $started = $false
        while ((Get-Date) -lt $deadline) {
            if ($tempServerProc.HasExited) { break }
            if (Test-TcpPortListening -HostName $listenHost -Port $listenPort) {
                $started = $true
                break
            }
            Start-Sleep -Milliseconds 250
        }

        if (-not $started) {
            $errText = if (Test-Path -LiteralPath $stderrLog) { Get-Content -LiteralPath $stderrLog -Raw -ErrorAction SilentlyContinue } else { '' }
            $outText = if (Test-Path -LiteralPath $stdoutLog) { Get-Content -LiteralPath $stdoutLog -Raw -ErrorAction SilentlyContinue } else { '' }
            Add-CheckResult -Name 'Server start' -Status 'FAIL' -Detail ("Failed to listen on $baseUrl. $errText $outText").Trim()
            $hasFailure = $true
            $canTestServer = $false
        }
        else {
            Add-CheckResult -Name 'Server start' -Status 'PASS' -Detail "Started temporarily (PID $($tempServerProc.Id)) on $baseUrl"
        }
    }
    elseif ($portListening -and $existingServerProcs.Count -gt 0) {
        $canTestServer = $true
    }
    else {
        $canTestServer = $false
        Add-CheckResult -Name 'Local API tests' -Status 'SKIP' -Detail 'Skipped due to earlier failure'
    }

    if ($canTestServer) {
        $authOk = Invoke-AuthTests -BaseUrl $baseUrl -ApiKey $apiKey -Label 'Local auth'
        if (-not $authOk) { $hasFailure = $true }

        if ($TestOpenUrl) {
            $rUrl = Invoke-ApiRequest -Method 'POST' `
                -Url "$baseUrl/instances/$InstanceIndex/open-url" `
                -Headers @{ 'X-Api-Key' = $apiKey } `
                -JsonBody '{"url":"https://example.com"}' `
                -TimeoutSec 30
            if ($rUrl.StatusCode -eq 200) {
                Add-CheckResult -Name 'POST open-url' -Status 'PASS' -Detail "HTTP 200: $($rUrl.Body.Trim())"
            }
            else {
                $hasFailure = $true
                Add-CheckResult -Name 'POST open-url' -Status 'FAIL' -Detail "HTTP $($rUrl.StatusCode): $($rUrl.Body) $($rUrl.Error)"
            }
        }

        if ($TestApkPath) {
            if (-not (Test-Path -LiteralPath $TestApkPath)) {
                Add-CheckResult -Name 'POST apk' -Status 'FAIL' -Detail "File not found: $TestApkPath"
                $hasFailure = $true
            }
            else {
                $curlCmd = Get-Command curl.exe -ErrorAction SilentlyContinue
                if (-not $curlCmd) {
                    Add-CheckResult -Name 'POST apk' -Status 'SKIP' -Detail 'curl.exe not found'
                }
                else {
                    $apkRes = Invoke-NativeCapture -FilePath $curlCmd.Source -Arguments @(
                        '-sS', '-w', "`n%{http_code}", '-X', 'POST',
                        '-H', "X-Api-Key: $apiKey",
                        '-F', "file=@$TestApkPath",
                        "$baseUrl/instances/$InstanceIndex/apk"
                    )
                    $apkLines = @($apkRes.Output -split '\r?\n')
                    $apkCode = $apkLines[-1]
                    $apkBody = if ($apkLines.Count -gt 1) { ($apkLines[0..($apkLines.Count - 2)] -join ' ') } else { '' }
                    if ($apkRes.ExitCode -eq 0 -and $apkCode -eq '200') {
                        Add-CheckResult -Name 'POST apk' -Status 'PASS' -Detail "HTTP 200: $apkBody"
                    }
                    else {
                        $hasFailure = $true
                        if ($apkRes.ExitCode -ne 0) {
                            Add-CheckResult -Name 'POST apk' -Status 'FAIL' -Detail "curl exited with code $($apkRes.ExitCode) (HTTP ${apkCode}): $($apkRes.Output)"
                        }
                        else {
                            Add-CheckResult -Name 'POST apk' -Status 'FAIL' -Detail "HTTP ${apkCode}: $apkBody"
                        }
                    }
                }
            }
        }
    }    

    Write-Section -Title 'Summary'
    $script:Summary | Format-Table -AutoSize | Out-Host

    if ($tempServerProc -and $KeepRunning) {
        Write-Host "Server left running (PID $($tempServerProc.Id)) on $baseUrl" -ForegroundColor Green
        Write-Host "Logs: stdout=$stdoutLog | stderr=$stderrLog" -ForegroundColor Gray
    }
    elseif ($isNewKey) {
        Write-Host 'Reminder: add the new LD_API_KEY to GitHub Secrets and restart any already open terminals.' -ForegroundColor Yellow
    }
}
finally {
    if ($tempServerProc -and (-not $KeepRunning)) {
        try {
            if (-not $tempServerProc.HasExited) {
                Stop-Process -Id $tempServerProc.Id -Force -ErrorAction SilentlyContinue
            }
        }
        catch {
            Write-Verbose "Failed to stop temporary server: $($_.Exception.Message)"
        }
        if ($stdoutLog -and (Test-Path -LiteralPath $stdoutLog) -and (-not $hasFailure)) {
            Remove-Item -LiteralPath $stdoutLog -Force -ErrorAction SilentlyContinue
        }
        if ($stderrLog -and (Test-Path -LiteralPath $stderrLog) -and (-not $hasFailure)) {
            Remove-Item -LiteralPath $stderrLog -Force -ErrorAction SilentlyContinue
        }
    }
    Pop-Location
}

if ($hasFailure) {
    exit 1
}