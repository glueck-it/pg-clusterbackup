#!/usr/bin/env bash
#
# pg_clusterbackup 1.9.1 (bash port)
# Backs up every database of every running PostgreSQL cluster/instance on the host into
# separate files. Don't edit the defaults here — create an ini file instead.
# Full behavior contract: see SPEC.md. Changes: see CHANGELOG.md.
#
# usage sample:
#   ./pg_clusterbackup.sh --ini-write
#   ./pg_clusterbackup.sh -D /backup/folder --email mail@to.me
#
# Errors are handled explicitly (checked exit codes -> fatal()) rather than via `set -e`,
# which is unreliable inside functions/conditionals for a script this size.
# Requires bash 4.4+ (`wait -n`, name references, empty arrays under `set -u`).
set -uo pipefail

VERSION="1.9.1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DEBUG_LOG=1
DEBUG_TERSE=2
DEBUG_VERBOSE=3

declare -A SETTINGS=() CLI=()
PGDATA_GLOBS=()
LOG_LINES=()
REAPED=()           # result of reap_jobs
MANIFEST=()         # databases of the current cluster: <raw size>:<dump size>:<status>:<name>
AS_POSTGRES=()      # command prefix that runs a program as the system user postgres
ACTION="backup"
INI_FILE=""
LOGFILE=""
RUN_DIR=""          # private scratch directory of this run (messages and logs of child processes)
DUMP_DIR=""         # temp directory of the cluster that is being backed up
IS_WORKER=0         # 1 inside a background job that backs up one cluster (-C)

# ---------- logging / lock / helpers ----------

is_dry_run() { [[ "${SETTINGS[dry_run]}" == "1" ]]; }

log() {
  local txt="$1" level="${2:-0}" cluster="${3:-}" prefix="" line
  (( SETTINGS[debug_level] >= level )) || return 0
  is_dry_run && prefix="[DRY-RUN] "
  [[ -n "$cluster" ]] && prefix+="[${cluster}] "
  line="$(date '+%Y-%m-%d %H:%M:%S') ${prefix}${txt}"
  LOG_LINES+=("$line")
  # A worker hands its lines to the main process on stdout; a dry run shows them on the terminal.
  if (( IS_WORKER )) || is_dry_run; then printf '%s\n' "$line"; fi
  if [[ -n "$LOGFILE" ]] && ! is_dry_run; then printf '%s\n' "$line" >> "$LOGFILE"; fi
}

# Logs what a program wrote to stderr (collected in a file).
log_messages() {
  local line
  while IFS= read -r line; do log "$line" 0 "$2"; done < "$1"
}

fatal() {
  log "FATAL: $1"
  # The main process reports for its workers: one mail, one ping.
  (( IS_WORKER )) && exit 1
  printf 'FATAL: %s\n' "$1" >&2
  ping_webhook "fail" "$1"
  send_mail "🟥 failed"
  exit 1
}

usage_error() {
  printf 'pg_clusterbackup: %s (see --help)\n' "$1" >&2
  exit 2
}

# Also after a failure: a partial dump could fill the temp directory and block all following runs.
cleanup() {
  [[ -z "$DUMP_DIR" ]] || rm -rf -- "$DUMP_DIR"
  (( IS_WORKER )) || rm -rf -- "${RUN_DIR:?}"
}

make_dir() {
  is_dry_run || [[ -d "$1" ]] || mkdir -p "$1" || fatal "Cannot create directory $1"
}

# The per-cluster temp dir is written by pg_dump/pg_dumpall running as postgres, so it must belong to
# postgres. An existing one is never reused: it is a leftover of an aborted run, or another user has
# planted it in a shared tempdir like /tmp to read the dumps — see SPEC.md "Per-cluster temp isolation".
make_dump_dir() {
  local dir="${1:?}"
  is_dry_run && return 0
  rm -rf -- "$dir"
  mkdir -m 0700 -- "$dir" || fatal "Cannot create temp dir ${dir}"
  DUMP_DIR="$dir"
  (( EUID != 0 )) || chown -h postgres: "$dir" || fatal "Cannot hand temp dir ${dir} over to user postgres"
}

# Moves a dump to its final place. Across filesystems this is a copy: under its own name first, so that a
# full disk cannot destroy a good dump of the same day.
move_file() {
  mv -f -- "$1" "$2.part" && mv -f -- "$2.part" "$2" && return 0
  rm -f -- "$2.part"
  return 1
}

ping_webhook() {
  local endpoint="$1" msg="${2:-}" url="${SETTINGS[ping_url]}" error
  local -a post=()
  if [[ -z "$url" ]] || is_dry_run; then return 0; fi
  url="${url%/}${endpoint:+/${endpoint}}"
  [[ -n "$msg" ]] && post=(-H "Content-Type: text/plain" --data-binary "$msg")
  error="$(curl -fsS -m 10 -o /dev/null "${post[@]}" --url "$url" 2>&1)" || log "Ping ${endpoint:-success} failed: ${error}"
}

format_bytes() {
  LC_ALL=C awk -v b="$1" 'BEGIN { split("B KB MB GB TB", unit); for (i = 1; b >= 1024 && i < 5; i++) b /= 1024; printf "%.2f %s", b, unit[i] }'
}

check_disk_space() {
  local min_gb="${SETTINGS[min_free_space_gb]}" dir check_path available_kb
  (( min_gb > 0 )) || return 0

  for dir in "${SETTINGS[backupdir]}" "${SETTINGS[tempdir]}"; do
    check_path="$dir"
    while [[ ! -d "$check_path" ]]; do check_path="$(dirname "$check_path")"; done
    available_kb="$(df -Pk "$check_path" | awk 'NR==2 {print $4}')" || fatal "Cannot determine free disk space on ${dir}"
    log "Checking free disk space on ${dir} (${check_path}): $(format_bytes $(( available_kb * 1024 )))" "$DEBUG_VERBOSE"
    (( available_kb >= min_gb * 1048576 )) \
      || fatal "Insufficient disk space on ${dir} (${check_path}): $(format_bytes $(( available_kb * 1024 ))) free, required: ${min_gb} GB"
  done
}

send_mail() {
  local status="$1" error
  is_dry_run && status="🟡 DRY-RUN"
  [[ -n "${SETTINGS[email]}" && ${#LOG_LINES[@]} -gt 0 ]] || return 0
  # sendmail comes with every MTA; the options of the various mail clients contradict each other.
  error="$({
    printf 'To: %s\n' "${SETTINGS[email]}"
    printf 'From: root@%s\n' "${SETTINGS[hostname]}"
    printf 'Subject: =?UTF-8?B?%s?=\n' "$(printf '%s' "${status} ${SETTINGS[hostname]} PG Backup Log" | base64 -w0)"
    printf 'MIME-Version: 1.0\nContent-Type: text/plain; charset=utf-8\n\n'
    printf '%s\n' "${LOG_LINES[@]}"
  } | /usr/sbin/sendmail -t -i 2>&1)" \
    || { log "Mail could not be sent: ${error}"; printf 'Mail could not be sent: %s\n' "$error" >&2; }
}

# One run per tempdir. The lock is held by the open file descriptor and ends with this process. For root it
# lies in /run: in a shared tempdir like /tmp any user could create the file first and block all backups.
acquire_lock() {
  is_dry_run && return 0
  local lockfile="${SETTINGS[tempdir]}/pg_clusterbackup.lock"
  if (( EUID == 0 )); then
    lockfile="${SETTINGS[tempdir]%/}"
    lockfile="/run/pg_clusterbackup${lockfile//\//_}.lock"
  fi
  exec 9>"$lockfile" || fatal "Cannot open lock file: ${lockfile}"
  flock -n 9 || fatal "Another backup run seems to be in progress (lock: ${lockfile})"
}

# Waits until at least one background job of the given map (pid => anything) has ended.
# REAPED then lists the ended ones as "<pid> <exit code>".
reap_jobs() {
  local -n job_map=$1
  local job_pid
  REAPED=()
  wait -n 2>/dev/null
  for job_pid in "${!job_map[@]}"; do
    kill -0 "$job_pid" 2>/dev/null && continue
    wait "$job_pid"
    REAPED+=("$job_pid $?")
  done
}

# ---------- ini file ----------

load_ini() {
  local line key val
  local quoted='^"([^"]*)"[[:space:]]*(;.*)?$'
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*([A-Za-z0-9_]+)(\[\])?[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[3]}"
    # Quotes are optional, a comment starting with ; may follow.
    if [[ "$val" =~ $quoted ]]; then
      val="${BASH_REMATCH[1]}"
    else
      val="${val%%;*}"
      val="${val%"${val##*[![:space:]]}"}"
    fi
    if [[ "$key" == "pgdata_globs" ]]; then
      PGDATA_GLOBS+=("$val")
    else
      SETTINGS[$key]="$val"
    fi
  done < "$1"
}

render_ini() {
  local key g
  for key in "${!SETTINGS[@]}"; do
    [[ "$key" == "dry_run" ]] || printf '%-20s = "%s"\n' "$key" "${SETTINGS[$key]}"
  done | sort
  for g in "${PGDATA_GLOBS[@]}"; do
    printf '%-20s = "%s"\n' "pgdata_globs[]" "$g"
  done
}

# ---------- cluster / instance discovery ----------

# Prints one line per cluster: version, name, running (0|1), port, socket directory (tab-separated).
detect_clusters() {
  if command -v pg_lsclusters >/dev/null; then
    pg_lsclusters -h -j | jq -r '.[] | [.version, .cluster, .running, .port, .socketdir] | @tsv'
  else
    scan_instances
  fi
}

scan_instances() {
  local pattern datadir running port socketdir
  local IFS=    # a pattern may contain spaces
  for pattern in "${PGDATA_GLOBS[@]}"; do
    for datadir in $pattern; do
      [[ -f "${datadir}/PG_VERSION" ]] || continue
      running=0 port="" socketdir=""
      if [[ -f "${datadir}/postmaster.pid" ]]; then
        running=1
        port="$(sed -n '4p' "${datadir}/postmaster.pid")"
        socketdir="$(sed -n '5p' "${datadir}/postmaster.pid")"
      fi
      printf '%s\t%s\t%s\t%s\t%s\n' "$(cat "${datadir}/PG_VERSION")" "main" "$running" "$port" "${socketdir%%,*}"
    done
  done
}

# ---------- backup ----------

# Removes generations beyond the newest -n complete ones. globals.sql is written last, so it marks a
# complete generation; what failed runs left behind must not push good backups out.
delete_cluster_backups() {
  local version="$1" cluster="$2" date="$3" complete=0 dir error
  local digit='[0-9]'
  local dates="${digit}${digit}${digit}${digit}${digit}${digit}${digit}${digit}"
  # In a dry run the generation of today is only planned.
  if is_dry_run && [[ ! -f "${SETTINGS[backupdir]}/${date}/${version}/${cluster}/globals.sql" ]]; then complete=1; fi
  while IFS= read -r dir; do
    if (( complete < SETTINGS[maxkeep] )); then
      [[ -f "${dir}/globals.sql" ]] && complete=$((complete + 1))
    elif is_dry_run; then
      log "would remove old backup directory ${dir}" "$DEBUG_TERSE" "$cluster"
    else
      log "removing ${dir}" "$DEBUG_TERSE" "$cluster"
      # The new backup is complete, so this does not fail the run.
      error="$(rm -rf -- "${dir:?}" 2>&1)" || log "Cannot remove old backup directory: ${error}" 0 "$cluster"
      rmdir -- "${dir%/*}" "${dir%/*/*}" 2>/dev/null
    fi
  done < <(find "${SETTINGS[backupdir]}/" -mindepth 3 -maxdepth 3 -type d -path "*/${dates}/${version}/${cluster}" 2>/dev/null | sort -r)
}

matches_any() {
  local name="$1" pattern
  local -a patterns
  IFS=',' read -ra patterns <<< "$2"
  for pattern in "${patterns[@]}"; do
    pattern="${pattern#"${pattern%%[![:space:]]*}"}"
    pattern="${pattern%"${pattern##*[![:space:]]}"}"
    # shellcheck disable=SC2053  # the right-hand side is a glob pattern
    [[ -n "$pattern" && "$name" == $pattern ]] && return 0
  done
  return 1
}

is_selected() {
  local db="$1" cluster="$2"
  if [[ "${SETTINGS[include_databases]}" == *[!,[:space:]]* ]] && ! matches_any "$db" "${SETTINGS[include_databases]}"; then
    log "Skipping database ${db} (not matching include_databases)" "$DEBUG_VERBOSE" "$cluster"
    return 1
  fi
  if matches_any "$db" "${SETTINGS[exclude_databases]}"; then
    log "Skipping database ${db} (matching exclude_databases)" "$DEBUG_LOG" "$cluster"
    return 1
  fi
}

json_string() {
  local s="${1//\\/\\\\}"
  printf '"%s"' "${s//\"/\\\"}"
}

render_manifest() {
  local version="$1" cluster="$2" date="$3" start_time="$4" duration="$5" globals_size="$6"
  local entry raw size status db separator=""
  printf '{\n'
  printf '  "version": "%s",\n' "$VERSION"
  printf '  "cluster": %s,\n' "$(json_string "$cluster")"
  printf '  "pg_version": "%s",\n' "$version"
  printf '  "date": "%s",\n' "$date"
  printf '  "hostname": %s,\n' "$(json_string "${SETTINGS[hostname]}")"
  printf '  "start_time": "%s",\n' "$start_time"
  printf '  "end_time": "%s",\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  printf '  "duration_seconds": %d,\n' "$duration"
  printf '  "status": "ok",\n'
  printf '  "databases": {'
  for entry in "${MANIFEST[@]}"; do
    raw="${entry%%:*}" entry="${entry#*:}"
    size="${entry%%:*}" entry="${entry#*:}"
    status="${entry%%:*}" db="${entry#*:}"
    printf '%s\n    %s: {\n' "$separator" "$(json_string "$db")"
    printf '      "raw_size_bytes": %d,\n' "$raw"
    printf '      "backup_file": %s,\n' "$(json_string "${db}.cus")"
    printf '      "backup_size_bytes": %d,\n' "$size"
    printf '      "status": "%s"\n    }' "$status"
    separator=","
  done
  printf '\n  },\n'
  printf '  "globals": {\n    "file": "globals.sql",\n    "size_bytes": %d\n  }\n}\n' "$globals_size"
}

backup_cluster() {
  local version="$1" cluster="$2" port="$3" socketdir="$4" date="$5"
  local path="${SETTINGS[backupdir]}/${date}/${version}/${cluster}"
  local clustertemp="${SETTINGS[tempdir]}/${version}_${cluster}"
  local messages="${RUN_DIR}/${version}_${cluster}.err"
  local -a connect=(-h "$socketdir" -p "$port")
  local start_time start_epoch
  start_time="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  start_epoch="$(date '+%s')"

  log "Starting backup Cluster: ${cluster}" 0 "$cluster"
  make_dir "$path"
  make_dump_dir "$clustertemp"

  # The size comes first because a database name may contain any character. Control characters become a
  # slash, which is refused below: one line per database, and no name can hide behind a line break.
  local sql="SELECT pg_database_size(datname) || '|' || regexp_replace(datname, '[[:cntrl:]]', '/', 'g') FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres' ORDER BY datname"
  local list line db
  list="$("${AS_POSTGRES[@]}" psql -X "${connect[@]}" -U postgres -d postgres -At -c "$sql" 2>"$messages")" \
    || { log_messages "$messages" "$cluster"; fatal "Error listing databases for cluster ${cluster}"; }
  log_messages "$messages" "$cluster"

  local -a databases=()
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    db="${line#*|}"
    is_selected "$db" "$cluster" || continue
    [[ "$db" != */* ]] || fatal "Database name \"${db}\" in cluster ${cluster} cannot be used as a file name, add it to exclude_databases"
    databases+=("$line")
  done <<< "$list"

  MANIFEST=()
  if [[ ${#databases[@]} -eq 0 ]]; then
    log 'No databases for backup!' 0 "$cluster"
  else
    dump_databases "$path" "$cluster" "$clustertemp" "${databases[@]}"
  fi

  log "Starting backup globals" "$DEBUG_LOG" "$cluster"
  if is_dry_run; then
    log "would dump globals to ${path}/globals.sql" "$DEBUG_LOG" "$cluster"
    log "would write ${path}/manifest.json" "$DEBUG_LOG" "$cluster"
  else
    "${AS_POSTGRES[@]}" pg_dumpall -g "${connect[@]}" -f "${clustertemp}/globals.sql" 2>"$messages" \
      || { log_messages "$messages" "$cluster"; fatal "Error dumping globals for cluster ${cluster}"; }
    log_messages "$messages" "$cluster"
    move_file "${clustertemp}/globals.sql" "${path}/globals.sql" || fatal "Failed to move ${clustertemp}/globals.sql to ${path}"
    render_manifest "$version" "$cluster" "$date" "$start_time" "$(( $(date '+%s') - start_epoch ))" "$(stat -c%s "${path}/globals.sql")" \
      > "${path}/manifest.json" || fatal "Cannot write ${path}/manifest.json"
    rm -rf -- "${clustertemp:?}"
    DUMP_DIR=""
  fi

  delete_cluster_backups "$version" "$cluster" "$date"
}

# Dumps the databases ("<raw size>|<name>") of one cluster, up to -j at the same time. Uses connect
# of backup_cluster and fills MANIFEST.
dump_databases() {
  local path="$1" cluster="$2" clustertemp="$3"
  shift 3
  local -a queue=("$@") compress=()
  local -A running=()     # pid => <file with messages>|<raw size>|<name>
  local failed="" raw db conninfo messages pid rc job

  if [[ "${SETTINGS[compression]}" =~ ^[0-9]+$ ]]; then
    compress=(-Z "${SETTINGS[compression]}")
  elif [[ -n "${SETTINGS[compression]}" ]]; then
    compress=("--compress=${SETTINGS[compression]}")
  fi

  while [[ ( ${#queue[@]} -gt 0 && -z "$failed" ) || ${#running[@]} -gt 0 ]]; do
    while [[ ${#queue[@]} -gt 0 && -z "$failed" && ${#running[@]} -lt ${SETTINGS[parallel_jobs]} ]]; do
      job="${queue[0]}"
      queue=("${queue[@]:1}")
      raw="${job%%|*}"
      db="${job#*|}"
      if is_dry_run; then
        log "would backup Database: ${db} (raw size: $(format_bytes "$raw")) to ${path}/${db}.cus" 0 "$cluster"
        continue
      fi
      log "Starting backup Database: ${db} (raw size: $(format_bytes "$raw"))" 0 "$cluster"
      # As a quoted connection string, a name like "-x" or "host=..." stays a name.
      conninfo="${db//\\/\\\\}"
      conninfo="dbname='${conninfo//\'/\\\'}'"
      messages="$(mktemp -p "$RUN_DIR")"
      "${AS_POSTGRES[@]}" pg_dump -c "${connect[@]}" "${compress[@]}" -F "${SETTINGS[format]}" -f "${clustertemp}/${db}.cus" -d "$conninfo" \
        2>"$messages" &
      running[$!]="${messages}|${job}"
    done
    [[ ${#running[@]} -gt 0 ]] || continue

    reap_jobs running
    for job in "${REAPED[@]}"; do
      read -r pid rc <<< "$job"
      job="${running[$pid]}"
      unset "running[$pid]"
      log_messages "${job%%|*}" "$cluster"
      job="${job#*|}"
      db="${job#*|}"
      if [[ $rc -ne 0 ]]; then
        failed="Error dumping database ${db}"
      elif ! move_file "${clustertemp}/${db}.cus" "${path}/${db}.cus"; then
        failed="Failed to move ${clustertemp}/${db}.cus to ${path}"
      else
        MANIFEST+=("${job%%|*}:$(stat -c%s -- "${path}/${db}.cus"):ok:${db}")
      fi
    done
  done

  [[ -z "$failed" ]] || fatal "$failed"
}

backup_all() {
  local date clusters line version cluster running port socketdir
  local -a queue=()
  local -A seen=()
  cd "${SETTINGS[tempdir]}" || fatal "Cannot use tempdir ${SETTINGS[tempdir]}, does it exist?"
  acquire_lock
  ping_webhook "start"
  is_dry_run && log 'Running in DRY-RUN mode — no actual dumps or deletions will be performed.'
  check_disk_space

  clusters="$(detect_clusters 2>"${RUN_DIR}/detect.err")" \
    || { log_messages "${RUN_DIR}/detect.err" ""; fatal "Cannot list the PostgreSQL clusters"; }
  while IFS=$'\t' read -r version cluster running port socketdir; do
    if [[ "$running" == "1" ]]; then
      # Both would be written to the same directory.
      [[ -z "${seen["${version}/${cluster}"]:-}" ]] \
        || fatal "Two running clusters are named ${version}/${cluster} (ports ${seen["${version}/${cluster}"]} and ${port}), exclude one with pgdata_globs"
      seen["${version}/${cluster}"]="$port"
      queue+=("${version}"$'\t'"${cluster}"$'\t'"${port}"$'\t'"${socketdir}")
    elif [[ -n "$version" ]]; then
      log "Cluster: ${cluster} not running!" "$DEBUG_LOG"
    fi
  done < <(sort -u <<< "$clusters")    # two globs may find the same data directory
  [[ ${#queue[@]} -gt 0 ]] || fatal 'No running cluster found'

  date="$(date '+%Y%m%d')"
  if (( SETTINGS[parallel_clusters] == 1 || ${#queue[@]} <= 1 )) || is_dry_run; then
    for line in "${queue[@]}"; do
      IFS=$'\t' read -r version cluster port socketdir <<< "$line"
      backup_cluster "$version" "$cluster" "$port" "$socketdir" "$date"
    done
  else
    backup_clusters_parallel "$date" "${queue[@]}"
  fi

  ping_webhook ""
  send_mail "🟢 OK"
}

backup_clusters_parallel() {
  local date="$1" version cluster port socketdir pid rc job failed=""
  shift
  local -a queue=("$@") lines
  local -A running=()     # pid => <version>_<cluster>

  while [[ ( ${#queue[@]} -gt 0 && -z "$failed" ) || ${#running[@]} -gt 0 ]]; do
    while [[ ${#queue[@]} -gt 0 && -z "$failed" && ${#running[@]} -lt ${SETTINGS[parallel_clusters]} ]]; do
      IFS=$'\t' read -r version cluster port socketdir <<< "${queue[0]}"
      queue=("${queue[@]:1}")
      ( IS_WORKER=1; trap cleanup EXIT; backup_cluster "$version" "$cluster" "$port" "$socketdir" "$date" ) > "${RUN_DIR}/${version}_${cluster}.log" &
      running[$!]="${version}_${cluster}"
    done

    reap_jobs running
    for job in "${REAPED[@]}"; do
      read -r pid rc <<< "$job"
      mapfile -t lines < "${RUN_DIR}/${running[$pid]}.log"
      LOG_LINES+=("${lines[@]}")
      [[ $rc -eq 0 ]] || failed="Error backing up cluster ${running[$pid]}"
      unset "running[$pid]"
    done
  done

  [[ -z "$failed" ]] || fatal "$failed"
}

# ---------- config / cli ----------

# Defaults, then the ini file, then the command line.
apply_config() {
  local key
  SETTINGS=(
    [hostname]="$(hostname)" [backupdir]="/data/backup/postgresql" [tempdir]="/tmp" [logdir]="" [email]=""
    [maxkeep]=7 [format]="c" [debug_level]=1 [parallel_jobs]=1 [parallel_clusters]=1 [compression]=""
    [exclude_databases]="" [include_databases]="" [ping_url]="" [min_free_space_gb]=0
    [dry_run]=0
  )
  INI_FILE="${CLI[ini_file]:-${SCRIPT_DIR}/pg_clusterbackup.ini}"
  if [[ -f "$INI_FILE" ]]; then
    load_ini "$INI_FILE"
  elif [[ -n "${CLI[ini_file]:-}" && "$ACTION" != "ini-write" ]]; then
    usage_error "ini file not found: ${INI_FILE}"
  fi
  unset 'CLI[ini_file]'
  for key in "${!CLI[@]}"; do SETTINGS[$key]="${CLI[$key]}"; done

  [[ -n "${SETTINGS[logdir]}" ]] || SETTINGS[logdir]="${SETTINGS[backupdir]}"
  [[ ${#PGDATA_GLOBS[@]} -gt 0 ]] || PGDATA_GLOBS=('/var/lib/pgsql/data' '/var/lib/pgsql/*/data')
}

# Prints the first invalid setting, if there is one.
invalid_setting() {
  local key
  for key in maxkeep parallel_jobs parallel_clusters; do
    [[ "${SETTINGS[$key]}" =~ ^[1-9][0-9]{0,8}$ ]] || { echo "${key} must be a number from 1: ${SETTINGS[$key]}"; return; }
  done
  for key in debug_level min_free_space_gb; do
    [[ "${SETTINGS[$key]}" =~ ^(0|[1-9][0-9]{0,8})$ ]] || { echo "${key} must be a number from 0: ${SETTINGS[$key]}"; return; }
  done
  for key in backupdir tempdir logdir; do
    [[ "${SETTINGS[$key]}" == /* ]] || { echo "${key} must be an absolute path: ${SETTINGS[$key]}"; return; }
  done
  [[ "${SETTINGS[dry_run]}" == [01] ]] || { echo "dry_run must be 0 or 1: ${SETTINGS[dry_run]}"; return; }
  [[ "${SETTINGS[format]}" == [ctp] ]] || echo "format must be c, t or p: ${SETTINGS[format]}"
}

parse_args() {
  local opt value has_value key
  while [[ $# -gt 0 ]]; do
    opt="$1" value="" has_value=0
    shift
    if [[ "$opt" =~ ^(--[a-z-]+|-[A-Za-z])=(.*)$ ]]; then
      opt="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}" has_value=1
    fi
    case "$opt" in
      --help)          ACTION="help"; continue ;;
      --ini-write)     ACTION="ini-write"; continue ;;
      --ini-show)      ACTION="ini-show"; continue ;;
      -N|--dry-run)    CLI[dry_run]=1; continue ;;
      -i)              key=ini_file ;;
      -h)              key=hostname ;;
      -D)              key=backupdir ;;
      -T)              key=tempdir ;;
      -L)              key=logdir ;;
      -F)              key=format ;;
      -d)              key=debug_level ;;
      -n)              key=maxkeep ;;
      -j)              key=parallel_jobs ;;
      -C)              key=parallel_clusters ;;
      -Z|--compress)   key=compression ;;
      --exclude)       key=exclude_databases ;;
      --include)       key=include_databases ;;
      --ping-url)      key=ping_url ;;
      --email)         key=email ;;
      *)               usage_error "unknown option: ${opt}" ;;
    esac
    if (( ! has_value )); then
      [[ $# -gt 0 ]] || usage_error "option ${opt} needs a value"
      value="$1"
      shift
    fi
    CLI[$key]="$value"
  done
}

usage() {
  cat <<TXT
pg_clusterbackup ${VERSION}
----------------------------------------------------------------------------------------------
Backup all PostgreSQL Databases from all running Clusters.

Author: Frank Glück (https://dozent.net)
Create pg_clusterbackup.ini with settings to override defaults
You can combine --ini-write with other options to generate an ini file with those values

--help         shows this page
--ini-write    write ini file with current settings [${INI_FILE}]
--ini-show     shows ini file with current settings
--email        recipient for log
--exclude      comma-separated glob patterns of databases to exclude
--include      comma-separated glob patterns of databases to include
--ping-url     healthcheck ping URL (start/fail/ok)
--compress, -Z compression spec/level for pg_dump (e.g. 6 or zstd:3)
--dry-run, -N  simulate run without dumping or deleting files

-i      path and filename for ini file
-h      hostname (default is system hostname)
-d      debug level 0=basic, 1=log (default), 2=terse, 3=verbose

Folders
-D     backup dir
-T     temp dir     [${SETTINGS[tempdir]}]
-L     log dir      [${SETTINGS[logdir]}] (default: backup dir)

Backup settings
-F     dump format (c|t|p)
-n     max number of backup generations to keep
-j     max concurrent pg_dump processes per cluster (default 1)
-C     max concurrent cluster backups (default 1)
TXT
}

main() {
  local invalid
  umask 0077
  parse_args "$@"
  apply_config
  invalid="$(invalid_setting)"

  case "$ACTION" in
    help)     usage; exit 0 ;;
    ini-show) render_ini; exit 0 ;;
    ini-write)
      [[ -z "$invalid" ]] || usage_error "$invalid"
      render_ini > "$INI_FILE" || exit 1
      echo "ini file written to ${INI_FILE}"
      exit 0 ;;
  esac

  if [[ -n "$invalid" ]]; then
    SETTINGS[debug_level]=1
    fatal "Invalid setting: ${invalid}"
  fi
  make_dir "${SETTINGS[logdir]}"
  LOGFILE="${SETTINGS[logdir]}/pg_backupcluster.log"

  # Dumps are written by postgres and then moved, which only root and postgres itself can do.
  if [[ "$(id -un)" != "postgres" ]]; then
    AS_POSTGRES=(sudo -u postgres)
    (( EUID == 0 )) || is_dry_run || fatal "Run this script as root or as user postgres"
  fi
  RUN_DIR="$(mktemp -d)" || fatal "Cannot create a temporary directory"
  trap cleanup EXIT

  backup_all
}

main "$@"
