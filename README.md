# pg-clusterbackup

Backs up **every database of every running PostgreSQL cluster/instance** on Debian/Ubuntu,
RHEL-family (CentOS/Rocky/Alma), or Windows in one scheduled job — no manual per-cluster,
per-database configuration needed. Detects instances via `pg_lsclusters`, Windows services, or by
scanning data directories directly, whichever applies; dumps each database individually (so
single databases can be restored without touching the rest), dumps globals separately, rotates
old generations, and mails you the result.

Not included: the maintenance database `postgres` and template databases. If you keep your own tables in
`postgres`, back it up separately.

Available as **PHP** (`php/`), **Bash** (`bash/`), and **PowerShell** (`powershell/`)
implementations, kept behaviorally identical per [SPEC.md](SPEC.md).

Maintained by [Frank Glück](https://dozent.net) — database consultant, developer, and trainer.

## Why

Most PostgreSQL backup scripts assume a single cluster and a fixed list of databases. On hosts
running several PostgreSQL major versions / clusters side by side (a common Debian/Ubuntu setup
via `postgresql-common`), that means hand-maintaining the database list per cluster. This script
instead asks the OS what's actually running and backs up all of it — new databases and new
clusters are picked up automatically on the next run.

## Requirements

- Debian/Ubuntu with `postgresql-common` (provides `pg_lsclusters`), RHEL/CentOS/Rocky/Alma with
  PostgreSQL from the distro package or a PGDG `postgresqlNN-server` package, or Windows with
  PostgreSQL installed as a service (EDB installer, Chocolatey, ...)
- PHP CLI 8.0+ (for `php/`), Bash 4.4+ with `flock`, `curl` for `ping_url`, and — only when
  `pg_lsclusters` is present — `jq` (for `bash/`), or PowerShell 5.1+/7+ (for `powershell/`)
- Linux: an MTA that provides `/usr/sbin/sendmail` (postfix, exim, msmtp-mta, ...) to send mail
- Linux: run it as root (typically via cron, needs `sudo`) or as the system user `postgres`. Windows: no `sudo` equivalent — configure `pg_hba.conf`/credentials so the running user
  can connect as the `postgres` role via `localhost`.
- Windows only: an `smtp_server` ini setting to send mail (there's no local MTA to fall back to)
- Enough free space on the backup destination and in `tempdir` (often a RAM disk if it is `/tmp`; use
  e.g. `/var/tmp` for large databases); both may be on different filesystems. On Linux `tempdir` must
  exist and be accessible for `postgres`, so don't put it below the backup directory

On RHEL-family hosts without `pg_lsclusters`, and on Windows for non-service/portable installs,
data directories are found via the `pgdata_globs` setting (Linux default: `/var/lib/pgsql/data`,
`/var/lib/pgsql/*/data`; Windows default: `C:\Program Files\PostgreSQL\*\data`) — override it in
the ini file for non-standard locations. See [SPEC.md](SPEC.md) for how discovery works on each
platform.

## Install

Using 1.8.1 or older? Without an `email` setting, these versions mail their log (host name, database
names) to the author. Please update or set `email`. If you
created your ini file with `--ini-write`, check it for `email = "monitor@ibou.net"`: that entry stays active
after an update.

Just want the script, no repo clutter? Download the single file, pinned to a release tag —
pick PHP, Bash, or PowerShell:

```sh
curl -O https://raw.githubusercontent.com/glueck-it/pg-clusterbackup/v1.9.1/php/pg_clusterbackup.php
chmod +x pg_clusterbackup.php
```

```sh
curl -O https://raw.githubusercontent.com/glueck-it/pg-clusterbackup/v1.9.1/bash/pg_clusterbackup.sh
chmod +x pg_clusterbackup.sh
```

```powershell
Invoke-WebRequest https://raw.githubusercontent.com/glueck-it/pg-clusterbackup/v1.9.1/powershell/pg_clusterbackup.ps1 -OutFile pg_clusterbackup.ps1
```

Or clone the full repo (includes examples, SPEC.md, CHANGELOG.md):

```sh
git clone https://github.com/glueck-it/pg-clusterbackup.git
cd pg-clusterbackup/php    # or: cd pg-clusterbackup/bash, cd pg-clusterbackup/powershell
chmod +x pg_clusterbackup.*
```

## Quick start

All three implementations take equivalent options (see SPEC.md for the exact PowerShell naming
differences) — examples below use the PHP one, swap in `pg_clusterbackup.sh` or
`pg_clusterbackup.ps1` for the other ports.

```sh
# see all options
./pg_clusterbackup.php --help

# write your settings to an ini file once (-j 4: 4 databases concurrently, -C 2: 2 clusters concurrently)
./pg_clusterbackup.php -D /data/backup/postgresql --email you@example.com -n 14 -j 4 -C 2 --ini-write

# from then on, just run it (e.g. from cron) — it reads the ini file
./pg_clusterbackup.php
```

Example crontab entry (daily at 02:30):

```
30 2 * * * root /opt/pg-clusterbackup/pg_clusterbackup.php
```

PowerShell equivalent (long option names instead of `--double-dash`, see Options below):

```powershell
.\pg_clusterbackup.ps1 -D C:\Backup\PostgreSQL -Email you@example.com -MaxKeep 14 -Jobs 4 -ParallelClusters 2 -IniWrite
.\pg_clusterbackup.ps1
```

Register it as a Scheduled Task for unattended daily runs (`Register-ScheduledTask` or the Task
Scheduler GUI).

An example ini file is in [examples/pg_clusterbackup.ini.example](examples/pg_clusterbackup.ini.example).

## Options

| Short | Long          | Meaning                                              | Default                    |
|-------|---------------|-------------------------------------------------------|-----------------------------|
| `-i`  |               | path to ini file                                      | `<script-dir>/pg_clusterbackup.ini` |
| `-h`  |               | hostname used in mail subject and manifest            | system hostname             |
| `-D`  |               | backup root directory                                 | `/data/backup/postgresql`   |
| `-T`  |               | temp directory for in-progress dumps                  | `/tmp`                      |
| `-L`  |               | log directory                                         | same as `-D`                |
| `-F`  |               | `pg_dump` format: `c` (custom), `t` (tar), `p` (plain) | `c`                          |
| `-d`  |               | debug level: `0` basic (progress and errors), `1` log, `2` terse, `3` verbose | `1`                          |
| `-n`  |               | number of complete daily generations to keep          | `7`                          |
| `-j`  |               | max concurrent `pg_dump` processes per cluster        | `1`                          |
| `-C`  |               | max concurrent cluster backups                        | `1`                          |
| `-Z`  | `--compress`  | compression level / spec for `pg_dump` (e.g. `6`, `zstd:3`) | pg_dump default         |
| `-N`  | `--dry-run`   | simulate run without dumping or deleting files        | off                          |
|       | `--exclude`   | comma-separated glob list of databases to skip (case-sensitive) | none                         |
|       | `--include`   | comma-separated glob list of databases to include (case-sensitive) | none                         |
|       | `--ping-url`  | healthcheck URL (sends `/start`, `/fail` with the error message, and OK) | none                         |
|       | `--email`     | mail recipient for the run log                        | none                         |
|       | `--ini-write` | persist current settings (incl. any flags above) to the ini file | |
|       | `--ini-show`  | print current effective settings in ini format        |                              |
|       | `--help`      | show usage                                            |                              |

Additional ini settings without dedicated short flags:
- `exclude_databases = "test_*,*_tmp"` (comma-separated globs)
- `include_databases = "prod_*,analytics"` (comma-separated globs)
- `min_free_space_gb = "20"` (aborts if free space on `backupdir`/`tempdir` is below threshold)
- `compression = "6"` or `compression = "zstd:3"`
- `ping_url = "https://hc-ping.com/..."`

PowerShell uses the same short flags except debug level (`-DebugLevel`/`-dl` instead of `-d`,
since PowerShell parameter names are case-insensitive and can't tell `-D` and `-d` apart),
`-ParallelClusters` (alias `-cj` or `-C`), `-Compression` (alias `-Z`), `-DryRun` (alias `-WhatIf`),
`-ExcludeDatabases`, `-IncludeDatabases`, `-PingUrl`, and
full names instead of `--double-dash` for the flag-only options (`-Help`, `-IniWrite`,
`-IniShow`, `-Email`). See [SPEC.md](SPEC.md) for the exact mapping and the full behavior
contract for all three ports.

## What it produces

```
<backupdir>/<YYYYMMDD>/<pg-version>/<cluster-name>/<database>.cus
<backupdir>/<YYYYMMDD>/<pg-version>/<cluster-name>/globals.sql
<backupdir>/<YYYYMMDD>/<pg-version>/<cluster-name>/manifest.json
```

Restore a single database:

```sh
pg_restore -h <socketdir> -p <port> -d <database> <backupdir>/<date>/<version>/<cluster>/<database>.cus
```

## Safety features

- Exclusive lock file (or lock-file-equivalent handle on Windows) — an overlapping scheduled run
  refuses to start instead of corrupting temp files
- Old generations of a cluster are deleted only *after* the backup of that cluster has succeeded; what
  failed runs left behind doesn't count as a generation, and directories not named `YYYYMMDD` are left
  alone
- A failed backup ends with exit code 1 and, if configured, one mail and one failure ping; log and mail
  contain the message of `pg_dump`. After the first error no further databases or clusters are started.
  A run that finds no running cluster is a failure as well
- Programs are started with an argument list, not through a shell command line, and a database name like
  `-x` is not read as an option
- Temp-to-backup moves work across filesystem/drive boundaries
- On Linux, dumps are written with a restrictive `umask` into a subdirectory of `tempdir` that is created
  anew for each cluster and accessible only to `postgres` and root

On Windows the backup and the temp directory inherit the permissions of their parent. Both hold the dumps
and `globals.sql` with password hashes, so restrict access to them.

## Tests

`tests/run-linux.sh` (Docker) and `tests/run-windows.ps1` run all three ports against real, throw-away
PostgreSQL clusters.

## Related Tools

- **[pg-clusterbackup product page](https://dozent.net/produkte/pg-clusterbackup)** (German) — overview of the tool on dozent.net.
- **[PostgreSQL Konfigurator](https://dozent.net/produkte/postgresql-konfigurator)** — A web-based tool to generate optimized, hardware-tailored `postgresql.conf` configurations (memory sizing, connection limits, checkpoint, and WAL tuning).

## License & Disclaimer

MIT — see [LICENSE](LICENSE).

> [!WARNING]
> **Important: Backups & Restore Verification / Disclaimer**  
> A backup is only a real backup once the restore has been successfully verified. Always perform regular, independent test restores on a separate staging or test system. This software is provided free of charge under the MIT License ("as is"). The author accepts no liability for data loss, incomplete backups, or downtime. Liability for intent and gross negligence, for injury to life, body or health, and under mandatory product liability law remains unaffected.  
> 
> *Wichtiger Hinweis zu Backups & Restore-Tests: Ein Backup ist erst dann ein Backup, wenn die Rücksicherung erfolgreich getestet wurde. Führen Sie in regelmäßigen Abständen eigenverantwortliche Test-Restores auf einem separaten Staging- oder Testsystem durch. Die Software wird unentgeltlich unter MIT-Lizenz („as is“) bereitgestellt. Der Autor übernimmt keine Haftung für Datenverluste, unvollständige Sicherungen oder Ausfallzeiten. Die Haftung für Vorsatz und grobe Fahrlässigkeit, für Schäden aus der Verletzung von Leben, Körper oder Gesundheit sowie nach zwingendem Produkthaftungsrecht bleibt unberührt.*

## About the author

Built and maintained by **Frank Glück** ([Glück IT](https://dozent.net)) — a consultant,
developer, and trainer working with databases and programming languages. A lot of my current
project work is migrating databases to PostgreSQL from
[Oracle](https://dozent.net/seminare/postgresql/migration/migration-von-oracle-zu-postgresql),
[SQL Server](https://dozent.net/seminare/postgresql/migration/postgresql-migration-von-sql-server),
[DB2](https://dozent.net/seminare/postgresql/migration/postgresql-migration-von-db2),
[Informix](https://dozent.net/seminare/postgresql/migration/postgresql-migration-von-informix),
[Sybase](https://dozent.net/seminare/postgresql/migration/postgresql-migration-von-sybase), or
[MS Access](https://dozent.net/seminare/postgresql/migration/postgresql-migration-von-ms-access),
plus data analysis work that isn't limited to PostgreSQL.

- Need help with PostgreSQL itself, a migration, or backup strategy? [Get in touch](https://dozent.net).
- I also run seminars (German) on [PostgreSQL administration](https://dozent.net/seminare/postgresql/postgresql-administration),
  [performance tuning](https://dozent.net/seminare/postgresql/postgresql-performance-tuning),
  [PL/pgSQL](https://dozent.net/seminare/postgresql/plpgsql-programmierung), SQL Server (T-SQL/SSRS/SSAS),
  [PHP](https://dozent.net/seminare/programmieren/php/), JS, and other web technologies.
- I'm also building [Inside Filings](https://inside-filings.com/news) — tracking notable insider,
  congressional/White House, and 13F fund moves extracted from SEC filings.
