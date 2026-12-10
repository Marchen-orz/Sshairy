/// AI diagnostics have their own owner and projection; they never read monitor panel state.
enum DiagnosticTemplate { systemSummary, storageCapacity, processSummary, listeningPorts, serviceStates }

enum DiagnosticOs { linux, darwin, unix, windows }

const _systemSummary =
    'sh -c \'export LC_ALL=C; '
    '[ "\$(uname -s)" = Linux ] && [ -r /proc/meminfo ] && [ -r /proc/uptime ] '
    '|| { printf "@@unsupported\\n"; exit 0; }; '
    'printf "@@system\\n"; uname -s; printf "@@kernel\\n"; uname -r; '
    'printf "@@architecture\\n"; uname -m; '
    'printf "@@load\\n"; cat /proc/loadavg; '
    'printf "@@uptime\\n"; cat /proc/uptime; '
    'printf "@@memory\\n"; cat /proc/meminfo\'';
const _storageCapacity =
    'sh -c \'export LC_ALL=C; [ "\$(uname -s)" = Linux ] '
    '|| { printf "@@unsupported\\n"; exit 0; }; '
    'printf "@@storage\\n"; df -kPTl 2>/dev/null || printf "@@failed\\n"\'';

const _processSummary = r"""sh -c 'export LC_ALL=C;
[ "$(uname -s)" = Linux ] && command -v ps >/dev/null 2>&1 && command -v awk >/dev/null 2>&1 ||
  { printf "@@unsupported\n"; exit 0; };
printf "@@processes\n";
{ ps -eo pid=,pcpu=,pmem=,rss=,comm= --sort=-pcpu 2>/dev/null || printf "@@failed\n"; } |
  awk "/^@@failed$/ { failed=1; next } NR <= 101 { print } END { if (failed) print \"@@failed\" }"'""";
const _listeningPorts = r"""sh -c 'export LC_ALL=C;
[ "$(uname -s)" = Linux ] && command -v ss >/dev/null 2>&1 && command -v awk >/dev/null 2>&1 ||
  { printf "@@unsupported\n"; exit 0; };
printf "@@listeners\n";
{ ss -H -lntu 2>/dev/null || printf "@@failed\n"; } |
  awk "/^@@failed$/ { failed=1; next } NR <= 101 { print \$1, \$2, \$5 } END { if (failed) print \"@@failed\" }"'""";
const _serviceStates = r"""sh -c 'export LC_ALL=C;
[ "$(uname -s)" = Linux ] && [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 &&
  command -v awk >/dev/null 2>&1 || { printf "@@unsupported\n"; exit 0; };
printf "@@services\n";
{ SYSTEMD_COLORS=0 systemctl --no-pager --plain --no-legend --full --type=service --all list-units 2>/dev/null ||
  printf "@@failed\n"; } |
  awk "/^@@failed$/ { failed=1; next } NR <= 101 { print \$1, \$2, \$3, \$4 } END { if (failed) print \"@@failed\" }"'""";

const _winSystemSummary = r'''$ErrorActionPreference = 'SilentlyContinue'
$os = Get-CimInstance Win32_OperatingSystem
if (-not $os) { Write-Output '@@unsupported'; exit 0 }
$arch = $env:PROCESSOR_ARCHITECTURE
if (-not $arch) { $arch = $os.OSArchitecture }
$uptime = [math]::Max(0, [math]::Floor(((Get-Date) - $os.LastBootUpTime).TotalSeconds))
$swapTotal = 0
$swapUsed = 0
foreach ($pf in @(Get-CimInstance Win32_PageFileUsage)) {
  if ($pf.AllocatedBaseSize) { $swapTotal += [int64]$pf.AllocatedBaseSize * 1024 }
  if ($pf.CurrentUsage) { $swapUsed += [int64]$pf.CurrentUsage * 1024 }
}
$swapFree = [math]::Max(0, $swapTotal - $swapUsed)
Write-Output '@@system'
Write-Output 'Windows'
Write-Output '@@kernel'
Write-Output $os.Version
Write-Output '@@architecture'
Write-Output ($arch -replace '\s+', '_')
Write-Output '@@uptime'
Write-Output "$uptime 0"
Write-Output '@@memory'
Write-Output "MemTotal: $([int64]$os.TotalVisibleMemorySize) kB"
Write-Output "MemAvailable: $([int64]$os.FreePhysicalMemory) kB"
Write-Output "SwapTotal: $swapTotal kB"
Write-Output "SwapFree: $swapFree kB"''';

const _winStorageCapacity = r'''$ErrorActionPreference = 'SilentlyContinue'
$disks = @(Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3")
Write-Output '@@storage'
Write-Output 'Filesystem Type 1024-blocks Used Available Capacity Mounted'
if ($disks.Count -eq 0) { Write-Output '@@failed'; exit 0 }
foreach ($d in $disks) {
  if (-not $d.Size -or $d.Size -le 0) { continue }
  $total = [int64][math]::Floor($d.Size / 1024)
  $avail = [int64][math]::Floor($d.FreeSpace / 1024)
  $used = [math]::Max(0, $total - $avail)
  $pct = if ($total -gt 0) { [int][math]::Round(($used * 100.0) / $total) } else { 0 }
  $fs = if ($d.FileSystem) { ($d.FileSystem -replace '\s+', '_') } else { 'unknown' }
  Write-Output "$($d.DeviceID) $fs $total $used $avail $pct% $($d.DeviceID)\"
}''';

const _winProcessSummary = r'''$ErrorActionPreference = 'SilentlyContinue'
$os = Get-CimInstance Win32_OperatingSystem
$totalMem = if ($os -and $os.TotalVisibleMemorySize -gt 0) { [double]$os.TotalVisibleMemorySize } else { 0.0 }
$procs = @(Get-Process | Sort-Object -Property WorkingSet64 -Descending | Select-Object -First 101)
Write-Output '@@processes'
if ($procs.Count -eq 0) { Write-Output '@@failed'; exit 0 }
foreach ($p in $procs) {
  $rss = [int64][math]::Floor($p.WorkingSet64 / 1024)
  $memPct = if ($totalMem -gt 0) { [math]::Min(100.0, [math]::Round(($rss * 100.0) / $totalMem, 1)) } else { 0.0 }
  $name = ($p.ProcessName -replace '[^A-Za-z0-9_.+:/@()\[\]\-]', '_')
  if (-not $name) { $name = 'unknown' }
  Write-Output "$($p.Id) 0.0 $memPct $rss $name"
}''';

const _winListeningPorts = r'''$ErrorActionPreference = 'SilentlyContinue'
Write-Output '@@listeners'
$count = 0
$ok = $false
$tcp = Get-NetTCPConnection -State Listen
if ($?) {
  $ok = $true
  foreach ($c in $tcp) {
    if ($count -ge 101) { break }
    $addr = $c.LocalAddress
    if ($addr -match ':') { $addr = "[$addr]" }
    Write-Output "tcp LISTEN ${addr}:$($c.LocalPort)"
    $count++
  }
}
$udp = Get-NetUDPEndpoint
if ($?) {
  $ok = $true
  foreach ($u in $udp) {
    if ($count -ge 101) { break }
    $addr = $u.LocalAddress
    if ($addr -match ':') { $addr = "[$addr]" }
    Write-Output "udp UNCONN ${addr}:$($u.LocalPort)"
    $count++
  }
}
if (-not $ok) { Write-Output '@@failed' }''';

const _winServiceStates = r'''$ErrorActionPreference = 'SilentlyContinue'
$svcs = @(Get-Service | Select-Object -First 101)
Write-Output '@@services'
if ($svcs.Count -eq 0) { Write-Output '@@failed'; exit 0 }
foreach ($s in $svcs) {
  $name = ($s.Name -replace '[^A-Za-z0-9_:@.+\-]', '_')
  if (-not $name) { continue }
  $start = switch ($s.StartType.ToString()) {
    'Automatic' { 'loaded' }
    'Manual' { 'loaded' }
    'Disabled' { 'masked' }
    default { 'loaded' }
  }
  $active = switch ($s.Status.ToString()) {
    'Running' { 'active' }
    'Stopped' { 'inactive' }
    'StartPending' { 'activating' }
    'StopPending' { 'deactivating' }
    'Paused' { 'inactive' }
    'PausePending' { 'deactivating' }
    'ContinuePending' { 'activating' }
    default { 'unknown' }
  }
  $sub = switch ($s.Status.ToString()) {
    'Running' { 'running' }
    'Stopped' { 'dead' }
    'StartPending' { 'start' }
    'StopPending' { 'stop' }
    'Paused' { 'exited' }
    default { 'unknown' }
  }
  Write-Output "$name $start $active $sub"
}''';

const _darwinSystemSummary =
    r"""sh -c 'export LC_ALL=C; [ "$(uname -s)" = Darwin ] || { printf "@@unsupported\n"; exit 0; }; """
    r"""printf "@@system\n"; uname -s; printf "@@kernel\n"; uname -r; printf "@@architecture\n"; uname -m; """
    r"""printf "@@load\n"; sysctl -n vm.loadavg 2>/dev/null | awk "{ gsub(/[{}]/, \"\"); if (NF >= 3) print \$1, \$2, \$3 }"; """
    r"""boot=$(sysctl -n kern.boottime 2>/dev/null | sed -n "s/.* sec = \([0-9]*\),.*/\1/p"); """
    r"""if [ -n "$boot" ]; then printf "@@uptime\n%s 0\n" "$(( $(date +%s) - boot ))"; fi; """
    r"""printf "@@memory\n"; """
    r"""sysctl -n hw.memsize 2>/dev/null | awk "{ if (\$1 ~ /^[0-9]+$/) printf \"MemTotal: %.0f kB\n\", \$1 / 1024 }"; """
    r"""vm_stat 2>/dev/null | awk "function n(v){ gsub(/[^0-9]/, \"\", v); return v + 0 } /^Mach Virtual Memory/ { p = n(\$8) } /^Pages free:/ { f = n(\$3) } /^Pages inactive:/ { i = n(\$3) } /^Pages speculative:/ { s = n(\$3) } END { if (p >= 1) printf \"MemAvailable: %.0f kB\n\", (f + i + s) * p / 1024 }"; """
    r"""sysctl -n vm.swapusage 2>/dev/null | awk "function k(v){ u = substr(v, length(v), 1); x = substr(v, 1, length(v) - 1) + 0; if (u == \"G\") return x * 1048576; if (u == \"M\") return x * 1024; if (u == \"K\") return x; return x / 1024 } { gsub(/=/, \"\"); for (i = 1; i < NF; i++) { if (\$i == \"total\") t = \$(i + 1); else if (\$i == \"free\") f = \$(i + 1) } } END { if (t != \"\") printf \"SwapTotal: %.0f kB\nSwapFree: %.0f kB\n\", k(t), k(f) }"'""";

const _darwinStorageCapacity =
    r"""sh -c 'export LC_ALL=C; [ "$(uname -s)" = Darwin ] || { printf "@@unsupported\n"; exit 0; }; """
    r"""printf "@@storage\nFilesystem Type 1024-blocks Used Available Capacity Mounted\n"; """
    r"""{ df -kPl 2>/dev/null || printf "@@failed\n"; } | awk "NR == 1 { next } /^@@failed$/ { print; next } NF >= 6 { m = \$6; for (i = 7; i <= NF; i++) m = m \" \" \$i; print \$1, \"local\", \$2, \$3, \$4, \$5, m }"'""";

const _darwinProcessSummary =
    r"""sh -c 'export LC_ALL=C; [ "$(uname -s)" = Darwin ] && command -v ps >/dev/null 2>&1 && command -v awk >/dev/null 2>&1 || { printf "@@unsupported\n"; exit 0; }; """
    r"""printf "@@processes\n"; """
    r"""{ ps -axo pid=,pcpu=,pmem=,rss=,comm= -r 2>/dev/null || printf "@@failed\n"; } | awk "/^@@failed$/ { failed=1; next } NR <= 101 && NF >= 5 { n = \$5; sub(/^.*\//, \"\", n); gsub(/[^A-Za-z0-9_.+:@()\[\]\-]/, \"_\", n); if (n == \"\") n = \"unknown\"; print \$1, \$2, \$3, \$4, n } END { if (failed) print \"@@failed\" }"'""";

const _darwinListeningPorts =
    r"""sh -c 'export LC_ALL=C; [ "$(uname -s)" = Darwin ] && command -v netstat >/dev/null 2>&1 && command -v awk >/dev/null 2>&1 || { printf "@@unsupported\n"; exit 0; }; """
    r"""printf "@@listeners\n"; """
    r"""{ netstat -an -p tcp 2>/dev/null; netstat -an -p udp 2>/dev/null; } | awk "function fmt(ep, a, p, idx) { idx = match(ep, /\.[^.]+$/); if (idx == 0) return \"\"; a = substr(ep, 1, idx - 1); p = substr(ep, idx + 1); if (p !~ /^[0-9]+$/) return \"\"; if (a == \"*\") return \"*:\" p; if (index(a, \":\") > 0) return \"[\" a \"]:\" p; return a \":\" p } \$1 ~ /^tcp/ && \$6 == \"LISTEN\" { ep = fmt(\$4); if (ep != \"\" && ++c <= 101) print \"tcp LISTEN\", ep } \$1 ~ /^udp/ && \$4 ~ /\.[0-9]+$/ { ep = fmt(\$4); if (ep != \"\" && ++c <= 101) print \"udp UNCONN\", ep }"'""";

const _darwinServiceStates =
    r"""sh -c 'export LC_ALL=C; [ "$(uname -s)" = Darwin ] && command -v launchctl >/dev/null 2>&1 && command -v awk >/dev/null 2>&1 || { printf "@@unsupported\n"; exit 0; }; """
    r"""printf "@@services\n"; """
    r"""{ launchctl list 2>/dev/null || printf "@@failed\n"; } | awk "NR == 1 { next } /^@@failed$/ { failed=1; next } NR <= 102 && NF >= 3 { n = \$3; gsub(/[^A-Za-z0-9_:@.+\-]/, \"_\", n); if (n == \"\") next; if (\$1 == \"-\") print n, \"loaded inactive dead\"; else print n, \"loaded active running\" } END { if (failed) print \"@@failed\" }"'""";

const _unixSystemSummary =
    r"""sh -c 'export LC_ALL=C; os=$(uname -s); case "$os" in FreeBSD|OpenBSD|NetBSD) ;; *) printf "@@unsupported\n"; exit 0 ;; esac; """
    r"""printf "@@system\n%s\n@@kernel\n" "$os"; uname -r; printf "@@architecture\n"; uname -m; """
    r"""l=$(sysctl -n vm.loadavg 2>/dev/null | awk "{ gsub(/[{}]/, \"\"); if (NF >= 3) print \$1, \$2, \$3 }"); [ -n "$l" ] && printf "@@load\n%s\n" "$l"; """
    r"""boot=$(sysctl -n kern.boottime 2>/dev/null | sed -n "s/.* sec = \([0-9]*\),.*/\1/p"); [ -n "$boot" ] && printf "@@uptime\n%s 0\n" "$(( $(date +%s) - boot ))"; """
    r"""m=$(sysctl -n hw.physmem 2>/dev/null | awk "{ if (\$1 ~ /^[0-9]+$/) printf \"MemTotal: %.0f kB\n\", \$1 / 1024 }"); [ -n "$m" ] && printf "@@memory\n%s\n" "$m"'""";

const _unixStorageCapacity =
    r"""sh -c 'export LC_ALL=C; os=$(uname -s); case "$os" in FreeBSD|OpenBSD|NetBSD) ;; *) printf "@@unsupported\n"; exit 0 ;; esac; """
    r"""printf "@@storage\nFilesystem Type 1024-blocks Used Available Capacity Mounted\n"; """
    r"""{ df -kPl 2>/dev/null || printf "@@failed\n"; } | awk "NR == 1 { next } /^@@failed$/ { print; next } NF >= 6 { m = \$6; for (i = 7; i <= NF; i++) m = m \" \" \$i; print \$1, \"local\", \$2, \$3, \$4, \$5, m }"'""";

const _unixProcessSummary =
    r"""sh -c 'export LC_ALL=C; os=$(uname -s); case "$os" in FreeBSD|OpenBSD|NetBSD) ;; *) printf "@@unsupported\n"; exit 0 ;; esac; """
    r"""printf "@@processes\n"; """
    r"""{ ps -axo pid=,pcpu=,pmem=,rss=,comm= 2>/dev/null || printf "@@failed\n"; } | awk "/^@@failed$/ { failed=1; next } NR <= 101 && NF >= 5 { n = \$5; sub(/^.*\//, \"\", n); gsub(/[^A-Za-z0-9_.+:@()\[\]\-]/, \"_\", n); if (n == \"\") n = \"unknown\"; print \$1, \$2, \$3, \$4, n } END { if (failed) print \"@@failed\" }"'""";

const _unixUnsupported = 'sh -c \'printf "@@unsupported\\n"\'';

/// No user-supplied shell, paths, service names or host labels are spliced into these commands.
String diagnosticCommand(DiagnosticTemplate template, {DiagnosticOs? os, bool windows = false}) {
  final target = os ?? (windows ? DiagnosticOs.windows : DiagnosticOs.linux);
  return switch ((target, template)) {
    (DiagnosticOs.linux, DiagnosticTemplate.systemSummary) => _systemSummary,
    (DiagnosticOs.linux, DiagnosticTemplate.storageCapacity) => _storageCapacity,
    (DiagnosticOs.linux, DiagnosticTemplate.processSummary) => _processSummary,
    (DiagnosticOs.linux, DiagnosticTemplate.listeningPorts) => _listeningPorts,
    (DiagnosticOs.linux, DiagnosticTemplate.serviceStates) => _serviceStates,
    (DiagnosticOs.darwin, DiagnosticTemplate.systemSummary) => _darwinSystemSummary,
    (DiagnosticOs.darwin, DiagnosticTemplate.storageCapacity) => _darwinStorageCapacity,
    (DiagnosticOs.darwin, DiagnosticTemplate.processSummary) => _darwinProcessSummary,
    (DiagnosticOs.darwin, DiagnosticTemplate.listeningPorts) => _darwinListeningPorts,
    (DiagnosticOs.darwin, DiagnosticTemplate.serviceStates) => _darwinServiceStates,
    (DiagnosticOs.unix, DiagnosticTemplate.systemSummary) => _unixSystemSummary,
    (DiagnosticOs.unix, DiagnosticTemplate.storageCapacity) => _unixStorageCapacity,
    (DiagnosticOs.unix, DiagnosticTemplate.processSummary) => _unixProcessSummary,
    (DiagnosticOs.unix, DiagnosticTemplate.listeningPorts) => _unixUnsupported,
    (DiagnosticOs.unix, DiagnosticTemplate.serviceStates) => _unixUnsupported,
    (DiagnosticOs.windows, DiagnosticTemplate.systemSummary) => _winSystemSummary,
    (DiagnosticOs.windows, DiagnosticTemplate.storageCapacity) => _winStorageCapacity,
    (DiagnosticOs.windows, DiagnosticTemplate.processSummary) => _winProcessSummary,
    (DiagnosticOs.windows, DiagnosticTemplate.listeningPorts) => _winListeningPorts,
    (DiagnosticOs.windows, DiagnosticTemplate.serviceStates) => _winServiceStates,
  };
}

Map<String, Object?> parseDiagnostic(
  DiagnosticTemplate template,
  String stdout, {
  DiagnosticOs? os,
  bool windows = false,
}) {
  final target = os ?? (windows ? DiagnosticOs.windows : DiagnosticOs.linux);
  if (stdout.length > 65536) return const {'supported': false, 'status': 'outputLimit'};
  final sections = <String, List<String>>{};
  List<String>? current;
  for (final raw in stdout.split('\n')) {
    final line = raw.endsWith('\r') ? raw.substring(0, raw.length - 1) : raw;
    if (line.startsWith('@@')) {
      final key = line.substring(2);
      if (sections.containsKey(key)) return const {'supported': false, 'status': 'invalidOutput'};
      current = sections[key] = [];
    } else if (line.isNotEmpty && current != null) {
      current.add(line);
    }
  }
  if (sections.containsKey('unsupported')) return const {'supported': false, 'status': 'unsupported'};
  return switch (template) {
    DiagnosticTemplate.systemSummary => _parseSystem(sections, os: target),
    DiagnosticTemplate.storageCapacity => _parseStorage(sections, windows: target == DiagnosticOs.windows),
    DiagnosticTemplate.processSummary => _parseRows(sections, 'processes', _processRow),
    DiagnosticTemplate.listeningPorts => _parseRows(sections, 'listeners', _listenerRow),
    DiagnosticTemplate.serviceStates => _parseRows(
      sections,
      'services',
      target == DiagnosticOs.linux ? _serviceRow : _generalServiceRow,
    ),
  };
}

final _space = RegExp(r'\s+');
final _word = RegExp(r'^[A-Za-z0-9_.+\-]{1,128}$');

Map<String, Object?> _parseRows(
  Map<String, List<String>> sections,
  String section,
  Map<String, Object?>? Function(String) parseRow,
) {
  if (sections.keys.any((key) => key != section && key != 'failed') ||
      !sections.containsKey(section) ||
      (sections['failed']?.isNotEmpty ?? false)) {
    return const {'supported': false, 'status': 'invalidOutput'};
  }
  final lines = sections[section]!;
  final entries = <Map<String, Object?>>[];
  var skipped = 0;
  for (final line in lines.take(100)) {
    final entry = parseRow(line);
    if (entry == null) {
      skipped++;
    } else {
      entries.add(entry);
    }
  }
  final truncated = lines.length > 100;
  final unknownState = entries.any(
    (entry) => entry['loadState'] == 'unknown' || entry['activeState'] == 'unknown' || entry['subState'] == 'unknown',
  );
  return {
    'supported': true,
    'status': sections.containsKey('failed') || entries.isEmpty
        ? 'unknown'
        : skipped > 0 || truncated || unknownState
        ? 'partial'
        : 'ok',
    section: entries,
    'truncated': truncated,
    if (skipped > 0) 'skipped': skipped,
  };
}

final _process = RegExp(r'^\s*(\d+)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s+(\d+)\s+(\S+)\s*$');
final _processName = RegExp(r'^[A-Za-z0-9_.+:/@()\[\]\-]{1,128}$');

Map<String, Object?>? _processRow(String line) {
  final match = _process.firstMatch(line);
  if (match == null || !_processName.hasMatch(match[5]!)) return null;
  final pid = int.tryParse(match[1]!);
  final cpu = _number(match[2]!);
  final memory = _number(match[3]!);
  final resident = int.tryParse(match[4]!);
  if (pid == null ||
      pid < 1 ||
      pid > 2147483647 ||
      cpu == null ||
      memory == null ||
      memory > 100 ||
      resident == null ||
      resident > _maxSafeInteger) {
    return null;
  }
  return {'pid': pid, 'name': match[5], 'cpuPercent': cpu, 'memoryPercent': memory, 'residentKib': resident};
}

Map<String, Object?>? _listenerRow(String line) {
  final fields = line.trim().split(_space);
  if (fields.length != 3 ||
      !(fields[0] == 'tcp' && fields[1] == 'LISTEN' || fields[0] == 'udp' && fields[1] == 'UNCONN')) {
    return null;
  }
  final endpoint = fields[2];
  final separator = endpoint.lastIndexOf(':');
  if (separator < 1) return null;
  var address = endpoint.substring(0, separator);
  final portText = endpoint.substring(separator + 1);
  if (!RegExp(r'^\d{1,5}$').hasMatch(portText)) return null;
  final port = int.parse(portText);
  if (port < 1 || port > 65535) return null;
  if (address.startsWith('[') && address.endsWith(']')) {
    address = address.substring(1, address.length - 1);
    if (!address.contains(':')) return null;
  }
  if (!_numericAddress(address)) return null;
  return {'protocol': fields[0], 'address': address, 'port': port};
}

bool _numericAddress(String address) {
  if (address == '*') return true;
  if (address.length > 110) return false;
  final scoped = address.split('%');
  if (scoped.length > 2 || (scoped.length == 2 && !RegExp(r'^[A-Za-z0-9_.:\-]{1,64}$').hasMatch(scoped[1]))) {
    return false;
  }
  final ip = scoped.first;
  try {
    if (ip.contains(':')) {
      Uri.parseIPv6Address(ip);
    } else {
      if (scoped.length != 1) return false;
      Uri.parseIPv4Address(ip);
    }
    return true;
  } on FormatException {
    return false;
  }
}

final _serviceName = RegExp(r'^(?:[A-Za-z0-9_:@.+\-]|\\x[0-9A-Fa-f]{2}){1,240}\.service$');
const _loadStates = {'stub', 'loaded', 'not-found', 'bad-setting', 'error', 'merged', 'masked'};
const _activeStates = {
  'active',
  'reloading',
  'inactive',
  'failed',
  'activating',
  'deactivating',
  'maintenance',
  'refreshing',
};
const _subStates = {
  'dead',
  'condition',
  'start-pre',
  'start',
  'start-post',
  'running',
  'exited',
  'reload',
  'reload-signal',
  'reload-notify',
  'stop',
  'stop-watchdog',
  'stop-sigterm',
  'stop-sigkill',
  'stop-post',
  'final-watchdog',
  'final-sigterm',
  'final-sigkill',
  'failed',
  'auto-restart',
  'auto-restart-queued',
  'cleaning',
  'dead-before-auto-restart',
  'failed-before-auto-restart',
};

final _generalServiceName = RegExp(r'^[A-Za-z0-9_:@.+\-]{1,240}$');

Map<String, Object?>? _serviceRow(String line) {
  final fields = line.trim().split(_space);
  if (fields.length != 4 ||
      fields[0].length > 255 ||
      !_serviceName.hasMatch(fields[0]) ||
      fields.skip(1).any((field) => !_word.hasMatch(field))) {
    return null;
  }
  return {
    'name': fields[0],
    'loadState': _loadStates.contains(fields[1]) ? fields[1] : 'unknown',
    'activeState': _activeStates.contains(fields[2]) ? fields[2] : 'unknown',
    'subState': _subStates.contains(fields[3]) ? fields[3] : 'unknown',
  };
}

Map<String, Object?>? _generalServiceRow(String line) {
  final fields = line.trim().split(_space);
  if (fields.length != 4 ||
      fields[0].length > 255 ||
      !_generalServiceName.hasMatch(fields[0]) ||
      fields.skip(1).any((field) => !_word.hasMatch(field))) {
    return null;
  }
  return {
    'name': fields[0],
    'loadState': _loadStates.contains(fields[1]) ? fields[1] : 'unknown',
    'activeState': _activeStates.contains(fields[2]) ? fields[2] : 'unknown',
    'subState': _subStates.contains(fields[3]) ? fields[3] : 'unknown',
  };
}

Map<String, Object?> _parseSystem(Map<String, List<String>> sections, {DiagnosticOs os = DiagnosticOs.linux}) {
  final systemName = sections['system']?.length == 1 ? sections['system']!.single : null;
  final validSystem = switch (os) {
    DiagnosticOs.linux => systemName == 'Linux',
    DiagnosticOs.darwin => systemName == 'Darwin',
    DiagnosticOs.windows => systemName == 'Windows',
    DiagnosticOs.unix => const {'FreeBSD', 'OpenBSD', 'NetBSD'}.contains(systemName),
  };
  if (sections.keys.any(
        (key) => !const {'system', 'kernel', 'architecture', 'load', 'uptime', 'memory'}.contains(key),
      ) ||
      !validSystem) {
    return const {'supported': false, 'status': 'invalidOutput'};
  }
  final result = <String, Object?>{'supported': true, 'system': systemName};
  final missing = <String>[];
  for (final field in const ['kernel', 'architecture']) {
    final lines = sections[field];
    if (lines != null && lines.length == 1 && _word.hasMatch(lines.single)) {
      result[field] = lines.single;
    } else {
      missing.add(field);
    }
  }
  final loadLines = sections['load'];
  final load = loadLines?.length == 1 ? loadLines!.single.trim().split(_space).take(3).map(_number).toList() : null;
  if (load != null && load.length == 3 && load.every((value) => value != null)) {
    result['load'] = load;
  } else if (os != DiagnosticOs.windows) {
    missing.add('load');
  }
  final uptimeLines = sections['uptime'];
  final uptime = uptimeLines?.length == 1 ? _number(uptimeLines!.single.trim().split(_space).first) : null;
  if (uptime != null) {
    result['uptimeSeconds'] = uptime;
  } else {
    missing.add('uptimeSeconds');
  }
  const fields = {
    'MemTotal': 'totalKib',
    'MemAvailable': 'availableKib',
    'SwapTotal': 'swapTotalKib',
    'SwapFree': 'swapFreeKib',
  };
  final memory = <String, Object?>{};
  for (final line in sections['memory'] ?? const <String>[]) {
    final match = RegExp(r'^(MemTotal|MemAvailable|SwapTotal|SwapFree):\s+(\d+)\s+kB$').firstMatch(line);
    if (match == null) continue;
    final key = fields[match[1]]!;
    if (memory.containsKey(key)) return const {'supported': false, 'status': 'invalidOutput'};
    final value = int.tryParse(match[2]!);
    if (value != null && value <= _maxSafeInteger) memory[key] = value;
  }
  if (memory.isNotEmpty) result['memory'] = memory;
  if (memory.length != fields.length) missing.add('memory');
  result['status'] = missing.isEmpty ? 'ok' : 'partial';
  if (missing.isNotEmpty) result['missing'] = missing;
  return result;
}

const _maxSafeInteger = 9007199254740991;

double? _number(String value) {
  final parsed = double.tryParse(value);
  return parsed != null && parsed.isFinite && parsed >= 0 && parsed <= _maxSafeInteger ? parsed : null;
}

final _windowsMount = RegExp(r'^[A-Za-z]:\\?$');

Map<String, Object?> _parseStorage(Map<String, List<String>> sections, {bool windows = false}) {
  if (sections.keys.any((key) => !const {'storage', 'failed'}.contains(key)) || !sections.containsKey('storage')) {
    return const {'supported': false, 'status': 'invalidOutput'};
  }
  final lines = sections['storage']!;
  final entries = <Map<String, Object?>>[];
  var skipped = 0, truncated = false;
  for (final line in lines.skip(1)) {
    final match = RegExp(r'^\S+\s+(\S+)\s+(\d+)\s+(\d+)\s+(\d+)\s+\d+%\s+(.+)$').firstMatch(line);
    if (match == null) {
      skipped++;
      continue;
    }
    final type = match[1]!, mount = match[5]!;
    final total = int.tryParse(match[2]!), used = int.tryParse(match[3]!), available = int.tryParse(match[4]!);
    final validMount = windows ? _windowsMount.hasMatch(mount) : mount.startsWith('/');
    if (!_word.hasMatch(type) ||
        mount.length > 1024 ||
        !validMount ||
        RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(mount) ||
        total == null ||
        used == null ||
        available == null ||
        [total, used, available].any((value) => value > _maxSafeInteger)) {
      skipped++;
      continue;
    }
    if (entries.length == 100) {
      truncated = true;
      continue;
    }
    entries.add({
      'filesystemType': type,
      'mount': mount,
      'totalKib': total,
      'usedKib': used,
      'availableKib': available,
    });
  }
  return {
    'supported': true,
    'status': sections.containsKey('failed')
        ? 'failed'
        : entries.isEmpty
        ? 'missing'
        : skipped > 0
        ? 'partial'
        : 'ok',
    'filesystems': entries,
    'truncated': truncated,
    if (skipped > 0) 'skipped': skipped,
  };
}
