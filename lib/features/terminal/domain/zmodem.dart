/// One ZMODEM file visible in the terminal (docs/MODULES.md §3).
enum ZModemDirection { download, upload }

enum ZModemStatus { running, completed, cancelled, failed }

class ZModemTransfer {
  const ZModemTransfer({
    required this.name,
    required this.direction,
    required this.status,
    this.total,
    this.done = 0,
    this.path,
  });

  final String name;
  final ZModemDirection direction;
  final ZModemStatus status;
  final int? total;
  final int done;

  /// Final local path of a completed download.
  final String? path;

  bool get running => status == ZModemStatus.running;
  bool get upload => direction == ZModemDirection.upload;

  double? get fraction {
    if (status == ZModemStatus.completed) return 1;
    final length = total;
    if (length == null || length <= 0) return null;
    return (done / length).clamp(0.0, 1.0);
  }

  ZModemTransfer copyWith({ZModemStatus? status, int? done, String? path}) => ZModemTransfer(
    name: name,
    direction: direction,
    status: status ?? this.status,
    total: total,
    done: done ?? this.done,
    path: path ?? this.path,
  );
}

/// A local name for a remote offer: basename only, no control, path or reserved characters.
String zmodemFileName(String pathname) {
  final base = pathname.replaceAll('\\', '/').split('/').last;
  final cleaned = String.fromCharCodes(base.codeUnits.where((c) => c >= 0x20 && c != 0x7f))
      .replaceAll(RegExp(r'[<>:"/\\|?*]'), '_')
      .trim();
  final name = cleaned.isEmpty || cleaned == '.' || cleaned == '..' ? 'download' : cleaned;
  final clipped = name.length > 200 ? name.substring(0, 200).trim() : name;
  const reserved = {
    'CON', 'PRN', 'AUX', 'NUL', //
    'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
    'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
  };
  if (reserved.contains(clipped.toUpperCase())) return '_$clipped';
  return clipped.isEmpty ? 'download' : clipped;
}
