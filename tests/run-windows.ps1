<#
.SYNOPSIS
    Test cases for the PowerShell port, run against two throw-away PostgreSQL clusters.

.DESCRIPTION
    Creates the clusters with initdb in a new directory below the temp directory, simulates their
    Windows services (Get-CimInstance is replaced inside the test process only) and removes everything
    afterwards. PostgreSQL services installed on this machine are not touched or read.

.EXAMPLE
    ./run-windows.ps1                              # PowerShell 7 and Windows PowerShell 5.1
    ./run-windows.ps1 -Shells powershell.exe       # one of them
#>
[CmdletBinding()]
param(
    [string[]]$Shells = @('pwsh.exe', 'powershell.exe'),
    [string]$BinDir = (Get-ChildItem 'C:\Program Files\PostgreSQL\*\bin\initdb.exe' | Sort-Object { [int]$_.Directory.Parent.Name } | Select-Object -Last 1).DirectoryName,
    [int]$Port = 54871
)

$Script = Join-Path (Split-Path $PSScriptRoot) 'powershell\pg_clusterbackup.ps1'
# The space is intentional: C:\Users\First Last\AppData\Local\Temp is a normal temp directory.
$Work   = Join-Path ([IO.Path]::GetTempPath()) "pgcb test $([Guid]::NewGuid().ToString('N').Substring(0, 8))"
$Backup = Join-Path $Work 'backup'
$Temp   = Join-Path $Work 'tmp'
$Ini    = Join-Path $Work 'test.ini'
$Runner = Join-Path $Work 'runner.ps1'
$Today  = Get-Date -Format 'yyyyMMdd'
$Clusters = @(@{ Name = 'pg-test-a'; Port = $Port }, @{ Name = 'pg-test-b'; Port = $Port + 1 })
$script:Total = 0
$script:Failed = 0

function Invoke-Sql([int]$OnPort, [string]$Database, [string]$Sql) {
    $Sql | & "$BinDir\psql.exe" -X -q -A -t -h localhost -p $OnPort -U postgres -d $Database -f -
}

function Reset-Work([string]$IniText = '') {
    foreach ($dir in $Backup, $Temp) {
        if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    }
    New-Item -ItemType Directory $Temp | Out-Null
    Set-Content -LiteralPath $Ini -Value $IniText
}

# Runs the port in a new process, sets $Out and $Rc.
function Invoke-Port([string[]]$Options) {
    $script:Out = (& $Shell -NoProfile -ExecutionPolicy Bypass -File $Runner @Options 2>&1 | Out-String)
    $script:Rc = $LASTEXITCODE
}
function Invoke-Backup([string[]]$Options = @()) {
    Invoke-Port (@('-IniFile', $Ini, '-BackupDir', $Backup, '-TempDir', $Temp) + $Options)
}

function Get-ClusterDir([string]$Cluster) { Join-Path $Backup "$Today\$Version\$Cluster" }
function Test-Dump([string]$Cluster, [string]$Database) {
    $file = Join-Path (Get-ClusterDir $Cluster) "$Database.cus"
    (Test-Path -LiteralPath $file) -and (Get-Item -LiteralPath $file).Length -gt 0
}
function New-Generation([string]$Name, [switch]$Incomplete) {
    $dir = New-Item -ItemType Directory -Force (Join-Path $Backup "$Name\$Version\pg-test-a")
    if (-not $Incomplete) { Set-Content (Join-Path $dir.FullName 'globals.sql') 'x' }
}
function Test-Generation([string]$Name) { Test-Path -LiteralPath (Join-Path $Backup "$Name\$Version\pg-test-a") }

function Assert([string]$What, [scriptblock]$Condition) {
    $script:Total++
    $ok = $false
    try { $ok = [bool](& $Condition) } catch { $ok = $false }
    if ($ok) { Write-Host "ok    ${Shell}: $What" }
    else { $script:Failed++; Write-Host "FAIL  ${Shell}: $What" }
}

function Invoke-Cases {
    Reset-Work; Invoke-Backup
    Assert 'full run succeeds' { $Rc -eq 0 }
    Assert 'dumps every database of both clusters' { (Test-Dump 'pg-test-a' 'app') -and (Test-Dump 'pg-test-a' 'with space') -and (Test-Dump 'pg-test-b' 'shop') }
    Assert 'dumps globals' { (Get-Item (Join-Path (Get-ClusterDir 'pg-test-a') 'globals.sql')).Length -gt 0 }
    Assert 'dump is readable by pg_restore' { (& "$BinDir\pg_restore.exe" -l (Join-Path (Get-ClusterDir 'pg-test-a') 'app.cus') | Out-String) -match 'TABLE DATA public t ' }
    Assert 'manifest is valid and complete' {
        $m = Get-Content -Raw (Join-Path (Get-ClusterDir 'pg-test-a') 'manifest.json') | ConvertFrom-Json
        $m.databases.app.backup_size_bytes -gt 0 -and $m.databases.'with space'.status -eq 'ok' -and $m.globals.size_bytes -gt 0
    }
    Assert 'temp dir is cleaned up' { -not (Get-ChildItem $Temp -Directory) }
    Assert 'log is printed' { $Out -match '\[pg-test-a\] Starting backup Database: app' }

    Invoke-Backup
    Assert 'second run on the same day replaces the first one' { $Rc -eq 0 -and (Test-Dump 'pg-test-a' 'app') }

    Reset-Work; Invoke-Backup '-Jobs', '3', '-ParallelClusters', '2'
    Assert 'parallel: succeeds' { $Rc -eq 0 }
    Assert 'parallel: command line settings reach the workers' { (Test-Dump 'pg-test-a' 'app') -and (Test-Dump 'pg-test-b' 'shop') }
    Assert 'parallel: log contains every cluster' { $Out -match '\[pg-test-a\] Starting backup Database: app' -and $Out -match '\[pg-test-b\] Starting backup Database: shop' }

    Reset-Work; Invoke-Backup '-ExcludeDatabases', ',test_*'
    Assert 'exclude filter: run succeeds' { $Rc -eq 0 }
    Assert 'exclude filter: skips only the matching database' { (Test-Dump 'pg-test-a' 'app') -and -not (Test-Dump 'pg-test-a' 'test_two') }
    Reset-Work; Invoke-Backup '-ExcludeDatabases', 'TEST_*'
    Assert 'filters are case-sensitive' { $Rc -eq 0 -and (Test-Dump 'pg-test-a' 'test_two') }
    Reset-Work; Invoke-Backup '-IncludeDatabases', 'app', '-DebugLevel', '3'
    Assert 'include filter: dumps only the matching database' { $Rc -eq 0 -and (Test-Dump 'pg-test-a' 'app') -and -not (Test-Dump 'pg-test-a' 'test_two') }

    Invoke-Sql ($Port + 1) 'postgres' 'CREATE DATABASE broken'
    Invoke-Sql ($Port + 1) 'broken' "CREATE TABLE x(i int); SET allow_system_table_mods = on; UPDATE pg_attribute SET atttypid = 999999 WHERE attrelid = 'x'::regclass AND attname = 'i'"
    Reset-Work; Invoke-Backup
    Assert 'failure: exit code 1' { $Rc -eq 1 }
    Assert 'failure: message names database and reason' { $Out -match 'FATAL.*broken' -and $Out -match 'pg_dump: ' }
    Reset-Work; Invoke-Backup '-ParallelClusters', '2'
    Assert 'failure, parallel: exit code 1 and reason' { $Rc -eq 1 -and $Out -match 'pg_dump: ' }
    Invoke-Sql ($Port + 1) 'postgres' 'DROP DATABASE broken'

    Reset-Work; foreach ($g in '20200101', '20200102', '20200103') { New-Generation $g }
    Invoke-Backup '-MaxKeep', '2'
    Assert 'rotation: run succeeds' { $Rc -eq 0 }
    Assert 'rotation keeps the newest generations' { (Test-Generation '20200103') -and -not (Test-Generation '20200102') -and -not (Test-Generation '20200101') }
    Assert 'rotation removes empty date directories' { -not (Test-Path (Join-Path $Backup '20200101')) }
    Reset-Work; New-Generation '20200101'; New-Generation '20200102' -Incomplete; New-Generation '20200103' -Incomplete
    Invoke-Backup '-MaxKeep', '2'
    Assert 'rotation does not count incomplete generations' { $Rc -eq 0 -and (Test-Generation '20200101') }
    Reset-Work; New-Generation '20200101'; New-Generation '20200101_keep'; New-Generation 'archive'
    Invoke-Backup '-MaxKeep', '1'
    Assert 'rotation leaves foreign directories alone' { (Test-Generation '20200101_keep') -and (Test-Generation 'archive') -and -not (Test-Generation '20200101') }
    foreach ($n in '0', '-1', 'abc') {
        Reset-Work; New-Generation '20200101'; Invoke-Backup "-MaxKeep:$n"
        Assert "-MaxKeep $n is rejected and deletes nothing" { $Rc -ne 0 -and (Test-Generation '20200101') }
    }

    Reset-Work; New-Generation '20200101'; New-Generation '20200102'
    Invoke-Backup '-DryRun', '-MaxKeep', '2', '-DebugLevel', '2'
    Assert 'dry run: writes and deletes nothing' { $Rc -eq 0 -and -not (Test-Path (Join-Path $Backup $Today)) -and (Test-Generation '20200101') }
    Assert 'dry run: shows dumps and rotation' { $Out -match 'would backup Database: app' -and $Out -match 'would remove.*20200101' }

    Reset-Work; Invoke-Backup '-DryRunn'
    Assert 'unknown option is an error, no backup runs' { $Rc -ne 0 -and -not (Test-Path (Join-Path $Backup $Today)) }
    Reset-Work; Invoke-Backup '-Format', 'x'
    Assert 'invalid format is rejected' { $Rc -ne 0 -and -not (Test-Dump 'pg-test-a' 'app') }
    Reset-Work 'email = "ops@example.com"'; Invoke-Port @('-IniFile', $Ini, '-IniShow')
    Assert '-IniShow reads the ini file' { $Rc -eq 0 -and $Out -match 'email .*"ops@example.com"' }
    Reset-Work; Invoke-Port @('-IniFile', $Ini, '-IniShow')
    Assert 'no default mail recipient' { $Out -notmatch '@' }
    Reset-Work; Invoke-Port @('-IniFile', $Ini, '-MaxKeep', '5', '-ExcludeDatabases', 'a,b', '-IniWrite'); Invoke-Port @('-IniFile', $Ini, '-IniShow')
    Assert 'ini file round trip' { $Out -match 'maxkeep .*"5"' -and $Out -match 'exclude_databases .*"a,b"' }
    Reset-Work "maxkeep = 4`nemail = `"`""; Invoke-Port @('-IniFile', $Ini, '-IniShow')
    Assert 'ini file: unquoted values are read' { $Out -match 'maxkeep .*"4"' }
    Reset-Work "pgdata_globs[] = `"$Work\none*`""; $env:PGCB_TEST_STOPPED = '1'; Invoke-Backup; $env:PGCB_TEST_STOPPED = ''
    Assert 'no running cluster is a failure' { $Rc -eq 1 -and $Out -match 'No running cluster found' }
    Invoke-Port @('-Help')
    Assert '-Help prints the usage with intact umlauts' { $Out -match 'Frank Gl' + [char]0xFC + 'ck' }

    Reset-Work; Invoke-Backup '-PingUrl', 'http://127.0.0.1:9/id'
    Assert 'failing ping is logged, run succeeds' { $Rc -eq 0 -and $Out -match 'Ping start failed' -and $Out -match 'Ping success failed' }

    foreach ($name in "it's", '-dash', 'k=v') { Invoke-Sql $Port 'postgres' "CREATE DATABASE `"$name`"" }
    Reset-Work; Invoke-Backup
    Assert 'special characters in database names' { $Rc -eq 0 -and (Test-Dump 'pg-test-a' "it's") -and (Test-Dump 'pg-test-a' '-dash') -and (Test-Dump 'pg-test-a' 'k=v') }
    foreach ($name in "it's", '-dash', 'k=v') { Invoke-Sql $Port 'postgres' "DROP DATABASE `"$name`"" }
    foreach ($name in 'a:b', 'APP') {
        Invoke-Sql $Port 'postgres' "CREATE DATABASE `"$name`""
        Reset-Work; Invoke-Backup
        Assert "database name $name is refused instead of losing a dump" { $Rc -eq 1 -and $Out -match 'FATAL: Database name' }
        Invoke-Sql $Port 'postgres' "DROP DATABASE `"$name`""
    }

    $umlaut = 'm' + [char]0xFC + 'ller'; $cyrillic = -join [char[]](0x431, 0x430, 0x437, 0x430)
    foreach ($name in $umlaut, $cyrillic) { Invoke-Sql $Port 'postgres' "CREATE DATABASE `"$name`"" }
    Reset-Work; Invoke-Backup
    Assert 'non-ASCII database names' { $Rc -eq 0 -and (Test-Dump 'pg-test-a' $umlaut) -and (Test-Dump 'pg-test-a' $cyrillic) }
    foreach ($name in $umlaut, $cyrillic) { Invoke-Sql $Port 'postgres' "DROP DATABASE `"$name`"" }

    Reset-Work "include_databases = `"app`"   ; only this`nmaxkeep = 2 ; two"; New-Generation '20200101'; Invoke-Backup
    Assert 'ini file: comments after a value are not part of it' { $Rc -eq 0 -and (Test-Dump 'pg-test-a' 'app') -and -not (Test-Dump 'pg-test-a' 'test_two') -and (Test-Generation '20200101') }
    Reset-Work 'dry_run = "false"'; Invoke-Backup
    Assert 'ini file: dry_run = "false" does not silently skip the backup' { $Rc -eq 1 }
    Reset-Work; Invoke-Port @('-IniFile', $Ini, '-BackupDir', $Backup.Replace('\', '/'), '-TempDir', $Temp)
    Assert 'forward slashes in paths' { $Rc -eq 0 -and (Test-Dump 'pg-test-a' 'app') }

    Reset-Work; New-Item -ItemType Directory $Backup | Out-Null
    $log = [IO.File]::Open((Join-Path $Backup 'pg_backupcluster.log'), 'OpenOrCreate', 'ReadWrite', 'None')
    try { Invoke-Backup } finally { $log.Dispose() }
    Assert 'locked log file does not stop the backup' { $Rc -eq 0 -and (Test-Dump 'pg-test-b' 'shop') }
    Reset-Work; New-Generation '20200101'
    $open = [IO.File]::Open((Join-Path $Backup "20200101\$Version\pg-test-a\globals.sql"), 'Open', 'Read', 'None')
    try { Invoke-Backup '-MaxKeep', '1' } finally { $open.Dispose() }
    Assert 'old generation that cannot be removed is logged, all clusters are backed up' { $Rc -eq 0 -and (Test-Dump 'pg-test-b' 'shop') -and $Out -match 'Cannot remove old backup directory' }

    # A server-side warning arrives on stderr and must not be read as a database name.
    Invoke-Sql $Port 'postgres' "UPDATE pg_database SET datcollversion = 'old' WHERE datname = 'postgres'"
    Reset-Work; Invoke-Backup
    Assert 'collation version warning does not disturb the database list' { $Rc -eq 0 -and (Test-Dump 'pg-test-a' 'app') }
    Invoke-Sql $Port 'postgres' "UPDATE pg_database SET datcollversion = (SELECT datcollversion FROM pg_database WHERE datname = 'template1') WHERE datname = 'postgres'"

    Reset-Work
    $lock = [IO.File]::Open((Join-Path $Temp 'pg_clusterbackup.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    try { Invoke-Backup } finally { $lock.Dispose() }
    Assert 'second run is refused while one is active' { $Rc -eq 1 -and $Out -match 'Another backup run' }
}

if (-not $BinDir) { throw 'No PostgreSQL installation found, pass -BinDir' }
$Version = ((& "$BinDir\postgres.exe" --version) -replace '^\D*(\d+).*$', '$1')
[Console]::OutputEncoding = $OutputEncoding = [Text.UTF8Encoding]::new($false)
$env:PGCLIENTENCODING = 'UTF8'
New-Item -ItemType Directory $Work | Out-Null
try {
    $services = foreach ($c in $Clusters) {
        $data = Join-Path $Work "$($c.Name) data"
        & "$BinDir\initdb.exe" -D $data -U postgres -A trust -E UTF8 --no-sync | Out-Null
        # Not through a pipe: the server would inherit it and keep it open until it stops.
        $start = "start -w -s -D `"$data`" -l `"$data.log`" -o `"-p $($c.Port) -c listen_addresses=localhost`""
        (Start-Process "$BinDir\pg_ctl.exe" -ArgumentList $start -WindowStyle Hidden -PassThru).WaitForExit()
        "[pscustomobject]@{ Name = '$($c.Name)'; State = 'Running'; PathName = '`"$BinDir\pg_ctl.exe`" runservice -N `"$($c.Name)`" -D `"$data`" -w' }"
    }
    foreach ($db in 'app', 'test_two', '"with space"') { Invoke-Sql $Port 'postgres' "CREATE DATABASE $db" }
    Invoke-Sql $Port 'app' 'CREATE TABLE t AS SELECT generate_series(1,1000) AS id'
    Invoke-Sql ($Port + 1) 'postgres' 'CREATE DATABASE shop'

    # Simulated services; parameters are passed on by name exactly as given.
    Set-Content -LiteralPath $Runner -Encoding utf8BOM -Value @"
function global:Get-CimInstance { if (`$env:PGCB_TEST_STOPPED) { return }; $($services -join "`n") }
`$line = foreach (`$a in `$args) { if (`$a -match '^-[A-Za-z]+(:.*)?`$') { `$a } else { "'" + (`$a -replace "'", "''") + "'" } }
`$global:LASTEXITCODE = 0
try { Invoke-Expression ("& '$Script' " + (`$line -join ' ')) } catch { `$_; exit 1 }
exit `$LASTEXITCODE
"@
    foreach ($Shell in $Shells) { Invoke-Cases }
}
finally {
    foreach ($c in $Clusters) { & "$BinDir\pg_ctl.exe" stop -w -s -m immediate -D (Join-Path $Work "$($c.Name) data") }
    Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "PowerShell: $($Total - $Failed)/$Total passed"
exit [int]($Failed -gt 0)
