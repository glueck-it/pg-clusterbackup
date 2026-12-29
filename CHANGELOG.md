# Changelog

## 1.9.1 (2026-12-29)

- Bash: a data directory with a space in its path was not found through `pgdata_globs`.
- PHP: without `date.timezone` in `php.ini`, the script still ran in UTC if `/etc/localtime` is a file instead
  of a link or `TZ` has the POSIX format (`CET-1CEST`), so backups could land in the previous day's folder.
- Documentation: debug level `0` never switched the log off, it reduces it to progress and errors. SPEC.md now
  names the Windows default paths.

## 1.9.0 (2026-12-29)

Result of an audit of all three ports against SPEC.md, most of it now covered by `tests/`.

**Check before updating**

- No default mail recipient any more (see below): set `email` if you want to receive the log. An ini file
  written with `--ini-write` can still contain the old default `monitor@ibou.net`, replace it.
- Bash: mail is sent through `/usr/sbin/sendmail`, as in the PHP port, no longer through `mail`.
- Unknown options, missing values, a missing `-i` file and invalid settings now stop the script instead of
  being ignored. In the PHP port, write `-n 14` or `-n=14`, not `-n14`.
- The PHP port exits with code 1 after a failed run (was 0).
- `--exclude`/`--include` are case-sensitive in all ports, like database names in PostgreSQL. PHP and
  PowerShell ignored case before: check your patterns, a database may be selected differently now.
- A run that finds no running cluster fails instead of reporting success.
- On Linux only root and `postgres` can run it; every other user failed before as well, now with a reason.

**Security and privacy**

- Up to 1.8.1, a run without an `email` setting sent its log to the author's address if the host was able to
  send mail (Windows: only with `smtp_server`). The log contains the host name and the names of clusters
  and databases, not the dumps. There is no default recipient any more. If you cannot update yet, set
  `email` to an address of your own.
- Bash, PHP (since 1.7.0): with a shared `tempdir` like the default `/tmp`, a local user could create the
  cluster temp directory first and read the dumps, including the password hashes in `globals.sql`.
- PHP: `format` was inserted into a shell command unescaped. All ports: a database name like `-x` or
  `host=...` was read as an option or connection string by `pg_dump`, and a name with `../` led out of the
  backup directory.
- PHP: through a link planted in `/tmp`, the lock file let a local user create empty files as root. Bash,
  PHP: a file planted there blocked all backups. For root the lock file now lies in `/run`.

**Backups that were missing or lost**

- PHP: every dump was treated as failed on PHP 8.0 to 8.2 (e.g. Debian 12, RHEL 9).
- PowerShell: in 5.1 every dump was treated as failed (empty exit code); in 7 the run ended with an error on
  hosts with a single major version. Paths with spaces, database filters and `-ParallelClusters` did not
  work in either.
- PHP: with `-C` the background processes ignored `-i` and the command line and wrote to the default
  directory. `-i path` was not read at all.
- `-n 0` deleted every generation including the new one.
- Rotation counted what failed runs left behind as generations and so deleted good backups too early.
  It also deleted from directories like `20260101_keep`. In Bash it never ran if `backupdir` was a symlink.
- A failing `pg_lsclusters` or a missing `jq` was reported as success.
- Two data directories of the same major version (without `pg_lsclusters`) overwrote each other.
- A full backup disk could destroy the good dump of the same day.
- PHP, PowerShell: a database with a line break in its name was skipped silently.
- PowerShell: databases with non-ASCII names could not be dumped.
- Bash, PHP: the partial dump of a failed run stayed in `tempdir` and could block the following runs.

**Messages**

- With `-C`, the log of the clusters was missing from the mail, and Bash sent failure mail and ping twice.
- Bash: no mail was sent on RHEL-family systems (`mail -a` means attachment there).
- Messages of `psql`, `pg_dump` and `pg_dumpall` are part of the log. Failed pings and mails are logged.
- PHP: `-d` had no effect. A dry run now shows its plan on the terminal and sends no pings.
- `manifest.json` stays valid with special characters in database names.

**Other fixes**

- Bash: `-D` without a value ended in an endless loop, an exclude list starting with a comma was ignored,
  unquoted ini values were ignored, and empty values could not override the ini file.
- A `.psqlrc` of `postgres` or a server warning no longer ends up in the list of databases.
- The example ini file pointed `tempdir` to a directory `postgres` cannot access.

**Internal**

- PHP starts programs without a shell. Every port has one worker pool instead of two copies.
- Added `tests/run-linux.sh` and `tests/run-windows.ps1`.

## 1.8.1

- Fixed (PHP, Bash; since 1.7.0): the per-cluster temp directory was created by root with mode `0700`, so
  `pg_dump`/`pg_dumpall` running as `postgres` could not write into it and every Linux backup aborted with
  "Permission denied" (e.g. `pg_dumpall: error: could not open output file "/tmp/18_main/globals.sql"`). The
  directory now belongs to `postgres`; the configured `tempdir` only needs to be traversable for `postgres`.
- Fixed (PHP): without `date.timezone` in `php.ini`, PHP CLI runs in UTC, so between midnight and the UTC offset
  the backup landed in the previous day's folder and log times were off. The script now uses the system time zone
  (`TZ`, `/etc/timezone`, `/etc/localtime`), like the bash port. An explicit `date.timezone` still wins.
- PowerShell: no functional changes; version bumped to match the release.

## 1.8.0

- Added database include/exclude filters: `exclude_databases` (CLI `--exclude`, PowerShell `-ExcludeDatabases`) and `include_databases` (CLI `--include`, PowerShell `-IncludeDatabases`) supporting comma-separated glob patterns (`test_*,*_tmp`).
- Added database size querying and disk-space pre-flight check: queries `pg_database_size`, displays formatted raw size on dump start, and validates free disk space on `backupdir` and `tempdir` if `min_free_space_gb` is configured.
- Added dry-run simulation mode (`-N` / `--dry-run`, PowerShell `-DryRun` / `-WhatIf`): inspects clusters, enumerates databases and sizes, tests include/exclude filters, displays target dump paths and planned rotation without executing dumps or deleting files.
- Added compression level tuning (`-Z` / `--compress`, PowerShell `-Compression`): passes custom compression level or specification (e.g. `6`, `zstd:3`) directly to `pg_dump`.
- Added backup manifest (`manifest.json`): writes structured JSON metadata per cluster containing start/end timestamps, duration, pg_version, cluster name, database raw and dump file sizes, and globals dump status.
- Added healthcheck / monitoring webhook (`ping_url`, CLI `--ping-url`, PowerShell `-PingUrl`): sends start ping (`<ping_url>/start`), success ping (`<ping_url>`), and failure ping (`<ping_url>/fail`) compatible with Healthchecks.io, Uptime Kuma, and Cronitor.

## 1.7.0

- Added `-C`/`parallel_clusters` (default `1` = unchanged sequential behavior): dumps up to N
  clusters concurrently across all three implementations (PHP via background child processes,
  Bash via background jobs + `wait -n`, PowerShell via background child processes). Can be
  combined with `-j`/`parallel_jobs` for concurrent database dumps within each cluster.
- Added per-cluster rotation: old backup generations are now pruned immediately after each
  cluster's backup completes (`delete_cluster`), rather than waiting for the entire host run to
  finish. Prunes older generations for that specific cluster and cleans up empty date directories.
- Added per-cluster temp isolation: in-progress dumps and `globals.sql` are written to a dedicated
  cluster subfolder (`<tempdir>/<version>_<cluster>/`), eliminating file collisions and race conditions
  when multiple clusters are processed concurrently.
- Added cluster log prefix: all cluster-specific log entries are tagged with `[<cluster>] `
  (e.g. `2026-09-14 20:15:00 [main] Starting backup Database: app_db`), ensuring clean readability
  when logs from concurrent clusters interleave in `pg_backupcluster.log` and the mail summary.

## 1.6.0

- Added `-j`/`parallel_jobs` (default `1` = unchanged sequential behavior): dumps up to N
  databases per cluster concurrently in all three implementations (PHP via a `proc_open()`
  worker pool, Bash via background jobs + `wait -n`, PowerShell via `Start-Process` polling).
  Clusters themselves are still processed one at a time. Deliberately not `pg_dump`'s own
  `-j`/`--jobs`, which requires the directory format and would turn each database's backup into
  a directory of files instead of the single `.cus` file this project's restore story promises.
  See SPEC.md "Parallel database dumps" for the shared requirements (worker-pool pattern, let
  already-running jobs finish on the first failure, globals never parallelized).
- Verified in all three implementations against dummy stand-in processes (not real `pg_dump`):
  concurrency bound respected, correct pool refill as slots free up, failure detection and
  propagation, and `-j 1` behaving identically to the previous strictly sequential code.

## 1.5.0

- Added the PowerShell port (`powershell/pg_clusterbackup.ps1`). Windows has no `pg_lsclusters`
  equivalent, so discovery is a new, dedicated strategy: enumerate Windows services running
  `pg_ctl.exe` via `Get-CimInstance Win32_Service`, read the data directory straight from the
  service's own `-D` command-line argument (not guessed from a path convention), with a
  `pgdata_globs`-style glob scan as fallback for non-service/portable installs. Deliberately not
  a port scanner or blind directory scan — see SPEC.md "Cluster / instance discovery" strategy 3.
- PowerShell deviation (documented in SPEC.md): `-D`/`-d` can't coexist as PowerShell only
  parameter names/aliases are case-insensitive, so debug level is `-DebugLevel`/`-dl` instead of
  `-d`; long options use full names (`-Help`, `-IniWrite`, ...) rather than `--double-dash`.
- No Windows local MTA, so mail sending requires an `smtp_server` ini setting; skipped (logged,
  not fatal) when unset.
- No `sudo -u postgres` equivalent on Windows — requires `pg_hba.conf`/credentials that let the
  running user connect as the `postgres` role via `localhost`.
- PHP/Bash: no functional changes, version bumped to 1.5.0 to match the project-wide release.
- Verified: parser/AST check, `-Help`, `-IniWrite`/`-IniShow` roundtrip, and both discovery
  strategies (service-based and glob fallback, running/not-running) against simulated data
  directories and a mocked `Win32_Service` object.

## 1.4.0

- Added the Bash port (`bash/pg_clusterbackup.sh`), matching SPEC.md: same CLI options, ini
  format (incl. `pgdata_globs[]`), lock file, both discovery strategies, delete-after-success
  rotation, and cross-filesystem-safe moves (`mv` already handles this natively on Linux).
  Arguments are passed to commands as separate argv entries rather than interpolated into a
  shell string, so there's no `escapeshellarg`-equivalent needed for injection-safety.
- PHP: no functional changes, version bumped to 1.4.0 to match the project-wide release (see
  SPEC.md "Versioning" — the project shares one version number across implementations).

## 1.3.0 (PHP)

- Added RHEL/CentOS/Rocky/Alma support: when `pg_lsclusters` isn't installed, falls back to
  scanning configurable `pgdata_globs` and reading `postmaster.pid` directly for port/socket dir.
  See [SPEC.md](SPEC.md) "Cluster / instance discovery" for the design.
- Fixed `ini_get_settings()` writing array-type settings under a `[section]` header, which caused
  every setting written *after* it to be silently absorbed into that array on the next
  `--ini-write`/read. Surfaced by adding the first real array setting (`pgdata_globs`).

## 1.2.0 (PHP)

Initial public release. Rewrite of a long-standing internal script, hardened for release:

- Fixed `load_ini()` referencing an undefined variable, which crashed with a fatal error on any
  run after the first `--ini-write`.
- Fixed CLI argument parsing — `-D`, `-T`, `-L`, `-F`, `-h`, `-d`, `-n`, `--email` were previously
  silently ignored.
- Fixed `mkdir()` using a decimal instead of octal permission mode.
- Old backup generations are now only deleted after a successful run, not before.
- All values interpolated into shell commands are now shell-escaped.
- Moving dumps from the temp directory to the backup directory now falls back to copy+remove when
  they're on different filesystems, and errors are no longer silently swallowed.
- Fixed a fatal error in the failure-mail path when the backup object itself failed to construct.
- Added a lock file so overlapping cron runs can no longer corrupt each other's temp files.
- Restricted `umask` so temporary dump files aren't briefly world-readable.
- Fixed the executable bit not being tracked correctly by git on Windows.
- `logdir` is now created before first use, and the example config points it at its own
  subfolder instead of the backup root.
