#!/usr/bin/env bash
# Test cases for the Linux ports, run by tests/run-linux.sh inside its container against two real
# clusters. Usage: cases.sh bash|php
set -uo pipefail

# The cases create databases, replace sendmail and delete directories: containers only.
[[ -e /.dockerenv ]] || { echo "cases.sh runs only inside the test container, see run-linux.sh" >&2; exit 2; }

PORT="$1"
WORK=/work
B=/work/backup
T=/work/tmp
MAILBOX=/work/mail
PINGS=/work/pings
PING_URL=http://127.0.0.1:8099
RC=0
OUT=""
FAILED=0
TOTAL=0

# ---------- test host ----------

setup_host() {
  mkdir -p "$WORK" /opt/pgcb
  chmod 755 "$WORK"
  case "$PORT" in
    bash) cp /repo/bash/pg_clusterbackup.sh /opt/pgcb/run ;;
    php)  cp /repo/php/pg_clusterbackup.php /opt/pgcb/run; sed -i '1s|.*|#!/usr/bin/env php|' /opt/pgcb/run ;;
    *)    echo "unknown port: $PORT" >&2; exit 2 ;;
  esac
  chmod 755 /opt/pgcb/run

  # Local MTA stand-in: appends every message to one file.
  printf '#!/bin/sh\n{ echo "=== MAIL $*"; cat; echo; } >> %s\n' "$MAILBOX" > /usr/sbin/sendmail
  chmod 755 /usr/sbin/sendmail
  useradd -m mallory

  # Healthcheck stand-in: logs method and path, answers 404 below /missing.
  cat > "$WORK/pingd.py" <<'PY'
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def reply(self):
        self.rfile.read(int(self.headers.get('Content-Length') or 0))
        with open(sys.argv[1], 'a') as f: f.write(f"{self.command} {self.path}\n")
        self.send_response(404 if self.path.startswith('/missing') else 200); self.end_headers()
    do_GET = do_POST = reply
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(('127.0.0.1', 8099), H).serve_forever()
PY
  python3 "$WORK/pingd.py" "$PINGS" &

  VERSION="$(find /usr/lib/postgresql -mindepth 1 -maxdepth 1 -printf '%f\n' | sort -n | tail -1)"
  [[ -d "/etc/postgresql/$VERSION/main" ]] || pg_createcluster "$VERSION" main >/dev/null
  pg_createcluster "$VERSION" second >/dev/null
  pg_ctlcluster "$VERSION" main start
  pg_ctlcluster "$VERSION" second start
  sql -c 'CREATE DATABASE app' -c 'CREATE DATABASE "Test_One"' -c 'CREATE DATABASE test_two'
  sql -d app -c 'CREATE TABLE t AS SELECT generate_series(1,1000) AS id'
  sql -p 5433 -c 'CREATE DATABASE shop'
}

reset() {
  rm -rf /work/backup /work/disk /work/tmp /work/never /tmp/[0-9]*_main /tmp/[0-9]*_second
  rm -f /opt/pgcb/pg_clusterbackup.ini /tmp/pg_clusterbackup.lock /etc/planted
  mkdir -m 1777 "$T"
  : > "$MAILBOX"
  : > "$PINGS"
}

# run [options]: runs the port, sets RC and OUT
run() { OUT="$(cd / && timeout 90 /opt/pgcb/run "$@" 2>&1 </dev/null)"; RC=$?; }
backup() { run -D "$B" -T "$T" --email ops@example.com "$@"; }

TODAY="$(date +%Y%m%d)"
dir() { echo "$B/$TODAY/$VERSION/$1"; }
generation() { mkdir -p "$B/$1/$VERSION/main"; [[ "${2:-}" == incomplete ]] || touch "$B/$1/$VERSION/main/globals.sql"; }
mails() { grep -c '^=== MAIL' "$MAILBOX"; }
sql() { sudo -u postgres psql -qXAt "$@"; }

# ---------- assertions ----------

check() {
  local what="$1"; shift
  TOTAL=$((TOTAL + 1))
  if "$@" >/dev/null 2>&1; then
    echo "ok    $PORT: $what"
  else
    FAILED=$((FAILED + 1))
    echo "FAIL  $PORT: $what"
  fi
}
not() { ! "$@"; }
ok() { [[ $RC -eq 0 ]]; }
fails() { [[ $RC -ne 0 && $RC -ne 124 ]]; }   # 124: timeout
said() { grep -qi -- "$1" <<< "$OUT"; }
mailed() { grep -qi -- "$1" "$MAILBOX"; }
pinged() { [[ "$(tr '\n' ' ' < "$PINGS")" == "$1" ]]; }
all_dumped() { [[ -s "$(dir main)/app.cus" && -s "$(dir main)/Test_One.cus" && -s "$(dir second)/shop.cus" ]]; }

# ---------- cases ----------

setup_host

reset; backup --ping-url "$PING_URL/id"
check 'full run succeeds' ok
check 'dumps every database of both clusters' all_dumped
check 'dumps globals' [ -s "$(dir main)/globals.sql" -a -s "$(dir second)/globals.sql" ]
sql -c 'CREATE DATABASE restored'
pg_restore -f - "$(dir main)/app.cus" | grep -v '^DROP' | sql -d restored
check 'dump can be restored' [ "$(sql -d restored -c 'SELECT count(*) FROM t')" = 1000 ]
sql -c 'DROP DATABASE restored'
check 'manifest is valid and complete' jq -e '.status == "ok" and .databases.app.backup_size_bytes > 0 and (.databases | length) == 3 and .globals.size_bytes > 0' "$(dir main)/manifest.json"
check 'temp dir is cleaned up' not compgen -G "$T/*_*/"
check 'mails one report' [ "$(mails)" -eq 1 ]
check 'report contains the log' mailed '\[main\] Starting backup Database: app'
check 'pings start and success' pinged 'GET /id/start GET /id '

reset; backup -j 3 -C 2 --ping-url "$PING_URL/id"
check 'parallel: succeeds' ok
check 'parallel: command line settings reach the workers' all_dumped
check 'parallel: report contains the log of the first cluster' mailed '\[main\] Starting backup Database: app'
check 'parallel: report contains the log of the second cluster' mailed '\[second\] Starting backup Database: shop'
check 'parallel: pings start and success' pinged 'GET /id/start GET /id '

reset; printf 'backupdir = "%s"\ntempdir = "%s"\nparallel_clusters = "2"\n' "$B" "$T" > "$WORK/custom.ini"
run -i "$WORK/custom.ini"
check 'parallel: ini file given with -i reaches the workers' all_dumped

# A database that cannot be dumped: a column of its only table has an unknown type.
sql -p 5433 -c 'CREATE DATABASE broken'
sql -p 5433 -d broken -c 'CREATE TABLE x(i int)' -c 'SET allow_system_table_mods = on' \
  -c "UPDATE pg_attribute SET atttypid = 999999 WHERE attrelid = 'x'::regclass AND attname = 'i'"
reset; backup -C 2 --ping-url "$PING_URL/id"
check 'failure, parallel: exit code 1' [ "$RC" -eq 1 ]
check 'failure, parallel: one mail' [ "$(mails)" -eq 1 ]
check 'failure, parallel: one failure ping, no success ping' pinged 'GET /id/start POST /id/fail '
check 'failure, parallel: report contains the pg_dump message' mailed 'pg_dump: error'
reset; backup --ping-url "$PING_URL/id"
check 'failure, sequential: exit code 1' [ "$RC" -eq 1 ]
check 'failure, sequential: message on the terminal' said 'FATAL'
check 'failure, sequential: report names the database' mailed 'FATAL.*broken'
check 'failure, sequential: report contains the pg_dump message' mailed 'pg_dump: error'
check 'failure, sequential: one failure ping, no success ping' pinged 'GET /id/start POST /id/fail '
reset; backup --exclude ',broken'
check 'exclude list with an empty first entry works' [ "$RC" -eq 0 -a ! -e "$(dir second)/broken.cus" -a -s "$(dir second)/shop.cus" ]
sql -p 5433 -c 'DROP DATABASE broken'

mv /usr/bin/pg_lsclusters /usr/bin/pg_lsclusters.real
printf '#!/bin/sh\nexit 3\n' > /usr/bin/pg_lsclusters; chmod 755 /usr/bin/pg_lsclusters
reset; backup --ping-url "$PING_URL/id"
check 'failing pg_lsclusters is a failure, not an empty success' [ "$RC" -eq 1 ]
check 'failing pg_lsclusters sends no success ping' pinged 'GET /id/start POST /id/fail '
rm -f /usr/bin/pg_lsclusters
reset; printf 'pgdata_globs[] = "/var/lib/postgresql/*/main"\n' > /opt/pgcb/pg_clusterbackup.ini; backup
check 'postmaster.pid discovery works without pg_lsclusters' [ -s "$(dir main)/app.cus" ]
mv /usr/bin/pg_lsclusters.real /usr/bin/pg_lsclusters

mv /usr/bin/pg_lsclusters /usr/bin/pg_lsclusters.real
reset; mkdir "$T/a"; ln -s "/var/lib/postgresql/$VERSION/main" "$T/a/link"
printf 'pgdata_globs[] = "/var/lib/postgresql/*/main"\npgdata_globs[] = "%s"\n' "$T/a/link" > /opt/pgcb/pg_clusterbackup.ini; backup
check 'the same data directory found twice is backed up once' [ "$RC" -eq 0 -a "$(grep -c 'Starting backup Database: app' "$MAILBOX")" -eq 1 ]
reset; printf 'pgdata_globs = "/var/lib/postgresql/*/*"\n' > /opt/pgcb/pg_clusterbackup.ini; backup
check 'two clusters with the same name are refused, not overwritten' [ "$RC" -eq 1 ]
check 'two clusters with the same name are named as the reason' mailed 'Two running clusters'
reset; mkdir "$T/with space"; ln -s "/var/lib/postgresql/$VERSION/main" "$T/with space/link"
printf 'pgdata_globs[] = "%s"\n' "$T/with space/*" > /opt/pgcb/pg_clusterbackup.ini; backup
check 'data directory with a space in its path is found' [ -s "$(dir main)/app.cus" ]
mv /usr/bin/pg_lsclusters.real /usr/bin/pg_lsclusters

# The date directory follows the system time zone. Of these two zones, one always has another date than UTC.
if (( 10#$(date -u +%H) >= 10 )); then zone=Pacific/Kiritimati posix=XXX-14; else zone=Pacific/Pago_Pago posix=XXX11; fi
localtime="$(readlink /etc/localtime)"
rm /etc/localtime; cp "/usr/share/zoneinfo/$zone" /etc/localtime
reset; backup
check 'time zone: /etc/localtime is a file, not a link' [ -d "$B/$(date +%Y%m%d)" ]
ln -sf "$localtime" /etc/localtime
reset; TZ=$posix backup
check 'time zone: TZ in POSIX format' [ -d "$B/$(TZ=$posix date +%Y%m%d)" ]

reset; backup --exclude 'test_*'
check 'filters are case-sensitive' [ -s "$(dir main)/Test_One.cus" -a ! -e "$(dir main)/test_two.cus" ]
pg_ctlcluster "$VERSION" main stop; pg_ctlcluster "$VERSION" second stop
reset; backup --ping-url "$PING_URL/id"
check 'no running cluster is a failure' [ "$RC" -eq 1 ]
check 'no running cluster sends a failure ping' pinged 'GET /id/start POST /id/fail '
pg_ctlcluster "$VERSION" main start; pg_ctlcluster "$VERSION" second start

reset; for d in 20200101 20200102 20200103 20200104; do generation $d; done; backup -n 3
check 'rotation keeps the newest generations' [ -d "$B/20200104" -a -d "$B/20200103" -a ! -d "$B/20200102" -a ! -d "$B/20200101" ]
reset; generation 20200101; generation 20200102; for d in 20200103 20200104 20200105; do generation $d incomplete; done; backup -n 3
check 'rotation does not count incomplete generations' [ -d "$B/20200101" -a -d "$B/20200102" ]
reset; generation 20200101; generation 20200101_keep; generation archive; backup -n 1
check 'rotation leaves foreign directories alone' [ -d "$B/20200101_keep/$VERSION/main" -a -d "$B/archive/$VERSION/main" -a ! -d "$B/20200101" ]
reset; mkdir "$WORK/disk"; ln -s "$WORK/disk" "$B"; generation 20200101; run -D "$B/" -T "$T" -n 1
check 'rotation works when the backup directory is a symlink' [ "$RC" -eq 0 -a ! -d "$B/20200101" ]
for n in 0 -1 abc; do
  reset; generation 20200101; backup -n "$n"
  check "-n $n is rejected and deletes nothing" [ "$RC" -ne 0 -a -d "$B/20200101" ]
done

reset; generation 20200101; generation 20200102; run -D "$B" -T "$T" -d 2 -n 2 --dry-run --ping-url "$PING_URL/id"
check 'dry run: writes and deletes nothing' [ "$RC" -eq 0 -a ! -e "$B/$TODAY" -a -d "$B/20200101" ]
check 'dry run: shows the plan on the terminal' said 'would backup Database: app'
check 'dry run: counts the generation of today' said 'would remove.*20200101'
check 'dry run: sends no pings' pinged ''

reset; run -D
check 'missing option value is an error' fails
reset; backup --dryrun
check 'unknown option is an error, no backup runs' [ "$RC" -ne 0 -a ! -e "$B/$TODAY" ]
reset; backup -F 'c; touch /work/injected;'
check 'invalid format is rejected' [ "$RC" -ne 0 -a ! -e /work/injected ]
reset; backup -T "$WORK/missing"
check 'missing tempdir is an error' fails
check 'missing tempdir is named as the reason' not mailed 'Another backup run'
reset; run -D "$WORK/never" --ini-show
check '--ini-show has no side effects' [ "$RC" -eq 0 -a ! -e "$WORK/never" ]
reset; run -D "$B" --help
check '--help prints the usage' said 'max concurrent cluster backups'
reset; run -D "$B" --ini-show
check 'no default mail recipient' not said '@'

reset; run -D "$B" -T "$T" -n 5 --exclude 'a,b' --ini-write; run --ini-show
check 'ini file round trip: number' said 'maxkeep .*"5"'
check 'ini file round trip: list' said 'exclude_databases .*"a,b"'
printf 'backupdir = %s\nmaxkeep = 4\nemail = ""\n' "$B" > /opt/pgcb/pg_clusterbackup.ini; run --ini-show
check 'ini file: unquoted values are read' said 'maxkeep .*"4"'
check 'ini file: empty value stays empty' said 'email .*""'
reset; printf 'exclude_databases = "app"\n' > /opt/pgcb/pg_clusterbackup.ini; backup --exclude ''
check 'empty command line value overrides the ini file' [ -s "$(dir main)/app.cus" ]

reset; generation 20200101
printf 'include_databases = "app,test_two"  ; only these\nmaxkeep = 2 ; two\n' > /opt/pgcb/pg_clusterbackup.ini; backup
check 'ini file: comments after a value are not part of it' [ -s "$(dir main)/app.cus" -a -s "$(dir main)/test_two.cus" -a ! -e "$(dir main)/Test_One.cus" -a -d "$B/20200101" ]
for v in false '"no"'; do
  reset; printf 'dry_run = %s\n' "$v" > /opt/pgcb/pg_clusterbackup.ini; backup
  check "ini file: dry_run = ${v} does not silently skip the backup" [ "$RC" -eq 1 ]
done

reset; generation 20200101; backup -d 2 -n 1
check '-d 2 logs terse messages' mailed 'removing .*20200101'
reset; generation 20200101; backup -d 1 -n 1
check '-d 1 hides terse messages' not mailed 'removing .*20200101'
reset; backup --ping-url "$PING_URL/missing"
check 'failing ping does not fail the run' ok
check 'failing ping is logged' mailed 'ping'

names=('we"ird' "it's" 'a:b' 'with space' '-dash' 'k=v' 'pipe|name' 'ümlaut' 'back\slash')
for name in "${names[@]}"; do sql -c "CREATE DATABASE \"${name//\"/\"\"}\""; done
reset; backup
check 'special characters in database names: run succeeds' ok
for name in "${names[@]}"; do check "special characters: ${name}" [ -s "$(dir main)/${name}.cus" ]; done
check 'special characters: manifest stays valid' jq -e '.databases["a:b"].backup_size_bytes > 0 and .databases["we\"ird"].status == "ok" and .databases["pipe|name"].raw_size_bytes > 0 and .databases["back\\slash"].status == "ok"' "$(dir main)/manifest.json"
for name in "${names[@]}"; do sql -c "DROP DATABASE \"${name//\"/\"\"}\""; done
sql -c 'CREATE DATABASE "../../../../escaped"'
reset; backup
check 'database name cannot leave the backup directory' [ "$RC" -ne 0 -a ! -e "$WORK/escaped.cus" ]
sql -c 'DROP DATABASE "../../../../escaped"'
sql -c "CREATE DATABASE \"line"$'\n'"break\""
reset; backup
check 'database name with a line break is refused, not skipped' [ "$RC" -eq 1 ]
sql -c "DROP DATABASE \"line"$'\n'"break\""
sql -c 'CREATE DATABASE "end:"'
reset; backup
check 'manifest: name ending with a colon' jq -e '.databases["end:"].backup_file == "end:.cus"' "$(dir main)/manifest.json"
sql -c 'DROP DATABASE "end:"'

printf '%s\n' '\timing on' > ~postgres/.psqlrc; chown postgres: ~postgres/.psqlrc
reset; backup
check '.psqlrc of postgres does not disturb the database list' ok
rm -f ~postgres/.psqlrc

# With the default tempdir /tmp any local user can create the predictable cluster directory first.
reset
# shellcheck disable=SC2024  # root collects what mallory can read
sudo -u mallory bash -c "umask 0; mkdir /tmp/${VERSION}_main; touch /tmp/${VERSION}_main/globals.sql; exec tail -c +1 -f /tmp/${VERSION}_main/globals.sql" > "$WORK/stolen" 2>/dev/null &
sleep 1; run -D "$B"; sleep 2
check 'dumps are not written into files planted by another user' [ "$RC" -eq 0 -a ! -s "$WORK/stolen" ]
pkill -u mallory

reset; mkdir -p "$T/${VERSION}_main"; echo stale > "$T/${VERSION}_main/old.cus"; chown -R postgres: "$T/${VERSION}_main"; backup
check 'leftovers of an aborted run are removed' [ "$RC" -eq 0 -a ! -e "$T/${VERSION}_main" ]

# Who may run it: root (all cases above) and postgres itself, without any sudo rule.
reset; install -d -o postgres "$B"
OUT="$(cd / && sudo -u postgres /opt/pgcb/run -D "$B" -T "$T" 2>&1 </dev/null)"; RC=$?
check 'user postgres can run it' ok
check 'user postgres: dumps are complete' all_dumped
echo 'mallory ALL=(postgres) NOPASSWD: ALL' > /etc/sudoers.d/mallory
reset; OUT="$(cd / && sudo -u mallory /opt/pgcb/run -D /home/mallory/backup -T "$T" 2>&1 </dev/null)"; RC=$?
check 'any other user is refused with the reason' said 'as root or as user postgres'

reset; sudo -u mallory ln -s /etc/planted /tmp/pg_clusterbackup.lock; run -D "$B"
check 'lock file planted in /tmp neither blocks the run nor redirects it' [ "$RC" -eq 0 -a ! -e /etc/planted ]
rm -f /tmp/pg_clusterbackup.lock

# A full backup disk during the second run of a day, with tempdir on another filesystem.
reset; mkdir "$B"
if mount -t tmpfs -o size=6m tmpfs "$B" 2>/dev/null; then
  backup; before="$(md5sum < "$(dir main)/app.cus")"
  dd if=/dev/zero of="$B/filler" bs=1k 2>/dev/null
  sql -d app -c 'CREATE TABLE big AS SELECT md5(i::text) FROM generate_series(1,50000) i'
  backup
  check 'full backup disk: run fails' [ "$RC" -eq 1 ]
  check 'full backup disk: the good dump of the day survives' [ "$(md5sum < "$(dir main)/app.cus")" = "$before" -a ! -e "$(dir main)/app.cus.part" ]
  check 'failed run leaves nothing in tempdir' not compgen -G "$T/*_*/"
  sql -d app -c 'DROP TABLE big'
  umount "$B"
  # An old generation that cannot be removed because something is mounted in it.
  reset; generation 20200101; mkdir "$B/20200101/$VERSION/main/mnt"; mount -t tmpfs tmpfs "$B/20200101/$VERSION/main/mnt"; backup -n 1
  check 'old generation that cannot be removed: all clusters are backed up' [ "$RC" -eq 0 -a -s "$(dir second)/shop.cus" ]
  check 'old generation that cannot be removed is logged' mailed 'Cannot remove old backup directory'
  umount "$B/20200101/$VERSION/main/mnt"
else
  echo "skip  $PORT: full disk and mount cases (container has no CAP_SYS_ADMIN)"
fi

reset; (flock 9; sleep 8) 9> /run/pg_clusterbackup_work_tmp.lock & sleep 1; backup
check 'second run is refused while one is active' fails
check 'second run names the reason' mailed 'Another backup run'

echo "$PORT: $((TOTAL - FAILED))/$TOTAL passed"
[ "$FAILED" -eq 0 ]
