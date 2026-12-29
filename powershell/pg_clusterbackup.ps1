<#
.SYNOPSIS
    pg_clusterbackup 1.9.1 (PowerShell port)

.DESCRIPTION
    Backs up every database of every running PostgreSQL instance on the host into separate
    files. Don't edit the defaults here -- create an ini file instead.
    Full behavior contract: see SPEC.md ("Cluster / instance discovery", strategy 3).
    Changes: see CHANGELOG.md.

    Windows has no pg_lsclusters equivalent. Every PostgreSQL install (EDB installer,
    Chocolatey, etc.) registers itself as its own named Windows service running pg_ctl.exe,
    one per version/instance -- so this discovers instances via Win32_Service, not a port
    scanner and not a blind directory scan (see SPEC.md for why).

    Note: PowerShell parameter names/aliases are case-insensitive, so this can't reuse -D
    (backup dir) and -d (debug level) as distinct flags like the PHP/Bash ports do. -D still
    works here (alias for -BackupDir); debug level moved to -DebugLevel / alias -dl.

    This file is saved as UTF-8 with BOM: Windows PowerShell 5.1 would misread it otherwise.

.EXAMPLE
    ./pg_clusterbackup.ps1 -IniWrite
    ./pg_clusterbackup.ps1 -D C:\Backup\PostgreSQL -Email mail@to.me
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Alias('i')][string]$IniFile,
    [Alias('h')][string]$Hostname,
    [Alias('D')][string]$BackupDir,
    [Alias('T')][string]$TempDir,
    [Alias('L')][string]$LogDir,
    [Alias('F')][string]$Format,
    [Alias('dl')][string]$DebugLevel,
    [Alias('n')][string]$MaxKeep,
    [Alias('j')][string]$Jobs,
    [Alias('C', 'cj')][string]$ParallelClusters,
    [Alias('Z')][string]$Compression,
    [Alias('WhatIf')][switch]$DryRun,
    [string]$ExcludeDatabases,
    [string]$IncludeDatabases,
    [string]$PingUrl,
    [string]$Email,
    [string]$InternalJob,
    [switch]$Help,
    [switch]$IniWrite,
    [switch]$IniShow
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Version = '1.9.1'

$DEBUG_LOG     = 1
$DEBUG_TERSE   = 2
$DEBUG_VERBOSE = 3

$Settings = [ordered]@{
    hostname          = $env:COMPUTERNAME
    backupdir         = 'C:\Backup\PostgreSQL'
    tempdir           = $env:TEMP
    logdir            = ''
    email             = ''
    smtp_server       = ''
    maxkeep           = '7'
    format            = 'c'
    debug_level       = '1'
    parallel_jobs     = '1'
    parallel_clusters = '1'
    compression       = ''
    exclude_databases = ''
    include_databases = ''
    ping_url          = ''
    min_free_space_gb = '0'
    dry_run           = '0'
}

# parameter => setting
$ParameterSettings = @{
    Hostname = 'hostname'; BackupDir = 'backupdir'; TempDir = 'tempdir'; LogDir = 'logdir'; Email = 'email'
    MaxKeep = 'maxkeep'; Format = 'format'; DebugLevel = 'debug_level'; Jobs = 'parallel_jobs'
    ParallelClusters = 'parallel_clusters'; Compression = 'compression'; PingUrl = 'ping_url'
    ExcludeDatabases = 'exclude_databases'; IncludeDatabases = 'include_databases'
}

$script:PgDataGlobs = @()
$script:LogLines    = New-Object System.Collections.Generic.List[string]
$script:LockStream  = $null
$script:LogFile     = $null
$script:WorkerLog   = $null   # set inside a background process that backs up one cluster (-C)
$script:RunDir      = $null   # private scratch directory of this run (output of child processes)

# ---------- ini file ----------

function Import-Ini {
    param([string]$Path)
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -notmatch '^\s*([A-Za-z0-9_]+)(\[\])?\s*=\s*(.*?)\s*$') { continue }
        $key = $Matches[1]; $value = $Matches[3]
        # Quotes are optional, a comment starting with ; may follow.
        $value = if ($value -match '^"([^"]*)"\s*(;.*)?$') { $Matches[1] } else { ($value -replace ';.*$').TrimEnd() }
        if ($key -eq 'pgdata_globs') { $script:PgDataGlobs += $value }
        else { $Settings[$key] = $value }
    }
}

function Format-Ini {
    foreach ($key in $Settings.Keys) {
        if ($key -ne 'dry_run') { '{0,-20} = "{1}"' -f $key, $Settings[$key] }
    }
    foreach ($glob in $script:PgDataGlobs) { '{0,-20} = "{1}"' -f 'pgdata_globs[]', $glob }
}

# Returns a message for the first invalid setting, if there is one.
function Get-InvalidSetting {
    foreach ($key in 'maxkeep', 'parallel_jobs', 'parallel_clusters') {
        if ($Settings[$key] -notmatch '^[1-9][0-9]{0,8}$') { return "$key must be a number from 1: $($Settings[$key])" }
    }
    foreach ($key in 'debug_level', 'min_free_space_gb') {
        if ($Settings[$key] -notmatch '^(0|[1-9][0-9]{0,8})$') { return "$key must be a number from 0: $($Settings[$key])" }
    }
    foreach ($key in 'backupdir', 'tempdir', 'logdir') {
        if ($Settings[$key] -notmatch '^([A-Za-z]:[\\/]|\\\\)') { return "$key must be an absolute path: $($Settings[$key])" }
    }
    if ($Settings['dry_run'] -notin '0', '1') { return "dry_run must be 0 or 1: $($Settings['dry_run'])" }
    if ($Settings['format'] -cnotmatch '^[ctp]$') { return "format must be c, t or p: $($Settings['format'])" }
}

# ---------- logging / lock / helpers ----------

function Test-DryRun { $Settings['dry_run'] -eq '1' }

# Write-Host, not Write-Output: output would become part of the return value of the calling function.
function Add-LogLine {
    param([string]$Line)
    $script:LogLines.Add($Line)
    if ($script:WorkerLog) {
        # The main process adds these lines to the log, so two workers never write to it at the same time.
        Add-Content -LiteralPath $script:WorkerLog -Value $Line -Encoding UTF8
        return
    }
    Write-Host $Line
    if ($script:LogFile -and -not (Test-DryRun)) {
        # A locked or full log file must stop neither the backup nor the failure report.
        try { Add-Content -LiteralPath $script:LogFile -Value $Line -Encoding UTF8 }
        catch { Write-Host "Cannot write to the log file: $($_.Exception.Message)" }
    }
}

function Write-Log {
    param([string]$Text, [int]$Level = 0, [string]$Cluster = '')
    if ([int]$Settings['debug_level'] -lt $Level) { return }
    $prefix = if (Test-DryRun) { '[DRY-RUN] ' } else { '' }
    if ($Cluster) { $prefix += "[$Cluster] " }
    Add-LogLine ('{0} {1}{2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $prefix, $Text)
}

function New-BackupDir {
    param([string]$Path)
    if (-not (Test-DryRun)) { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
}

function Send-PingWebhook {
    param([string]$Endpoint = '', [string]$Message = '')
    if (-not $Settings['ping_url'] -or (Test-DryRun)) { return }
    $request = @{ Uri = $Settings['ping_url'].TrimEnd('/'); Method = 'Get'; TimeoutSec = 10; UseBasicParsing = $true }
    if ($Endpoint) { $request.Uri += "/$Endpoint" }
    if ($Message) { $request += @{ Body = $Message; ContentType = 'text/plain; charset=utf-8' }; $request.Method = 'Post' }
    try { Invoke-RestMethod @request | Out-Null }
    catch { Write-Log "Ping $(if ($Endpoint) { $Endpoint } else { 'success' }) failed: $($_.Exception.Message)" }
}

function Format-Bytes {
    param([double]$Bytes)
    $units = 'B', 'KB', 'MB', 'GB', 'TB'
    for ($i = 0; $Bytes -ge 1024 -and $i -lt 4; $i++) { $Bytes /= 1024 }
    return [string]::Format([cultureinfo]::InvariantCulture, '{0:F2} {1}', $Bytes, $units[$i])
}

function Test-DiskSpace {
    $minGb = [int]$Settings['min_free_space_gb']
    if ($minGb -eq 0) { return }
    foreach ($key in 'backupdir', 'tempdir') {
        $root = [System.IO.Path]::GetPathRoot($Settings[$key])
        if ($root.StartsWith('\\')) {
            Write-Log "Free disk space on $key ($root) is not checked: network path"
            continue
        }
        $free = ([System.IO.DriveInfo]$root).AvailableFreeSpace
        Write-Log "Checking free disk space on $key ($root): $(Format-Bytes $free)" $DEBUG_VERBOSE
        if ($free -lt $minGb * 1GB) {
            throw "Insufficient disk space on $key ($root): $(Format-Bytes $free) free, required: $minGb GB"
        }
    }
}

function Send-BackupMail {
    param([string]$Status)
    if (Test-DryRun) { $Status = '🟡 DRY-RUN' }
    if (-not $Settings['email'] -or $script:LogLines.Count -eq 0) { return }
    if (-not $Settings['smtp_server']) {
        Write-Log 'Mail not sent: no smtp_server configured (Windows has no local MTA)' $DEBUG_LOG
        return
    }
    try {
        Send-MailMessage -To $Settings['email'] -From "root@$($Settings['hostname'])" `
            -Subject "$Status $($Settings['hostname']) PG Backup Log" -Body ($script:LogLines -join "`r`n") `
            -SmtpServer $Settings['smtp_server'] -Encoding ([System.Text.Encoding]::UTF8) -WarningAction SilentlyContinue
    }
    catch { Write-Log "Mail could not be sent: $($_.Exception.Message)" }
}

# Moves a dump to its final place. Across drives this is a copy: under its own name first, so that a full
# disk cannot destroy a good dump of the same day.
function Move-Dump {
    param([string]$From, [string]$To)
    try {
        Move-Item -LiteralPath $From -Destination "$To.part" -Force
        Move-Item -LiteralPath "$To.part" -Destination $To -Force
    }
    catch {
        $reason = $_.Exception.Message
        Remove-Item -LiteralPath "$To.part" -Force -ErrorAction SilentlyContinue
        throw "Failed to move $From to ${To}: $reason"
    }
}

function Enter-Lock {
    if (Test-DryRun) { return }
    $lockPath = Join-Path $Settings['tempdir'] 'pg_clusterbackup.lock'
    try { $script:LockStream = [System.IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw "Another backup run seems to be in progress (lock: $lockPath)" }
}

# ---------- processes ----------

# Quotes one argument the way Windows programs parse their command line. Start-Process joins an
# argument list with spaces without quoting anything.
function ConvertTo-Argument {
    param([string]$Value)
    '"' + (($Value -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

# Starts a program in the background, its output goes to files.
function Start-Tool {
    param([string]$FilePath, [string[]]$Arguments)
    $output = Join-Path $script:RunDir ([Guid]::NewGuid().ToString('N'))
    $process = Start-Process -FilePath $FilePath -ArgumentList (($Arguments | ForEach-Object { ConvertTo-Argument $_ }) -join ' ') `
        -PassThru -WindowStyle Hidden -RedirectStandardOutput "$output.out" -RedirectStandardError "$output.err"
    # Without a cached handle, Windows PowerShell 5.1 reports an empty ExitCode.
    $null = $process.Handle
    return [PSCustomObject]@{ Process = $process; Output = $output }
}

# Logs the messages of an ended program and returns its exit code.
function Complete-Tool {
    param($Tool, [string]$Cluster)
    $Tool.Process.WaitForExit()
    $ansi = [System.Text.Encoding]::GetEncoding([cultureinfo]::CurrentCulture.TextInfo.ANSICodePage)
    foreach ($line in [System.IO.File]::ReadAllLines("$($Tool.Output).err", $ansi)) {
        if ($line.Trim()) { Write-Log $line 0 $Cluster }
    }
    return $Tool.Process.ExitCode
}

# Works through $Queue with at most $Max processes at a time. $Start gets an item and returns the result of
# Start-Tool, $Finish gets item and tool right after the process has ended and throws if the item has
# failed. After the first failure no new process is started, the running ones may finish.
function Invoke-Pool {
    param([object[]]$Queue, [int]$Max, [scriptblock]$Start, [scriptblock]$Finish)
    $next = 0
    $running = @()
    $failure = $null
    while (($next -lt $Queue.Count -and -not $failure) -or $running.Count -gt 0) {
        while ($next -lt $Queue.Count -and -not $failure -and $running.Count -lt $Max) {
            $item = $Queue[$next++]
            try { $running += [PSCustomObject]@{ Item = $item; Tool = (& $Start $item) } }
            catch { $failure = $_ }
        }
        foreach ($job in @($running | Where-Object { $_.Tool.Process.HasExited })) {
            $running = @($running | Where-Object { $_ -ne $job })
            try { & $Finish $job.Item $job.Tool }
            catch { if (-not $failure) { $failure = $_ } }
        }
        if ($running.Count -gt 0) { Start-Sleep -Milliseconds 100 }
    }
    if ($failure) { throw $failure }
}

# ---------- cluster / instance discovery ----------

function Get-PgInstanceDetails {
    param([string]$DataDir, [string]$Cluster, [bool]$Running, [string]$BinDir)
    $port = $null
    if ($Running) { $port = @(Get-Content -LiteralPath (Join-Path $DataDir 'postmaster.pid'))[3].Trim() }
    return [PSCustomObject]@{
        Version = (Get-Content -LiteralPath (Join-Path $DataDir 'PG_VERSION') -Raw).Trim()
        Cluster = $Cluster
        Running = $Running
        Port    = $port
        BinDir  = $BinDir
    }
}

function Get-PgInstancesFromServices {
    foreach ($service in Get-CimInstance Win32_Service | Where-Object { $_.PathName -match 'pg_ctl\.exe' }) {
        if ($service.PathName -notmatch '-D\s+(?:"([^"]+)"|(\S+))') { continue }
        $dataDir = if ($Matches.ContainsKey(1)) { $Matches[1] } else { $Matches[2] }
        $binDir = if ($service.PathName -match '^\s*"?([^"]+)\\pg_ctl\.exe') { $Matches[1] } else { '' }
        $running = $service.State -eq 'Running'
        try { Get-PgInstanceDetails -DataDir $dataDir -Cluster $service.Name -Running $running -BinDir $binDir }
        catch {
            # A running server that would silently be left out is worse than a failed run.
            if ($running) { throw "Cannot read the data directory of service $($service.Name): $($_.Exception.Message)" }
            Write-Log "Cluster: $($service.Name) not running!" $DEBUG_LOG
        }
    }
}

function Get-PgInstancesFromScan {
    foreach ($dir in $script:PgDataGlobs | ForEach-Object { Resolve-Path -Path $_ -ErrorAction SilentlyContinue }) {
        if (-not (Test-Path -LiteralPath (Join-Path $dir.Path 'PG_VERSION'))) { continue }
        $running = Test-Path -LiteralPath (Join-Path $dir.Path 'postmaster.pid')
        Get-PgInstanceDetails -DataDir $dir.Path -Cluster 'main' -Running $running -BinDir (Join-Path (Split-Path -Parent $dir.Path) 'bin')
    }
}

# Path of a PostgreSQL program: next to the server, in the default installation, or on the search path.
function Get-PgProgram {
    param($Instance, [string]$Name)
    foreach ($binDir in $Instance.BinDir, "$env:ProgramFiles\PostgreSQL\$($Instance.Version)\bin") {
        if ($binDir -and (Test-Path -LiteralPath "$binDir\$Name.exe")) { return "$binDir\$Name.exe" }
    }
    return $Name
}

# ---------- backup ----------

# Removes generations beyond the newest -MaxKeep complete ones. globals.sql is written last, so it marks a
# complete generation; what failed runs left behind must not push good backups out.
function Remove-ClusterOldBackups {
    param([string]$PgVersion, [string]$Cluster, [string]$Date)
    $complete = 0
    # In a dry run the generation of today is only planned.
    if ((Test-DryRun) -and -not (Test-Path -LiteralPath (Join-Path $Settings['backupdir'] "$Date\$PgVersion\$Cluster\globals.sql"))) { $complete = 1 }
    $dates = Get-ChildItem -LiteralPath $Settings['backupdir'] -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^[0-9]{8}$' } | Sort-Object Name -Descending
    foreach ($dateDir in $dates) {
        $dir = Join-Path $dateDir.FullName "$PgVersion\$Cluster"
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        if ($complete -lt [int]$Settings['maxkeep']) {
            if (Test-Path -LiteralPath (Join-Path $dir 'globals.sql')) { $complete++ }
        }
        elseif (Test-DryRun) {
            Write-Log "would remove old backup directory $dir" $DEBUG_TERSE $Cluster
        }
        else {
            Write-Log "removing $dir" $DEBUG_TERSE $Cluster
            # The new backup is complete, so this does not fail the run.
            try { Remove-Item -LiteralPath $dir -Recurse -Force }
            catch { Write-Log "Cannot remove old backup directory ${dir}: $($_.Exception.Message)" 0 $Cluster }
            # Version and date directory; Delete() refuses if they are not empty.
            try { foreach ($parent in (Split-Path -Parent $dir), $dateDir.FullName) { [System.IO.Directory]::Delete($parent) } }
            catch { $null = $_ }
        }
    }
}

function Test-AnyPattern {
    param([string]$Name, [string]$Patterns)
    foreach ($pattern in $Patterns -split ',') {
        if ($pattern.Trim() -and $Name -clike $pattern.Trim()) { return $true }
    }
    return $false
}

function Test-Selected {
    param([string]$Database, [string]$Cluster)
    if ($Settings['include_databases'].Trim(', ') -and -not (Test-AnyPattern $Database $Settings['include_databases'])) {
        Write-Log "Skipping database $Database (not matching include_databases)" $DEBUG_VERBOSE $Cluster
        return $false
    }
    if (Test-AnyPattern $Database $Settings['exclude_databases']) {
        Write-Log "Skipping database $Database (matching exclude_databases)" $DEBUG_LOG $Cluster
        return $false
    }
    return $true
}

function Get-Databases {
    param($Instance, [string[]]$Connect)
    $cName = $Instance.Cluster
    # The size comes first because a database name may contain any character. Control characters become a
    # slash, which is refused below: one line per database, and no name can hide behind a line break.
    $sql = "SELECT pg_database_size(datname) || '|' || regexp_replace(datname, '[[:cntrl:]]', '/', 'g') FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres' ORDER BY datname"
    $psql = Start-Tool (Get-PgProgram $Instance 'psql') (@('-X') + $Connect + @('-d', 'postgres', '-A', '-t', '-c', $sql))
    if ((Complete-Tool $psql $cName) -ne 0) { throw "Error listing databases for cluster $cName" }

    $databases = @(foreach ($line in [System.IO.File]::ReadAllLines("$($psql.Output).out")) {
        $size, $name = $line -split '\|', 2
        if ($name -and (Test-Selected $name $cName)) { [PSCustomObject]@{ Name = $name; RawSize = [int64]$size } }
    })
    foreach ($db in $databases) {
        if ($db.Name.IndexOfAny([System.IO.Path]::GetInvalidFileNameChars()) -ge 0) {
            throw "Database name `"$($db.Name)`" in cluster $cName cannot be used as a file name, add it to exclude_databases"
        }
    }
    # Windows file names ignore case: the second dump would replace the first one.
    foreach ($group in $databases | Group-Object Name | Where-Object { $_.Count -gt 1 }) {
        throw "Database names in cluster $cName differ only in case: $($group.Group.Name -join ', ')"
    }
    return $databases
}

function Backup-Cluster {
    param($Instance, [string]$Date)
    $cName       = $Instance.Cluster
    $path        = Join-Path $Settings['backupdir'] "$Date\$($Instance.Version)\$cName"
    $clusterTemp = Join-Path $Settings['tempdir'] "$($Instance.Version)_$cName"
    $connect     = '-h', 'localhost', '-p', $Instance.Port, '-U', 'postgres', '-w'
    $start       = [DateTime]::UtcNow

    Write-Log "Starting backup Cluster: $cName" 0 $cName
    $databases = @(Get-Databases $Instance $connect)
    if ($databases.Count -eq 0) { Write-Log 'No databases for backup!' 0 $cName }

    if (Test-DryRun) {
        foreach ($db in $databases) {
            Write-Log "would backup Database: $($db.Name) (raw size: $(Format-Bytes $db.RawSize)) to $(Join-Path $path "$($db.Name).cus")" 0 $cName
        }
        Write-Log "would dump globals to $(Join-Path $path 'globals.sql')" $DEBUG_LOG $cName
        Write-Log "would write $(Join-Path $path 'manifest.json')" $DEBUG_LOG $cName
    }
    else {
        New-BackupDir $path
        # What an aborted run left behind is removed first.
        if (Test-Path -LiteralPath $clusterTemp) { Remove-Item -LiteralPath $clusterTemp -Recurse -Force }
        New-BackupDir $clusterTemp
        try {
            $manifestDatabases = Backup-Databases $databases $Instance $connect $path $clusterTemp

            Write-Log 'Starting backup globals' $DEBUG_LOG $cName
            $globals = Join-Path $clusterTemp 'globals.sql'
            $dumpall = Start-Tool (Get-PgProgram $Instance 'pg_dumpall') ($connect + @('-g', '-f', $globals))
            if ((Complete-Tool $dumpall $cName) -ne 0) { throw "Error dumping globals for cluster $cName" }
            Move-Dump $globals (Join-Path $path 'globals.sql')
        }
        finally { Remove-Item -LiteralPath $clusterTemp -Recurse -Force -ErrorAction SilentlyContinue }

        $end = [DateTime]::UtcNow
        $manifest = [ordered]@{
            version          = $Version
            cluster          = $cName
            pg_version       = $Instance.Version
            date             = $Date
            hostname         = $Settings['hostname']
            start_time       = $start.ToString('yyyy-MM-ddTHH:mm:ssZ')
            end_time         = $end.ToString('yyyy-MM-ddTHH:mm:ssZ')
            duration_seconds = [int]($end - $start).TotalSeconds
            status           = 'ok'
            databases        = $manifestDatabases
            globals          = [ordered]@{ file = 'globals.sql'; size_bytes = (Get-Item -LiteralPath (Join-Path $path 'globals.sql')).Length }
        }
        # WriteAllText writes UTF-8 without BOM in every PowerShell version.
        [System.IO.File]::WriteAllText((Join-Path $path 'manifest.json'), ($manifest | ConvertTo-Json -Depth 5))
    }

    Remove-ClusterOldBackups $Instance.Version $cName $Date
}

# Dumps the databases of one cluster, up to -Jobs at the same time. Returns their manifest entries.
function Backup-Databases {
    param([object[]]$Databases, $Instance, [string[]]$Connect, [string]$Path, [string]$ClusterTemp)
    $cName    = $Instance.Cluster
    $pgDump   = Get-PgProgram $Instance 'pg_dump'
    $manifest = [ordered]@{}
    $compress = @()
    if ($Settings['compression'] -match '^[0-9]+$') { $compress = '-Z', $Settings['compression'] }
    elseif ($Settings['compression']) { $compress = , "--compress=$($Settings['compression'])" }

    Invoke-Pool -Queue $Databases -Max $Settings['parallel_jobs'] -Start {
        param($db)
        Write-Log "Starting backup Database: $($db.Name) (raw size: $(Format-Bytes $db.RawSize))" 0 $cName
        # pg_dump reads its arguments in the ANSI code page, where a name like "müller" does not match. A
        # service file passes the name as UTF-8, and one like "-x" or "host=..." stays a name.
        $db | Add-Member TempFile (Join-Path $ClusterTemp ([Guid]::NewGuid().ToString('N')))
        [System.IO.File]::WriteAllText("$($db.TempFile).conf", "[db]`ndbname=$($db.Name)`n")
        $env:PGSERVICEFILE = "$($db.TempFile).conf"
        Start-Tool $pgDump (@('-c') + $Connect + $compress + @('-F', $Settings['format'], '-f', $db.TempFile, '-d', 'service=db'))
    } -Finish {
        param($db, $tool)
        if ((Complete-Tool $tool $cName) -ne 0) { throw "Error dumping database $($db.Name)" }
        $file = "$($db.Name).cus"
        Move-Dump $db.TempFile (Join-Path $Path $file)
        $manifest[$db.Name] = [ordered]@{
            raw_size_bytes    = $db.RawSize
            backup_file       = $file
            backup_size_bytes = (Get-Item -LiteralPath (Join-Path $Path $file)).Length
            status            = 'ok'
        }
    }
    return $manifest
}

function Invoke-BackupAll {
    New-BackupDir $Settings['tempdir']
    Enter-Lock
    Send-PingWebhook -Endpoint 'start'
    if (Test-DryRun) { Write-Log 'Running in DRY-RUN mode — no actual dumps or deletions will be performed.' }
    Test-DiskSpace

    $instances = @(Get-PgInstancesFromServices)
    if ($instances.Count -eq 0) { $instances = @(Get-PgInstancesFromScan) }
    foreach ($instance in $instances | Where-Object { -not $_.Running }) { Write-Log "Cluster: $($instance.Cluster) not running!" $DEBUG_LOG }
    # Two globs may find the same data directory. Two different clusters would be written to the same place.
    $instances = @($instances | Where-Object { $_.Running } | Sort-Object Version, Cluster, Port -Unique)
    foreach ($group in $instances | Group-Object Version, Cluster | Where-Object { $_.Count -gt 1 }) {
        throw "Two running clusters are named $($group.Name) (ports $($group.Group.Port -join ', ')), exclude one with pgdata_globs"
    }
    if ($instances.Count -eq 0) { throw 'No running cluster found' }

    $date = Get-Date -Format 'yyyyMMdd'
    if ($Settings['parallel_clusters'] -eq '1' -or $instances.Count -le 1 -or (Test-DryRun)) {
        foreach ($instance in $instances) { Backup-Cluster $instance $date }
    }
    else {
        $shell = (Get-Process -Id $PID).Path
        Invoke-Pool -Queue $instances -Max $Settings['parallel_clusters'] -Start {
            param($instance)
            $job = Join-Path $script:RunDir "$($instance.Version)_$($instance.Cluster)"
            [System.IO.File]::WriteAllText("$job.json", (@{ Settings = $Settings; Instance = $instance; Date = $date } | ConvertTo-Json -Depth 5))
            Start-Tool $shell @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-InternalJob', $job)
        } -Finish {
            param($instance, $tool)
            $log = Join-Path $script:RunDir "$($instance.Version)_$($instance.Cluster).log"
            if (Test-Path -LiteralPath $log) { foreach ($line in [System.IO.File]::ReadAllLines($log)) { Add-LogLine $line } }
            if ((Complete-Tool $tool $instance.Cluster) -ne 0) { throw "Error backing up cluster $($instance.Version)_$($instance.Cluster)" }
        }
    }

    Send-PingWebhook
    Send-BackupMail '🟢 OK'
}

# Background process that backs up one cluster (-C); $Job is the path of its job file without extension.
function Invoke-Worker {
    param([string]$Job)
    $script:WorkerLog = "$Job.log"
    $data = [System.IO.File]::ReadAllText("$Job.json") | ConvertFrom-Json
    foreach ($property in $data.Settings.PSObject.Properties) { $Settings[$property.Name] = $property.Value }
    Backup-Cluster $data.Instance $data.Date
}

# ---------- usage ----------

function Show-Usage {
    @"
pg_clusterbackup $Version (PowerShell)
----------------------------------------------------------------------------------------------
Backup all PostgreSQL databases from all running instances.

Author: Frank Glück (https://dozent.net)
Create pg_clusterbackup.ini with settings to override defaults
You can combine -IniWrite with other options to generate an ini file with those values

-Help                       shows this page
-IniWrite                   write ini file with current settings [$IniFile]
-IniShow                    shows ini file with current settings
-Email                      recipient for log
-ExcludeDatabases           comma-separated glob patterns of databases to exclude
-IncludeDatabases           comma-separated glob patterns of databases to include
-PingUrl                    healthcheck ping URL (start/fail/ok)
-Compression (-Z)           compression spec/level for pg_dump (e.g. 6 or zstd:3)
-DryRun (-WhatIf)           simulate run without dumping or deleting files

-i / -IniFile               path and filename for ini file
-h / -Hostname              hostname (default is system hostname)
-DebugLevel (-dl)           debug level 0=basic, 1=log (default), 2=terse, 3=verbose

Folders
-D / -BackupDir             backup dir
-T / -TempDir               temp dir     [$($Settings['tempdir'])]
-L / -LogDir                log dir      [$($Settings['logdir'])] (default: backup dir)

Backup settings
-F / -Format                dump format (c|t|p)
-n / -MaxKeep               max number of backup generations to keep
-j / -Jobs                  max concurrent pg_dump processes per cluster (default 1)
-C / -ParallelClusters (-cj) max concurrent cluster backups (default 1)

Windows notes:
- There's no sudo-to-postgres equivalent: configure pg_hba.conf (or a password/.pgpass) so this
  user can connect as the postgres role via localhost.
- Mail requires an 'smtp_server' setting in the ini file (Windows has no local MTA).
- -D and -d can't both exist as PowerShell aliases (case-insensitive), so debug level is
  -DebugLevel / -dl here instead of PHP/Bash's -d. See SPEC.md.
"@
}

# ---------- entry point ----------

# Defaults, then the ini file, then the command line.
$iniGiven = $PSBoundParameters.ContainsKey('IniFile')
if (-not $iniGiven) { $IniFile = Join-Path $PSScriptRoot 'pg_clusterbackup.ini' }
if (Test-Path -LiteralPath $IniFile) { Import-Ini $IniFile }
elseif ($iniGiven -and -not $IniWrite) { throw "ini file not found: $IniFile" }
foreach ($name in $ParameterSettings.Keys) {
    if ($PSBoundParameters.ContainsKey($name)) { $Settings[$ParameterSettings[$name]] = $PSBoundParameters[$name] }
}
if ($DryRun) { $Settings['dry_run'] = '1' }
if (-not $Settings['logdir']) { $Settings['logdir'] = $Settings['backupdir'] }
if ($script:PgDataGlobs.Count -eq 0) { $script:PgDataGlobs = @('C:\Program Files\PostgreSQL\*\data') }

if ($Help) { Show-Usage; exit 0 }
if ($IniShow) { Format-Ini; exit 0 }
$invalid = Get-InvalidSetting
if ($IniWrite) {
    if ($invalid) { throw $invalid }
    # With BOM, so that both PowerShell versions read umlauts the same way.
    $target = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($IniFile)
    [System.IO.File]::WriteAllLines($target, [string[]](Format-Ini), (New-Object System.Text.UTF8Encoding $true))
    "ini file written to $IniFile"
    exit 0
}

$exitCode = 0
try {
    if ($invalid -and -not $InternalJob) {
        $Settings['debug_level'] = '1'
        throw "Invalid setting: $invalid"
    }
    $script:RunDir = (New-Item -ItemType Directory (Join-Path ([System.IO.Path]::GetTempPath()) "pg_clusterbackup-$([Guid]::NewGuid().ToString('N'))")).FullName
    $env:PGCLIENTENCODING = 'UTF8'
    if ($InternalJob) { Invoke-Worker $InternalJob }
    else {
        New-BackupDir $Settings['logdir']
        $script:LogFile = Join-Path $Settings['logdir'] 'pg_backupcluster.log'
        Invoke-BackupAll
    }
}
catch {
    $exitCode = 1
    Write-Log "FATAL: $($_.Exception.Message)"
    # The main process reports for its workers: one mail, one ping.
    if (-not $InternalJob) {
        Send-PingWebhook -Endpoint 'fail' -Message $_.Exception.Message
        Send-BackupMail '🟥 failed'
    }
}
finally {
    if ($script:LockStream) { $script:LockStream.Dispose() }
    if ($script:RunDir) { Remove-Item -LiteralPath $script:RunDir -Recurse -Force -ErrorAction SilentlyContinue }
}
exit $exitCode
