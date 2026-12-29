#!/usr/bin/php
<?php
declare(strict_types=1);

/**
 * pg_clusterbackup 1.9.0
 * Backs up every database of every running PostgreSQL cluster/instance on the host into separate files.
 * Don't edit the source, create an ini file instead.
 * Full behavior contract: see SPEC.md. Changes: see CHANGELOG.md. Requires PHP 8.0+.
 *
 * usage sample:
 * ./pg_clusterbackup.php --ini-write
 * ./pg_clusterbackup.php -D /backup/folder --email mail@to.me
 * add to cron with or without any parameters (if you edit the .ini)
 **/
class pg_clusterbackup {
  public const VERSION = '1.9.0';

  private const DEBUG_LOG     = 1;
  private const DEBUG_TERSE   = 2;
  private const DEBUG_VERBOSE = 3;

  /** command line option => setting */
  private const OPTIONS = [
    '-i'         => 'ini_file',
    '-h'         => 'hostname',
    '-D'         => 'backupdir',
    '-T'         => 'tempdir',
    '-L'         => 'logdir',
    '-F'         => 'format',
    '-d'         => 'debug_level',
    '-n'         => 'maxkeep',
    '-j'         => 'parallel_jobs',
    '-C'         => 'parallel_clusters',
    '-Z'         => 'compression',
    '--compress' => 'compression',
    '--exclude'  => 'exclude_databases',
    '--include'  => 'include_databases',
    '--ping-url' => 'ping_url',
    '--email'    => 'email',
  ];

  private array  $log       = [];
  private string $logfile   = '';
  private bool   $is_worker = false;
  /** command prefix that runs a program as the system user postgres */
  private array  $as_postgres = [];
  private $lock_fp = null;

  public function __construct(private array $settings) {}

  // ---------- settings ----------

  /** Defaults, then the ini file, then the command line. */
  private static function read_settings(string $ini_file, array $cli): array {
    $ini = [];
    if(is_file($ini_file)) {
      $ini = parse_ini_file($ini_file, false, INI_SCANNER_RAW);
      if($ini === false) throw new InvalidArgumentException("cannot read ini file: {$ini_file}");
    }
    $settings = $cli + $ini + [
      'hostname'          => (string)gethostname(),
      'backupdir'         => '/data/backup/postgresql',
      'tempdir'           => '/tmp',
      'logdir'            => '',
      'email'             => '',
      'maxkeep'           => '7',
      'format'            => 'c',
      'debug_level'       => '1',
      'parallel_jobs'     => '1',
      'parallel_clusters' => '1',
      'compression'       => '',
      'exclude_databases' => '',
      'include_databases' => '',
      'ping_url'          => '',
      'min_free_space_gb' => '0',
      'dry_run'           => '0',
      'pgdata_globs'      => ['/var/lib/pgsql/data', '/var/lib/pgsql/*/data'],
    ];
    $settings['pgdata_globs'] = (array)$settings['pgdata_globs'];
    if($settings['logdir'] === '') $settings['logdir'] = $settings['backupdir'];
    return $settings;
  }

  /** Returns a message for the first invalid setting, if there is one. */
  private function invalid_setting(): ?string {
    foreach(['maxkeep', 'parallel_jobs', 'parallel_clusters'] as $key) {
      if(!preg_match('/^[1-9]\d{0,8}$/D', $this->settings[$key])) return "{$key} must be a number from 1: {$this->settings[$key]}";
    }
    foreach(['debug_level', 'min_free_space_gb'] as $key) {
      if(!preg_match('/^(0|[1-9]\d{0,8})$/D', $this->settings[$key])) return "{$key} must be a number from 0: {$this->settings[$key]}";
    }
    foreach(['backupdir', 'tempdir', 'logdir'] as $key) {
      if(!str_starts_with($this->settings[$key], '/')) return "{$key} must be an absolute path: {$this->settings[$key]}";
    }
    if(!in_array($this->settings['dry_run'], ['0', '1'], true)) return "dry_run must be 0 or 1: {$this->settings['dry_run']}";
    if(!in_array($this->settings['format'], ['c', 't', 'p'], true)) return "format must be c, t or p: {$this->settings['format']}";
    return null;
  }

  private function render_ini(): string {
    $out = '';
    foreach($this->settings as $key => $value) {
      if($key === 'dry_run') continue;
      $name = is_array($value) ? "{$key}[]" : $key;
      foreach((array)$value as $v) $out .= sprintf("%-20s = \"%s\"\n", $name, $v);
    }
    return $out;
  }

  private function is_dry_run(): bool {
    return $this->settings['dry_run'] === '1';
  }

  // ---------- logging / lock / helpers ----------

  private function log(string $txt, int $level=0, ?string $cluster=null): void {
    if((int)$this->settings['debug_level'] < $level) return;
    $prefix = $this->is_dry_run() ? '[DRY-RUN] ' : '';
    if($cluster !== null) $prefix .= "[{$cluster}] ";
    $line = date('Y-m-d H:i:s')." {$prefix}{$txt}";
    $this->log[] = $line;
    // A worker hands its lines to the main process on stdout; a dry run shows them on the terminal.
    if($this->is_worker || $this->is_dry_run()) echo $line, PHP_EOL;
    if($this->logfile !== '' && !$this->is_dry_run()) file_put_contents($this->logfile, $line.PHP_EOL, FILE_APPEND | LOCK_EX);
  }

  private function ping(string $endpoint='', string $msg=''): void {
    if($this->settings['ping_url'] === '' || $this->is_dry_run()) return;
    $url = rtrim($this->settings['ping_url'], '/').($endpoint === '' ? '' : "/{$endpoint}");
    $ctx = stream_context_create(['http' => [
      'method'  => $msg === '' ? 'GET' : 'POST',
      'header'  => "Content-type: text/plain\r\n",
      'content' => $msg,
      'timeout' => 10,
    ]]);
    if(@file_get_contents($url, false, $ctx) === false) {
      // The message starts with the URL, which is a secret with most services.
      $reason = preg_replace('/^file_get_contents\(.*?\): /', '', error_get_last()['message'] ?? 'unknown error');
      $this->log('Ping '.($endpoint ?: 'success')." failed: {$reason}");
    }
  }

  private function mail(string $status): void {
    if($this->is_dry_run()) $status = '🟡 DRY-RUN';
    if($this->settings['email'] === '' || !$this->log) return;
    $subject = '=?utf-8?B?'.base64_encode("{$status} {$this->settings['hostname']} PG Backup Log").'?=';
    $headers = ['From' => "root@{$this->settings['hostname']}", 'Content-Type' => 'text/plain; charset=utf-8'];
    if(!@mail($this->settings['email'], $subject, implode("\r\n", $this->log), $headers)) {
      $this->log('Mail could not be sent');
      fwrite(STDERR, 'Mail could not be sent'.PHP_EOL);
    }
  }

  private function make_dir(string $dir): void {
    if($this->is_dry_run() || is_dir($dir)) return;
    // Parallel workers may create the same date directory at the same moment.
    if(!@mkdir($dir, 0700, true) && !is_dir($dir)) throw new RuntimeException("Cannot create directory {$dir}");
  }

  /**
   * The per-cluster temp dir is written by pg_dump/pg_dumpall running as postgres, so it must belong to
   * postgres. An existing one is never reused: it is a leftover of an aborted run, or another user has
   * planted it in a shared tempdir like /tmp to read the dumps -- see SPEC.md "Per-cluster temp isolation".
   */
  private function make_dump_dir(string $dir, string $cluster): void {
    if($this->is_dry_run()) return;
    $this->exec(['rm', '-rf', '--', $dir], $cluster);
    if(!@mkdir($dir, 0700)) throw new RuntimeException("Cannot create temp dir {$dir}");
    if($this->as_postgres) $this->exec(['chown', '-h', 'postgres:', $dir], $cluster);
  }

  /**
   * Moves a dump to its final place. Across filesystems rename() copies: under its own name first, so that a
   * full disk cannot destroy a good dump of the same day.
   */
  private function move_file(string $from, string $to): void {
    if(@rename($from, "{$to}.part") && @rename("{$to}.part", $to)) return;
    $reason = error_get_last()['message'] ?? 'unknown error';
    @unlink("{$to}.part");
    throw new RuntimeException("Failed to move {$from} to {$to}: {$reason}");
  }

  private function format_bytes(float $bytes): string {
    $units = ['B', 'KB', 'MB', 'GB', 'TB'];
    for($i = 0; $bytes >= 1024 && $i < 4; $i++) $bytes /= 1024;
    return sprintf('%.2f %s', $bytes, $units[$i]);
  }

  private function check_disk_space(): void {
    $minGb = (int)$this->settings['min_free_space_gb'];
    if($minGb === 0) return;
    foreach(['backupdir', 'tempdir'] as $key) {
      $path = $this->settings[$key];
      while(!is_dir($path)) $path = dirname($path);
      $free = disk_free_space($path);
      if($free === false) throw new RuntimeException("Cannot determine free disk space on {$key} ({$path})");
      $this->log("Checking free disk space on {$key} ({$path}): ".$this->format_bytes($free), self::DEBUG_VERBOSE);
      if($free < $minGb * 1024 ** 3) {
        throw new RuntimeException("Insufficient disk space on {$key} ({$path}): ".$this->format_bytes($free)." free, required: {$minGb} GB");
      }
    }
  }

  /**
   * One run per tempdir. The lock is held by the open file and ends with this process. For root it lies in
   * /run: in a shared tempdir like /tmp any user could create the file first and block all backups.
   */
  private function lock(): void {
    if($this->is_dry_run()) return;
    $lockfile = $this->as_postgres
      ? '/run/pg_clusterbackup'.str_replace('/', '_', preg_replace('#/$#', '', $this->settings['tempdir'])).'.lock'
      : "{$this->settings['tempdir']}/pg_clusterbackup.lock";
    $this->lock_fp = @fopen($lockfile, 'c');
    if(!$this->lock_fp) throw new RuntimeException("Cannot open lock file: {$lockfile}");
    if(!flock($this->lock_fp, LOCK_EX | LOCK_NB)) {
      throw new RuntimeException("Another backup run seems to be in progress (lock: {$lockfile})");
    }
  }

  // ---------- processes ----------

  /** Starts a program without a shell: every argument reaches it unchanged. */
  private function start_process(array $cmd, string $stdin=''): array {
    $proc = proc_open($cmd, [['pipe', 'r'], ['pipe', 'w'], ['pipe', 'w']], $pipes);
    if($proc === false) throw new RuntimeException("Failed to start {$cmd[0]}");
    fwrite($pipes[0], $stdin);
    fclose($pipes[0]);
    stream_set_blocking($pipes[1], false);
    stream_set_blocking($pipes[2], false);
    return ['proc' => $proc, 'pipes' => $pipes, 'out' => '', 'err' => ''];
  }

  /** Collects the output of a process. Returns its exit code once it has ended, null before. */
  private function poll_process(array &$p): ?int {
    // Status first: output written right before the end is still read below.
    $status = proc_get_status($p['proc']);
    $p['out'] .= stream_get_contents($p['pipes'][1]);
    $p['err'] .= stream_get_contents($p['pipes'][2]);
    if($status['running']) return null;
    fclose($p['pipes'][1]);
    fclose($p['pipes'][2]);
    // Before PHP 8.3 proc_close() returns -1 once proc_get_status() has seen the end of the process.
    proc_close($p['proc']);
    return $status['exitcode'];
  }

  private function log_messages(string $stderr, ?string $cluster): void {
    foreach(explode("\n", trim($stderr)) as $line) {
      if($line !== '') $this->log($line, 0, $cluster);
    }
  }

  /** Runs a program and returns the lines it printed. */
  private function exec(array $cmd, ?string $cluster=null): array {
    $this->log(implode(' ', $cmd), self::DEBUG_VERBOSE, $cluster);
    $p = $this->start_process($cmd);
    while(($ret = $this->poll_process($p)) === null) usleep(10000);
    $this->log_messages($p['err'], $cluster);
    if($ret !== 0) throw new RuntimeException('Error on executing '.implode(' ', $cmd));
    return $p['out'] === '' ? [] : explode("\n", rtrim($p['out'], "\n"));
  }

  /**
   * Works through $queue with at most $max processes at a time. After the first failure no new process is
   * started, the running ones may finish, then the failure is thrown.
   *
   * @param callable $start  fn($item): array  process from start_process()
   * @param callable $finish fn($item, int $ret, array $process): void  called right after a process has
   *                         ended, throws if the item has failed
   */
  private function run_pool(array $queue, int $max, callable $start, callable $finish): void {
    $running = [];
    $failure = null;
    while(($queue && !$failure) || $running) {
      while($queue && !$failure && count($running) < $max) {
        $item = array_shift($queue);
        try { $running[] = ['item' => $item, 'process' => $start($item)]; }
        catch(RuntimeException $e) { $failure = $e; }
      }
      foreach($running as $idx => &$job) {
        $ret = $this->poll_process($job['process']);
        if($ret === null) continue;
        try { $finish($job['item'], $ret, $job['process']); }
        catch(RuntimeException $e) { $failure ??= $e; }
        unset($running[$idx]);
      }
      unset($job);
      if($running) usleep(50000);
    }
    if($failure) throw $failure;
  }

  // ---------- cluster / instance discovery ----------

  private function clusters(): array {
    if(trim((string)shell_exec('command -v pg_lsclusters 2>/dev/null')) === '') return $this->scan_instances();
    return json_decode(implode("\n", $this->exec(['pg_lsclusters', '-h', '-j'])), true, 512, JSON_THROW_ON_ERROR);
  }

  private function scan_instances(): array {
    $instances = [];
    foreach($this->settings['pgdata_globs'] as $pattern) {
      foreach(glob($pattern) ?: [] as $datadir) {
        if(!is_file("{$datadir}/PG_VERSION")) continue;
        $running = is_file("{$datadir}/postmaster.pid");
        $lines   = $running ? file("{$datadir}/postmaster.pid", FILE_IGNORE_NEW_LINES) : [];
        $instances[] = [
          'version'   => trim(file_get_contents("{$datadir}/PG_VERSION")),
          'cluster'   => 'main',
          'running'   => (int)$running,
          'port'      => $lines[3] ?? '',
          'socketdir' => explode(',', $lines[4] ?? '')[0],
        ];
      }
    }
    return $instances;
  }

  // ---------- backup ----------

  /**
   * Removes generations beyond the newest -n complete ones. globals.sql is written last, so it marks a
   * complete generation; what failed runs left behind must not push good backups out.
   */
  private function delete_cluster(string $version, string $cluster, string $date): void {
    $digits  = str_repeat('[0-9]', 8);
    $matches = glob("{$this->settings['backupdir']}/{$digits}/{$version}/{$cluster}", GLOB_ONLYDIR) ?: [];
    rsort($matches);
    // In a dry run the generation of today is only planned.
    $complete = (int)($this->is_dry_run() && !is_file("{$this->settings['backupdir']}/{$date}/{$version}/{$cluster}/globals.sql"));
    foreach($matches as $dir) {
      if($complete < (int)$this->settings['maxkeep']) {
        if(is_file("{$dir}/globals.sql")) $complete++;
      }
      elseif($this->is_dry_run()) {
        $this->log("would remove old backup directory {$dir}", self::DEBUG_TERSE, $cluster);
      }
      else {
        $this->log("removing {$dir}", self::DEBUG_TERSE, $cluster);
        // The new backup is complete, so this does not fail the run.
        try { $this->exec(['rm', '-rf', '--', $dir], $cluster); }
        catch(RuntimeException $e) { $this->log("Cannot remove old backup directory {$dir}", 0, $cluster); }
        // Version and date directory, if they are empty now.
        @rmdir(dirname($dir)) && @rmdir(dirname($dir, 2));
      }
    }
  }

  private function matches_any(string $name, string $patterns): bool {
    foreach(explode(',', $patterns) as $pattern) {
      if(trim($pattern) !== '' && fnmatch(trim($pattern), $name)) return true;
    }
    return false;
  }

  private function is_selected(string $db, string $cluster): bool {
    if(trim($this->settings['include_databases'], ', ') !== '' && !$this->matches_any($db, $this->settings['include_databases'])) {
      $this->log("Skipping database {$db} (not matching include_databases)", self::DEBUG_VERBOSE, $cluster);
      return false;
    }
    if($this->matches_any($db, $this->settings['exclude_databases'])) {
      $this->log("Skipping database {$db} (matching exclude_databases)", self::DEBUG_LOG, $cluster);
      return false;
    }
    return true;
  }

  private function backup(array $cluster, string $date): void {
    $clustertemp = "{$this->settings['tempdir']}/{$cluster['version']}_{$cluster['cluster']}";
    try { $this->backup_cluster($cluster, $date, $clustertemp); }
    // Also after a failure: a partial dump could fill the temp directory and block all following runs.
    finally { if(!$this->is_dry_run()) $this->exec(['rm', '-rf', '--', $clustertemp], $cluster['cluster']); }
    $this->delete_cluster((string)$cluster['version'], $cluster['cluster'], $date);
  }

  private function backup_cluster(array $cluster, string $date, string $clustertemp): void {
    $cName   = $cluster['cluster'];
    $version = (string)$cluster['version'];
    $path    = "{$this->settings['backupdir']}/{$date}/{$version}/{$cName}";
    $connect = ['-h', (string)$cluster['socketdir'], '-p', (string)$cluster['port']];
    $start   = time();

    $this->log("Starting backup Cluster: {$cName}", 0, $cName);
    $this->make_dir($path);
    $this->make_dump_dir($clustertemp, $cName);

    // The size comes first because a database name may contain any character. Control characters become a
    // slash, which is refused below: one line per database, and no name can hide behind a line break.
    $sql = "SELECT pg_database_size(datname) || '|' || regexp_replace(datname, '[[:cntrl:]]', '/', 'g') FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres' ORDER BY datname";
    $databases = [];
    foreach($this->exec([...$this->as_postgres, 'psql', '-X', ...$connect, '-U', 'postgres', '-d', 'postgres', '-At', '-c', $sql], $cName) as $line) {
      [$size, $db] = explode('|', $line, 2) + [1 => ''];
      if($db === '' || !$this->is_selected($db, $cName)) continue;
      if(str_contains($db, '/')) {
        throw new RuntimeException("Database name \"{$db}\" in cluster {$cName} cannot be used as a file name, add it to exclude_databases");
      }
      $databases[] = ['name' => $db, 'raw_size' => (int)$size];
    }
    if(!$databases) $this->log('No databases for backup!', 0, $cName);

    if($this->is_dry_run()) {
      foreach($databases as $db) {
        $this->log("would backup Database: {$db['name']} (raw size: {$this->format_bytes($db['raw_size'])}) to {$path}/{$db['name']}.cus", 0, $cName);
      }
      $this->log("would dump globals to {$path}/globals.sql", self::DEBUG_LOG, $cName);
      $this->log("would write {$path}/manifest.json", self::DEBUG_LOG, $cName);
    }
    else {
      $manifest = $this->dump_databases($databases, $path, $connect, $cName, $clustertemp);

      $this->log('Starting backup globals', self::DEBUG_LOG, $cName);
      $this->exec([...$this->as_postgres, 'pg_dumpall', '-g', ...$connect, '-f', "{$clustertemp}/globals.sql"], $cName);
      $this->move_file("{$clustertemp}/globals.sql", "{$path}/globals.sql");

      $json = json_encode([
        'version'          => self::VERSION,
        'cluster'          => $cName,
        'pg_version'       => $version,
        'date'             => $date,
        'hostname'         => $this->settings['hostname'],
        'start_time'       => gmdate('Y-m-d\TH:i:s\Z', $start),
        'end_time'         => gmdate('Y-m-d\TH:i:s\Z'),
        'duration_seconds' => time() - $start,
        'status'           => 'ok',
        'databases'        => (object)$manifest,
        'globals'          => ['file' => 'globals.sql', 'size_bytes' => filesize("{$path}/globals.sql")],
      ], JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_INVALID_UTF8_SUBSTITUTE | JSON_THROW_ON_ERROR);
      if(file_put_contents("{$path}/manifest.json", $json."\n") === false) throw new RuntimeException("Cannot write {$path}/manifest.json");
    }
  }

  /** Dumps the databases of one cluster, up to -j at the same time. Returns their manifest entries. */
  private function dump_databases(array $databases, string $path, array $connect, string $cName, string $clustertemp): array {
    $manifest = [];
    $compress = match(true) {
      $this->settings['compression'] === ''          => [],
      ctype_digit($this->settings['compression'])    => ['-Z', $this->settings['compression']],
      default                                        => ["--compress={$this->settings['compression']}"],
    };

    $this->run_pool($databases, (int)$this->settings['parallel_jobs'],
      function(array $db) use ($connect, $cName, $clustertemp, $compress): array {
        $this->log("Starting backup Database: {$db['name']} (raw size: {$this->format_bytes($db['raw_size'])})", 0, $cName);
        // As a quoted connection string, a name like "-x" or "host=..." stays a name.
        $conninfo = "dbname='".addcslashes($db['name'], "\\'")."'";
        return $this->start_process([...$this->as_postgres, 'pg_dump', '-c', ...$connect, ...$compress,
          '-F', $this->settings['format'], '-f', "{$clustertemp}/{$db['name']}.cus", '-d', $conninfo]);
      },
      function(array $db, int $ret, array $process) use ($path, $cName, $clustertemp, &$manifest): void {
        $this->log_messages($process['err'], $cName);
        if($ret !== 0) throw new RuntimeException("Error dumping database {$db['name']}");
        $file = "{$db['name']}.cus";
        $this->move_file("{$clustertemp}/{$file}", "{$path}/{$file}");
        $manifest[$db['name']] = [
          'raw_size_bytes'    => $db['raw_size'],
          'backup_file'       => $file,
          'backup_size_bytes' => filesize("{$path}/{$file}"),
          'status'            => 'ok',
        ];
      }
    );
    return $manifest;
  }

  private function backupall(): void {
    if(!is_dir($this->settings['tempdir']) || !chdir($this->settings['tempdir'])) {
      throw new RuntimeException("Cannot use tempdir {$this->settings['tempdir']}, does it exist?");
    }
    $this->lock();
    $this->ping('start');
    if($this->is_dry_run()) $this->log('Running in DRY-RUN mode — no actual dumps or deletions will be performed.');
    $this->check_disk_space();

    $clusters = [];
    foreach($this->clusters() as $c) {
      $name = "{$c['version']}/{$c['cluster']}";
      if((int)$c['running'] !== 1) {
        $this->log("Cluster: {$c['cluster']} not running!", self::DEBUG_LOG);
        continue;
      }
      // Two globs may find the same data directory. Two different clusters would be written to the same place.
      if(isset($clusters[$name]) && $clusters[$name] !== $c) {
        throw new RuntimeException("Two running clusters are named {$name} (ports {$clusters[$name]['port']} and {$c['port']}), exclude one with pgdata_globs");
      }
      $clusters[$name] = $c;
    }
    if(!$clusters) throw new RuntimeException('No running cluster found');

    $date = date('Ymd');
    if($this->settings['parallel_clusters'] === '1' || count($clusters) <= 1 || $this->is_dry_run()) {
      foreach($clusters as $c) $this->backup($c, $date);
    }
    else {
      $this->run_pool($clusters, (int)$this->settings['parallel_clusters'],
        fn(array $c): array => $this->start_process([PHP_BINARY, __FILE__, '--internal-worker'],
          json_encode(['settings' => $this->settings, 'cluster' => $c, 'date' => $date], JSON_THROW_ON_ERROR)),
        function(array $c, int $ret, array $process): void {
          if($process['out'] !== '') array_push($this->log, ...explode(PHP_EOL, rtrim($process['out'])));
          $this->log_messages($process['err'], $c['cluster']);
          if($ret !== 0) throw new RuntimeException("Error backing up cluster {$c['version']}_{$c['cluster']}");
        }
      );
    }
    $this->ping();
    $this->mail('🟢 OK');
  }

  private function prepare(): void {
    $this->make_dir($this->settings['logdir']);
    $this->logfile = "{$this->settings['logdir']}/pg_backupcluster.log";
    // Dumps are written by postgres and then moved, which only root and postgres itself can do.
    $user = $this->exec(['id', '-un'])[0];
    if($user === 'postgres') return;
    $this->as_postgres = ['sudo', '-u', 'postgres'];
    if($user !== 'root' && !$this->is_dry_run()) throw new RuntimeException('Run this script as root or as user postgres');
  }

  // ---------- entry points ----------

  /** Background process that backs up one cluster (-C); its job arrives on stdin. */
  private static function run_worker(): int {
    $job = json_decode(stream_get_contents(STDIN), true, 512, JSON_THROW_ON_ERROR);
    $pg = new self($job['settings']);
    $pg->is_worker = true;
    try {
      $pg->prepare();
      $pg->backup($job['cluster'], $job['date']);
      return 0;
    }
    catch(Throwable $e) {
      $pg->log("FATAL: {$e->getMessage()}");
      return 1;
    }
  }

  private function run_backup(): int {
    try {
      $invalid = $this->invalid_setting();
      if($invalid !== null) throw new RuntimeException("Invalid setting: {$invalid}");
      $this->prepare();
      $this->backupall();
      return 0;
    }
    catch(Throwable $e) {
      $this->log("FATAL: {$e->getMessage()}");
      fwrite(STDERR, "FATAL: {$e->getMessage()}".PHP_EOL);
      $this->ping('fail', $e->getMessage());
      $this->mail('🟥 failed');
      return 1;
    }
  }

  public static function run(array $args): int {
    umask(0077);
    if($args === ['--internal-worker']) return self::run_worker();
    try {
      [$action, $cli] = self::parse_args($args);
      $ini_file = $cli['ini_file'] ?? __DIR__.'/pg_clusterbackup.ini';
      if(isset($cli['ini_file']) && $action !== '--ini-write' && !is_file($ini_file)) {
        throw new InvalidArgumentException("ini file not found: {$ini_file}");
      }
      unset($cli['ini_file']);
      $pg = new self(self::read_settings($ini_file, $cli));
      if($action === '--ini-write' && ($invalid = $pg->invalid_setting()) !== null) throw new InvalidArgumentException($invalid);
    }
    catch(InvalidArgumentException $e) {
      fwrite(STDERR, "pg_clusterbackup: {$e->getMessage()} (see --help)".PHP_EOL);
      return 2;
    }
    switch($action) {
      case '--help':
        $pg->help($ini_file);
        return 0;
      case '--ini-show':
        echo $pg->render_ini();
        return 0;
      case '--ini-write':
        if(file_put_contents($ini_file, $pg->render_ini()) === false) return 1;
        echo "ini file written to {$ini_file}", PHP_EOL;
        return 0;
      default:
        return $pg->run_backup();
    }
  }

  /** @return array{string, array<string, string>} action and settings */
  private static function parse_args(array $args): array {
    $action = '';
    $cli    = [];
    while($args) {
      $opt = array_shift($args);
      $value = null;
      if(preg_match('/^(--[a-z-]+|-[A-Za-z])=(.*)$/Ds', $opt, $m)) [, $opt, $value] = $m;
      if(in_array($opt, ['--help', '--ini-write', '--ini-show'], true)) {
        $action = $opt;
      }
      elseif($opt === '-N' || $opt === '--dry-run') {
        $cli['dry_run'] = '1';
      }
      else {
        $key = self::OPTIONS[$opt] ?? throw new InvalidArgumentException("unknown option: {$opt}");
        $cli[$key] = $value ?? array_shift($args) ?? throw new InvalidArgumentException("option {$opt} needs a value");
      }
    }
    return [$action, $cli];
  }

  private function help(string $ini_file): void {
    $version = self::VERSION;
    echo <<<TXT
      pg_clusterbackup {$version}
      ----------------------------------------------------------------------------------------------
      Backup all PostgreSQL Databases from all running Clusters.

      Author: Frank Glück (https://dozent.net)
      Create pg_clusterbackup.ini with settings to override defaults
      You can combine --ini-write with other options to generate an ini file with those values

      --help         shows this page
      --ini-write    write ini file with current settings [{$ini_file}]
      --ini-show     shows ini file with current settings
      --email        recipient for log
      --exclude      comma-separated glob patterns of databases to exclude
      --include      comma-separated glob patterns of databases to include
      --ping-url     healthcheck ping URL (start/fail/ok)
      --compress, -Z compression spec/level for pg_dump (e.g. 6 or zstd:3)
      --dry-run, -N  simulate run without dumping or deleting files

      -i      path and filename for ini file
      -h      hostname (default is system hostname)
      -d      debug level 0=off, 1=log (default), 2=terse, 3=verbose

      Folders
      -D     backup dir
      -T     temp dir     [{$this->settings['tempdir']}]
      -L     log dir      [{$this->settings['logdir']}] (default: backup dir)

      Backup settings
      -F     dump format (c|t|p)
      -n     max number of backup generations to keep
      -j     max concurrent pg_dump processes per cluster (default 1)
      -C     max concurrent cluster backups (default 1)

      TXT;
  }
}

/**
 * PHP CLI without date.timezone in php.ini uses UTC, so between midnight and the UTC offset the backups landed
 * in the previous day's folder. Use the system time zone instead, like the bash port (date '+%Y%m%d').
 */
function pg_clusterbackup_system_timezone(): void {
  // ini_get() reports the built-in default "UTC" when nothing is configured; get_cfg_var() only sees php.ini and -d
  $configured = get_cfg_var('date.timezone');
  if (is_string($configured) && $configured !== '') {
    return;
  }
  $candidates = [];
  $env = getenv('TZ');
  if (is_string($env) && $env !== '') {
    $candidates[] = ltrim($env, ':');
  }
  if (is_readable('/etc/timezone')) {
    $candidates[] = trim((string)file_get_contents('/etc/timezone'));
  }
  $link = @readlink('/etc/localtime');
  if (is_string($link) && ($pos = strpos($link, 'zoneinfo/')) !== false) {
    $candidates[] = substr($link, $pos + strlen('zoneinfo/'));
  }
  foreach ($candidates as $tz) {
    if ($tz !== '' && in_array($tz, timezone_identifiers_list(DateTimeZone::ALL_WITH_BC), true)) {
      date_default_timezone_set($tz);
      return;
    }
  }
}

pg_clusterbackup_system_timezone();
exit(pg_clusterbackup::run(array_slice($argv, 1)));
