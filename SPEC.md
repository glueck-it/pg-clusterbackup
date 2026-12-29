# SPEC — behavior contract for all language implementations

This document defines the behavior every implementation (`php/`, `bash/`, `powershell/`)
must match. When fixing a bug or adding a feature, update this file first, then bring every
implementation in line with it, then update CHANGELOG.md.

## Purpose

Backs up all databases of every **running** PostgreSQL cluster/instance on the host into
per-day, per-cluster directories, keeps a rolling number of daily generations, and mails a run
summary. How clusters are found is distro-dependent — see "Cluster / instance discovery" below.

## Versioning

The whole project (all language implementations together) shares one version number, not one
per language — e.g. "1.3.0" describes the state of `php/`, `bash/`, etc. combined at that point,
even if a given release only actually touched one of them. Record what changed per area in
CHANGELOG.md.

## Cluster / instance discovery

Per-platform discovery strategies. An implementation must support the primary strategy for its
platform where the tooling exists, and fall back to the platform's secondary strategy otherwise.

### 1. `pg_lsclusters` (Debian/Ubuntu, via `postgresql-common`)

If the `pg_lsclusters` binary exists, use `pg_lsclusters -h -j` and trust its `version`,
`cluster`, `running`, `port`, `socketdir` fields directly. If the call fails or its output cannot be
parsed, that is a fatal error, never an empty list of clusters. This is the only tool that reports
multiple *clusters of the same major version* (e.g. `main` + a second cluster on another port),
so prefer it whenever available.

### 2. `postmaster.pid` scan (RHEL/CentOS/Rocky/Alma and any other Linux)

RHEL-family PostgreSQL (distro package or PGDG `postgresqlNN-server` packages) has no
multi-cluster concept and no equivalent listing tool — each major version is normally exactly
one instance, one data directory. Detect it generically, using only facts PostgreSQL itself
guarantees, not distro conventions:

1. Look for data directories under a configurable list of glob patterns (default:
   `/var/lib/pgsql/data`, `/var/lib/pgsql/*/data` — covers both the single-instance distro
   package and versioned PGDG packages; additional globs can be added in the ini file for
   non-standard installs).
2. A directory is a valid PG data directory if it contains `PG_VERSION` — its content is the
   major version string (`version`).
3. It's running if `postmaster.pid` exists in that directory. If not present, skip it (log at
   terse level) exactly like a `pg_lsclusters` cluster with `running != 1`.
4. If running, **parse `postmaster.pid` directly** instead of asking the distro anything:
   line 4 is the port, line 5 is the socket directory (first entry if it lists more than one,
   comma-separated). This format is a PostgreSQL server guarantee, identical across distros —
   it's the same mechanism `pg_ctl`/`pg_isready` rely on, not something specific to RHEL.
5. `cluster` name: RHEL has no user-facing cluster name, so use `main` — there is normally only
   one instance per version, so this does not collide. (A future multi-instance-per-version setup
   on RHEL would need a real name source; out of scope.)

### 3. Windows service enumeration (PowerShell)

Windows has no `pg_lsclusters` equivalent either, but this is closer to Debian's model than to
RHEL's: every PostgreSQL install (EDB installer, Chocolatey, etc.) registers itself as its own
named Windows service running `pg_ctl.exe`, one per version/instance — and Windows genuinely
supports several instances side by side under different service names/ports, unlike RHEL.

**Deliberately not a port scanner and not a blind directory scan.** A listening port doesn't
tell you it's PostgreSQL, which version, or where its data directory is; you'd have to guess a
port range and probe every hit. Windows already tracks this authoritatively — use it:

1. `Get-CimInstance Win32_Service | Where-Object { $_.PathName -match 'pg_ctl\.exe' }` — finds
   every PostgreSQL service regardless of install location or naming, no guessing needed.
2. Extract the data directory from the service's own command line — the `-D "<path>"` argument
   inside `PathName` (e.g. `"...\pg_ctl.exe" runservice -N "postgresql-x64-15" -D "C:\Program
   Files\PostgreSQL\15\data" -w`). This is the service definition's authoritative source, not a
   guess from a naming convention.
3. `running`: the service's `State -eq 'Running'` — more reliable than a pidfile existence check.
4. `version`: read `PG_VERSION` from the data directory, same as strategy 2 — not parsed from the
   install path, which is user-configurable.
5. `port`: read `postmaster.pid` line 4 — the same pidfile format PostgreSQL uses on every
   platform. Windows PostgreSQL has no Unix socket, so `socketdir` is not applicable there.
   A running service whose data directory cannot be read is a fatal error, not a skipped instance.
   The programs (`pg_dump`, ...) are taken from the directory of the service's own `pg_ctl.exe`.
6. `cluster` name: the Windows service name itself (e.g. `postgresql-x64-15`) — unlike RHEL's
   hardcoded `main`, this correctly distinguishes genuine multiple instances of the same version.

Fallback (portable/non-service installs that never register a service): scan a configurable list
of glob patterns, the same `pgdata_globs`-style mechanism as strategy 2, for parity with the
Linux fallback.

All three strategies must produce the same shape: `{version, cluster, running, port, socketdir}`,
so the rest of the pipeline (database enumeration, `pg_dump`, directory layout) is identical
regardless of which one found the instance. On Windows, `socketdir` is empty/null and
implementations must connect via `-h localhost -p <port>` instead.

## CLI options

| Short | Long          | Value | Default                        | Meaning                                   |
|-------|---------------|-------|---------------------------------|--------------------------------------------|
| `-i`  |               | path  | `<script-dir>/pg_clusterbackup.ini` | ini file to read/write                |
| `-h`  |               | str   | `gethostname()`                 | hostname used in mail subject and manifest |
| `-D`  |               | path  | `/data/backup/postgresql`       | backup root directory                     |
| `-T`  |               | path  | `/tmp`                          | temp directory for in-progress dumps      |
| `-L`  |               | path  | value of `-D`                   | log directory                             |
| `-F`  |               | c/t/p | `c`                              | `pg_dump` format                          |
| `-d`  |               | 0-3   | `1`                              | debug/log level (0=basic: progress and errors, 1=log, 2=terse, 3=verbose) |
| `-n`  |               | int   | `7`                              | number of complete daily generations to keep (from 1) |
| `-j`  |               | int   | `1`                              | max concurrent `pg_dump` processes per cluster |
| `-C`  |               | int   | `1`                              | max concurrent cluster backups                 |
| `-Z`  | `--compress`  | str   | `""` (pg_dump default)           | compression level / spec for `pg_dump`         |
| `-N`  | `--dry-run`   | flag  |                                  | simulate run without dumping or deleting files |
|       | `--exclude`   | str   | `""`                             | comma-separated globs of database names to skip|
|       | `--include`   | str   | `""`                             | comma-separated globs of database names to keep|
|       | `--ping-url`  | str   | `""`                             | healthcheck URL (start/fail/ok pings)          |
|       | `--email`     | str   | `""` (no mail)                  | mail recipient for the run log            |
|       | `--help`      | flag  |                                  | print usage and exit                      |
|       | `--ini-write` | flag  |                                  | persist current settings to the ini file  |
|       | `--ini-show`  | flag  |                                  | print current settings in ini format      |

All non-flag options are also persisted to / read from the ini file; CLI values always win over
ini values, including empty ones (`--exclude ""`). An empty ini value stays empty.

Options take their value as `-n 14` or `-n=14`, long options also as `--email=x`. An unknown option,
a missing value or an `-i` file that does not exist stops the script before anything runs (exit code 2,
PowerShell: 1). Settings are validated before a backup and before `--ini-write`: `-n`, `-j`, `-C` are
numbers from 1, `-d` and `min_free_space_gb` numbers from 0, `-F` is `c`, `t` or `p`, and `backupdir`,
`tempdir` and `logdir` are absolute paths. `dry_run` may be set to `1` in the ini file; anything but `0` or
`1` is invalid, so that a typo cannot turn every run into a simulation. `--help` and `--ini-show` have no side effects.
 Additional INI settings without dedicated short flags:
- `exclude_databases`: comma-separated glob list (e.g. `"test_*,*_tmp"`)
- `include_databases`: comma-separated glob list (e.g. `"prod_*,analytics"`)
- `min_free_space_gb`: integer (default `0` = off). If set, checks available disk space on `backupdir` and `tempdir`.
- `compression`: string forwarded to `pg_dump` (e.g. `"6"` or `"zstd:3"`)
- `ping_url`: URL for healthchecks/monitoring pings

**PowerShell deviation:** PowerShell parameter names/aliases are case-insensitive, so `-D`
(backup dir) and `-d` (debug level) can't coexist as distinct flags there. The PowerShell port
keeps `-D`/`-BackupDir`, but debug level is `-DebugLevel` (alias `-dl`) instead of `-d`. `-C` is
`-ParallelClusters` (aliases `-C`, `-cj`), `-Z` is `-Compression`, `-n` is `-MaxKeep` (so `-DryRun` / alias `-WhatIf` replaces `-N`),
`--exclude` is `-ExcludeDatabases`, `--include` is `-IncludeDatabases`, and `--ping-url` is `-PingUrl`.
It also uses full names for the long options (`-Help`, `-IniWrite`, `-IniShow`, `-Email`) rather than
`--double-dash` syntax, since that isn't idiomatic PowerShell. The defaults
are Windows paths: `C:\Backup\PostgreSQL` for `-D` and `%TEMP%` for `-T`. Behavior is otherwise identical.

## Parallel database dumps and parallel cluster backups

- `-j`/`parallel_jobs` (default `1`, i.e. sequential database behavior) bounds how many `pg_dump`
  processes run concurrently **within one cluster's database list**.
- `-C`/`parallel_clusters` (default `1`, i.e. sequential cluster behavior) bounds how many clusters
  are backed up concurrently.

**Deliberately not `pg_dump -j`/`--jobs`.** That flag only works with the directory format
(`-Fd`), which would turn each database's backup into a directory of files instead of the single
`.cus` file this project promises in "Directory layout produced" and in the documented
`pg_restore` command — a breaking change to the restore story, not a tuning knob. Parallelism
here instead means: launch up to `-j` separate `pg_dump` processes for different databases at
the same time, each still producing its own single `-F<format>` file exactly as today.

Requirements common to all implementations:

- **Per-cluster temp isolation**: In-progress files (`<database>.cus`, `globals.sql`) are isolated
  in a dedicated cluster subfolder inside the configured `tempdir` (`<tempdir>/<version>_<cluster>/`),
  so concurrent clusters never overwrite each other's files. The cluster
  temp directory is removed when the cluster is done, also after a failure: a partial dump could fill the
  disk and block all following runs. On Linux the dumps run as `postgres`, so the
  cluster temp directory must belong to `postgres` (mode `0700`): root creates it and hands it over
  with `chown`. The configured `tempdir` itself must exist and be traversable for `postgres` (the
  default `/tmp` is).
- **An existing cluster temp directory is never reused**: remove it and create a new one, and fail if
  that is not possible. It is either a leftover of an aborted run, or another user has created the
  predictable path in a shared `tempdir` such as `/tmp`, with files of their own in it that would
  receive the dumps and the password hashes of `globals.sql`.
- **System user on Linux**: root (runs the PostgreSQL programs via `sudo -u postgres`) or `postgres`
  itself (runs them directly). Nobody else can move the dumps, so any other user is refused, except
  for a dry run.
- **Cluster log prefix**: When logging events belonging to a specific cluster (listing databases,
  dumping databases, dumping globals, error messages, rotation), the log line includes the cluster
  prefix: `[<cluster>] ` (e.g. `2026-09-14 20:15:00 [main] Starting backup Database: app_db`).
  This ensures that interleaved logs from concurrent clusters can be clearly distinguished and followed.
- **Worker-pool patterns**:
  - Up to `-C` clusters run in parallel.
  - Up to `-j` `pg_dump` processes run in parallel per cluster.
  - A background process that backs up a cluster works with exactly the settings of the main process
    (ini file and command line). Its log lines go into the log and the mail of the main process, which
    alone sends pings and mails.
- On the **first** failure among concurrent jobs: stop launching new ones, let already-running jobs
  finish (don't leave orphaned child processes), then fail with a fatal error.
- A database's temp-to-backup move (and its log line) happens right after *that* job finishes,
  not batched at the end.
- Globals (`pg_dumpall -g`) are never parallelized — always one call per cluster, after all database dumps
  for that cluster have finished.
- **Per-cluster rotation**: Rotation is performed per cluster immediately after that cluster's backup
  succeeds. It prunes `<backupdir>/<YYYYMMDD>/<version>/<cluster>` older than the newest `-n` complete
  generations for that cluster. A generation is complete if it contains `globals.sql`, which is written
  last; what failed runs left behind does not count, so it cannot push good backups out. Directories
  whose name is not exactly eight digits (e.g. `20260101_keep`) are never touched. A generation that
  cannot be removed is logged and does not fail the run, because the new backup is complete. Any parent date directories that become completely empty as a result are deleted.
- **Database filtering (`exclude_databases` / `include_databases`)**:
  - `postgres` and template databases (`datistemplate = true`) are always excluded.
  - If `include_databases` is set, only database names matching at least one glob pattern in the comma-separated list are kept.
  - If `exclude_databases` is set, any database name matching any glob pattern in the comma-separated list is skipped (logged at debug level 1).
  - Glob matching supports standard wildcards `*` and `?` and is case-sensitive, like database names in
    PostgreSQL.
- **Database names** reach the PostgreSQL programs as a quoted connection string (`-d "dbname='...'"`), so
  a name like `-x` or `host=...` stays a name. On Windows `pg_dump` gets the name in a UTF-8 service file
  instead, because it reads its arguments in the ANSI code page. A name that cannot be used as a file name
  (`/`, control characters, on Windows also `\ : * ? " < > |` and names that differ only in case) is a
  fatal error.
- **Two running clusters with the same version and name** (possible with strategy 2) are a fatal error,
  because one would overwrite the other. The same data directory found twice counts once.
- **Database size & disk space checks**:
  - Query database sizes via `pg_database_size(datname)`, without reading `.psqlrc` (`psql -X`).
  - Log database raw size at start of dump: `[<cluster>] Starting backup Database: <db> (raw size: <formatted>)`.
  - If `min_free_space_gb` > 0, verify that both `backupdir` and `tempdir` have at least that many gigabytes free before proceeding with dumps. If insufficient, abort with a fatal error.
- **Dry-run mode (`-N` / `--dry-run`)**:
  - Simulates the entire process without writing dumps or deleting old backups.
  - Logs cluster discovery, database listings with sizes, filter decisions, target paths, and rotation targets.
  - Prepends `[DRY-RUN]` to log/subject lines and prints the log on the terminal.
  - Sends no pings: a simulation must not tell the monitoring that a backup exists.
- **Backup manifest (`manifest.json`)**:
  - Written into `<backupdir>/<YYYYMMDD>/<version>/<cluster>/manifest.json` after successful backup of each cluster.
  - Contains JSON metadata: version, date, cluster, pg_version, hostname, start/end timestamps, duration, per-database files and raw/dump sizes, and globals status.
- **Healthcheck / monitoring webhook (`ping_url`)**:
  - If configured, sends an HTTP GET/POST to `<ping_url>/start` when the backup run begins.
  - On overall success, sends an HTTP GET/POST to `<ping_url>`.
  - On fatal error, sends an HTTP GET/POST to `<ping_url>/fail`. Network errors when calling ping URLs are logged but do not crash the run.

## Ini file format

Standard INI, one `key = "value"` per line, no sections unless a setting is itself an array.
Written with `ini-write`, read on every run if present. When reading, the
quotes are optional and a comment starting with `;` may follow the value.

## Directory layout produced

```
<backupdir>/<YYYYMMDD>/<pg-version>/<cluster-name>/<database>.cus
<backupdir>/<YYYYMMDD>/<pg-version>/<cluster-name>/globals.sql
<backupdir>/<YYYYMMDD>/<pg-version>/<cluster-name>/manifest.json
```

## Run behavior (must match across implementations)

1. Acquire an exclusive lock per `tempdir` — abort with a clear error if another run holds it. The file is
   `<tempdir>/pg_clusterbackup.lock`, for root on Linux `/run/pg_clusterbackup<tempdir with _ for />.lock`:
   in a shared `tempdir` any user could create the file first and block all backups. Never let two runs write to the same temp files concurrently.
2. If `ping_url` is configured, send start ping (`<ping_url>/start`).
3. If `min_free_space_gb` is set, verify free disk space on `backupdir` and `tempdir`.
4. Enumerate clusters; skip (and log) any cluster where `running != 1`.
5. For each running cluster (up to `-C` concurrently):
   a. Create an isolated temp directory for the cluster (`<tempdir>/<version>_<cluster>/`).
   b. List non-template databases (excluding `postgres`) with `pg_database_size`.
   c. Apply `include_databases` / `exclude_databases` filters.
   d. In dry-run mode, log actions and skip actual dump/delete operations.
   e. Dump each database with `pg_dump -c -F<format>` (and compression option if set) to a temp file, then move it into the final dated path. Up to `-j`
      databases may be dumped concurrently.
   f. Dump globals with `pg_dumpall -g` to `<tempdir>/<version>_<cluster>/globals.sql` and move to final path.
   g. Write `manifest.json` with cluster backup metrics.
   h. Immediately rotate and prune old backup generations for that cluster beyond the newest `-n` generations.
   i. Clean up the cluster's temp directory.
6. If no running cluster was found, fail: a stopped server must not look like a successful backup.
7. Send success ping to `ping_url` if configured.
8. Mail the collected log (🟢 OK on success, 🟥 failed on any fatal error, 🟡 DRY-RUN for simulation) if an email recipient
   is configured and there is anything to report.
9. Programs are started with an argument list, never through a shell command line built from values.
10. A move from temp dir to backup dir must work even when both are on different filesystems
    (copy+remove instead of a rename). The file arrives as `<name>.part` and is renamed when it is
    complete, so a full disk cannot destroy a good dump of the same day.

## Exit / error behavior

- Any fatal error during backup must still result in a failure mail being sent (and `<ping_url>/fail` pinged), with the error
  message included in the log — even if the error happened during initial setup, as soon as the settings
  could be read. What `psql`, `pg_dump` and `pg_dumpall` write to stderr belongs into the log.
- One failed run sends exactly one failure mail and one failure ping and no success ping.
- Exit code `0` after a successful run, `1` after a fatal error. On Linux the fatal error also goes to
  stderr, so cron reports it even without a configured recipient.
- A mail that cannot be sent is logged and does not fail the run. On Linux mails go to `sendmail -t`.
- A log file that cannot be written stops neither the backup nor the failure report.
- `--help`, `--ini-write`, `--ini-show` never trigger a backup run.

## Tests

`tests/run-linux.sh` runs the same cases against the Bash and the PHP port in a container with two real
clusters (needs Docker; `BASE_IMAGE=debian:bookworm` selects another release). `tests/run-windows.ps1` does
the same for the PowerShell port with two throw-away clusters, in PowerShell 7 and Windows PowerShell
5.1. A changed rule in this document needs a changed case there.
