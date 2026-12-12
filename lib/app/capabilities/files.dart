import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../foundation/file_system.dart';
import '../../foundation/ids.dart';
import '../../foundation/result.dart';
import '../../features/capabilities/api.dart';
import '../../features/hosts/api.dart';
import '../../features/files/api.dart';
import '../../features/ai/api.dart' show localSensitiveExcludes;
import '../../foundation/secret_redaction.dart';
import '../mcp/controller.dart';
import 'local_files.dart';
import '../../design/interface_style.dart';

Map<String, Object?> fileEntryDto(FileEntry e) => {
  'name': e.name,
  'kind': e.kind.name,
  if (e.size != null) 'size': e.size,
  if (e.modified != null) 'modified': e.modified!.toIso8601String(),
  if (e.mode != null) 'mode': e.mode!.toRadixString(8),
  if (e.owner != null) 'owner': e.owner,
  if (e.linkToDir) 'linkToDir': true,
};

Map<String, Object?> transferDto(Transfer t) => {
  'id': t.id.value,
  'state': t.state.name,
  'source': t.source.toJson(),
  'target': t.target.toJson(),
  'bytes': t.bytes,
  if (t.total != null) 'total': t.total,
  'files': t.files,
  if (t.totalFiles != null) 'totalFiles': t.totalFiles,
  if (t.skipped > 0) 'skipped': t.skipped,
  if (t.error != null) 'error': t.error,
};

const _hostProp = {'type': 'string', 'description': 'saved host ID; the agent always requires one'};
const _pathProp = {'type': 'string', 'description': 'absolute path'};

/// File and transfer use cases for the palette and, after review, the agent. Remote writes are separate
/// capabilities with their own effect, so policy can tell a listing from a delete (docs/CONTRACTS.md §3).
List<Capability> fileCapabilities(Ref ref) {
  FileSystems pool() => ref.read(fileSystemsProvider);
  TransferManager transfers() => ref.read(transfersProvider.notifier);

  /// Runs [body] on the file system of `hostId` (none for this computer), mapping file errors to results.
  Future<Result<Object?>> on(
    Args a,
    RequestContext c,
    Future<Object?> Function(FileSystem fs, RequestContext current) body,
  ) async {
    try {
      _checkRequest(c);
    } on OpFailure catch (e) {
      return Err(AppError(e.code));
    }
    final id = a.optional<String>('hostId');
    if (c.origin.isAgent && id == null) return const Err(AppError('denied'));
    if (id != null && pool().host(HostId(id)) == null) return const Err(AppError('notFound', detail: 'host'));
    final FsHandle handle;
    try {
      handle = await pool().acquire(
        id == null ? null : HostId(id),
        c.origin == Origin.externalAgent ? const NoPrompts() : transfers().ui?.prompts ?? const NoPrompts(),
        cancel: c.cancellation,
        deadline: c.deadline,
        isAuthorized: () => c.isCurrent,
      );
    } on FsError catch (e) {
      try {
        _checkRequest(c);
      } on OpFailure catch (stopped) {
        return Err(AppError(stopped.code));
      }
      return Err(AppError(e.kind.name, detail: c.origin.isAgent ? '' : e.detail));
    } on Object catch (e) {
      return Err(AppError('connect', detail: c.origin.isAgent ? '' : '$e'));
    }
    final current = c.origin.isAgent ? c.withAuthorization(() => handle.isCurrent) : c;
    try {
      _checkRequest(current);
      if (c.origin.isAgent) {
        for (final key in ['path', 'from', 'to']) {
          final path = a.optional<String>(key);
          if (path != null) await _checkedPath(handle.fs, path, context: current, mayBeMissing: true);
        }
      }
      _checkRequest(current);
      return Ok(await body(handle.fs, current));
    } on FsError catch (e) {
      return Err(AppError(e.kind.name, detail: c.origin.isAgent ? '' : e.detail, retryable: e.kind == FsFailure.lost));
    } on OpFailure catch (e) {
      return Err(AppError(e.code, detail: c.origin.isAgent ? '' : e.detail));
    } finally {
      handle.release();
    }
  }

  Host? hostArg(Args a, String key) {
    final id = a.optional<String>(key);
    return id == null ? null : pool().host(HostId(id));
  }

  TransferId transferArg(Args a) => TransferId(a.require<String>('transferId'));

  return [
    FunctionCapability(
      'file.list',
      Effect.query,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'hostId': _hostProp,
          'path': _pathProp,
          'offset': {'type': 'integer', 'minimum': 0},
        },
        'required': ['path'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) => on(a, c, (fs, c) => listFiles(fs, a, c)),
    ),
    FunctionCapability(
      'file.stat',
      Effect.query,
      inputSchema: const {
        'type': 'object',
        'properties': {'hostId': _hostProp, 'path': _pathProp},
        'required': ['path'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) => on(a, c, (fs, c) async {
        final e = await fs.stat(a.require<String>('path'));
        return e == null ? null : fileEntryDto(e);
      }),
    ),
    FunctionCapability(
      'file.read',
      Effect.query,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'hostId': _hostProp,
          'path': _pathProp,
          'offset': {'type': 'integer', 'minimum': 0, 'maximum': 262144},
        },
        'required': ['path'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) => on(a, c, (fs, c) => readTextFile(fs, a, context: c)),
    ),
    FunctionCapability(
      'file.write',
      Effect.remoteWrite,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'hostId': _hostProp,
          'path': _pathProp,
          'text': {'type': 'string', 'maxLength': 262144},
          'overwrite': {'type': 'boolean'},
          'expectedSha256': {
            'type': 'string',
            'minLength': 64,
            'maxLength': 64,
            'pattern': r'^[0-9a-f]{64}$',
            'description': 'Full-file sha256 returned by files_read; required when replacing an existing file',
          },
        },
        'required': ['path', 'text'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) => on(a, c, (fs, c) => writeTextFile(fs, a, context: c)),
    ),
    FunctionCapability(
      'file.edit',
      Effect.remoteWrite,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'hostId': _hostProp,
          'path': _pathProp,
          'oldText': {'type': 'string', 'minLength': 1, 'maxLength': 16384},
          'newText': {'type': 'string', 'maxLength': 16384},
          'expectedSha256': {
            'type': 'string',
            'minLength': 64,
            'maxLength': 64,
            'pattern': r'^[0-9a-f]{64}$',
            'description': 'Full-file sha256 returned by files_read',
          },
        },
        'required': ['path', 'oldText', 'newText'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) => on(a, c, (fs, c) => editTextFile(fs, a, context: c)),
    ),
    FunctionCapability(
      'file.search',
      Effect.query,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'hostId': _hostProp,
          'path': _pathProp,
          'name': {'type': 'string', 'minLength': 1, 'maxLength': 128, 'description': 'file name pattern with * and ?'},
          'query': {'type': 'string', 'minLength': 1, 'maxLength': 256, 'description': 'case-insensitive text'},
        },
        'required': ['path'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) => on(a, c, (fs, c) => searchFiles(fs, a, context: c)),
    ),
    FunctionCapability(
      'file.mkdir',
      Effect.remoteWrite,
      inputSchema: const {
        'type': 'object',
        'properties': {'hostId': _hostProp, 'path': _pathProp},
        'required': ['path'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) => on(a, c, (fs, c) => fs.mkdir(a.require<String>('path'))),
    ),
    FunctionCapability(
      'file.rename',
      Effect.remoteWrite,
      inputSchema: const {
        'type': 'object',
        'properties': {'hostId': _hostProp, 'from': _pathProp, 'to': _pathProp},
        'required': ['from', 'to'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) => on(
        a,
        c,
        (fs, c) => fs.rename(a.require<String>('from'), a.require<String>('to'), checkCurrent: () => _checkRequest(c)),
      ),
    ),
    FunctionCapability(
      'file.delete',
      Effect.remoteWrite,
      inputSchema: const {
        'type': 'object',
        'properties': {'hostId': _hostProp, 'path': _pathProp},
        'required': ['path'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) => on(a, c, (fs, c) async {
        final path = a.require<String>('path');
        final e = await fs.stat(path);
        if (e == null) throw const FsError(FsFailure.notFound);
        _checkRequest(c);
        await deleteTree(
          fs,
          path,
          e,
          cancel: c.cancellation,
          deadline: c.deadline,
          checkCurrent: () => _checkRequest(c),
        );
        return null;
      }),
    ),
    FunctionCapability(
      'transfer.list',
      Effect.query,
      (_, c) async => Ok([
        for (final t in ref.read(transfersProvider))
          if (!t.sessionOnly &&
              (c.authority is! McpCall ||
                  t.source.host != null &&
                      t.target.host != null &&
                      (c.authority as McpCall).canSeeHost(t.source.host!) &&
                      (c.authority as McpCall).canSeeHost(t.target.host!)))
            c.origin.isAgent
                ? {
                    'id': t.id.value,
                    'state': t.state.name,
                    'bytes': t.bytes,
                    if (t.total != null) 'total': t.total,
                    'files': t.files,
                    if (t.totalFiles != null) 'totalFiles': t.totalFiles,
                    if (t.skipped > 0) 'skipped': t.skipped,
                    if (t.error != null) 'error': t.error,
                  }
                : transferDto(t),
      ]),
      agentExposed: true,
      externalAgentExposed: true,
    ),
    FunctionCapability(
      'transfer.enqueue',
      Effect.remoteWrite,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'fromHostId': _hostProp,
          'paths': {
            'type': 'array',
            'items': {'type': 'string'},
          },
          'toHostId': _hostProp,
          'targetDir': {
            'type': 'string',
            'description': 'absolute remote path, or a path relative to toGrantId for this computer',
          },
          'fromGrantId': {'type': 'string', 'description': 'local grant whose relative paths are uploaded'},
          'toGrantId': {'type': 'string', 'description': 'local write grant that receives a download'},
          'exclude': {
            'type': 'array',
            'maxItems': 64,
            'items': {'type': 'string', 'minLength': 1, 'maxLength': 128},
            'description': 'name patterns with * and ? left out of directory copies',
          },
        },
        'required': ['paths', 'targetDir'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) async {
        _checkRequest(c);
        final from = hostArg(a, 'fromHostId'), to = hostArg(a, 'toHostId');
        if ((a.has('fromHostId') && from == null) || (a.has('toHostId') && to == null)) {
          return const Err(AppError('notFound', detail: 'host'));
        }
        final paths = a.require<List<Object?>>('paths');
        if (paths.isEmpty || paths.any((p) => p is! String)) throw ArgumentError.value(paths, 'paths', 'strings');
        var sources = paths.cast<String>(), targetDir = a.require<String>('targetDir');
        final exclude = [for (final pattern in a.optional<List<Object?>>('exclude') ?? const []) '$pattern'];
        if (exclude.any((pattern) => pattern.isEmpty || pattern.contains('/') || pattern.contains(r'\'))) {
          return const Err(AppError('invalidArgument'));
        }
        if (c.origin.isAgent) {
          final fromGrant = a.optional<String>('fromGrantId'), toGrant = a.optional<String>('toGrantId');
          // Each end is exactly one of a saved host or a local grant, and this computer may be only one of them.
          if ((fromGrant != null) == a.has('fromHostId') || (toGrant != null) == a.has('toHostId')) {
            return const Err(AppError('invalidArgument'));
          }
          if (fromGrant != null && toGrant != null) return const Err(AppError('unsupported'));
          final handle = await pool().acquire(null, const NoPrompts());
          try {
            if (fromGrant != null) {
              final grant = agentLocalGrant(ref, c, fromGrant);
              if (grant == null) return const Err(AppError('expired'));
              sources = [for (final path in sources) await resolveGrantPath(handle.fs, grant, path)];
              exclude.insertAll(0, localSensitiveExcludes);
            }
            if (toGrant != null) {
              final grant = agentLocalGrant(ref, c, toGrant);
              if (grant == null) return const Err(AppError('expired'));
              if (!grant.write || !grant.directory) return const Err(AppError('denied'));
              targetDir = await resolveGrantPath(handle.fs, grant, targetDir, directory: true);
            }
          } on FsError catch (e) {
            return Err(AppError(e.kind.name));
          } on OpFailure catch (e) {
            return Err(AppError(e.code));
          } finally {
            handle.release();
          }
          _checkRequest(c);
        }
        final ids = transfers().enqueue(
          from: from,
          paths: sources,
          to: to,
          targetDir: targetDir,
          cancel: c.origin.isAgent ? c.cancellation : null,
          deadline: c.origin.isAgent ? c.deadline : null,
          isAuthorized: c.origin.isAgent ? () => c.isCurrent : null,
          exclude: exclude,
        );
        return Ok({
          'transferIds': [for (final id in ids) id.value],
        });
      },
    ),
    FunctionCapability(
      'transfer.cancel',
      Effect.localChange,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'transferId': {'type': 'string'},
        },
        'required': ['transferId'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, _) async {
        final id = transferArg(a);
        if (transfers().byId(id) == null) return const Err(AppError('notFound', detail: 'transfer'));
        await transfers().cancel(id);
        return const Ok(null);
      },
    ),
    FunctionCapability(
      'transfer.retry',
      Effect.remoteWrite,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'transferId': {'type': 'string'},
        },
        'required': ['transferId'],
      },
      (a, _) async {
        final id = transferArg(a);
        final t = transfers().byId(id);
        if (t == null) return const Err(AppError('notFound', detail: 'transfer'));
        if (!t.state.canRetry) return const Err(AppError('cannotRetry'));
        await transfers().retry(id);
        return const Ok(null);
      },
    ),
    FunctionCapability(
      'transfer.pause',
      Effect.localChange,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'transferId': {'type': 'string'},
        },
        'required': ['transferId'],
      },
      (a, _) async {
        final id = transferArg(a);
        if (transfers().byId(id) == null) return const Err(AppError('notFound', detail: 'transfer'));
        transfers().pause(id);
        return const Ok(null);
      },
    ),
    FunctionCapability(
      'transfer.resume',
      Effect.remoteWrite,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'transferId': {'type': 'string'},
        },
        'required': ['transferId'],
      },
      (a, _) async {
        final id = transferArg(a);
        final t = transfers().byId(id);
        if (t == null) return const Err(AppError('notFound', detail: 'transfer'));
        if (t.state != TransferState.paused &&
            !(t.state == TransferState.interrupted && t.checkpoint?.settled == true)) {
          return const Err(AppError('cannotResume'));
        }
        transfers().resume(id);
        return const Ok(null);
      },
    ),
  ];
}

// 12 KiB keeps JSON escaping (tabs, newlines) inside the agent's per-call result budget.
const _maxTextBytes = 256 * 1024, _pageBytes = 12 * 1024;
const _maxDirectoryScan = 10000;

void _checkRequest(RequestContext? context) {
  if (context?.cancellation?.isCancelled ?? false) throw const OpFailure('cancelled');
  if (context?.deadline case final deadline? when !DateTime.now().isBefore(deadline)) {
    throw const OpFailure('deadlineExceeded');
  }
  if (context != null && !context.isCurrent) throw const OpFailure('scopeChanged');
}

void _checkAgentPath(String path) {
  if (!path.startsWith('/') || path.contains('\x00')) throw const OpFailure('invalidArgument');
  final parts = path.toLowerCase().split('/').where((p) => p.isNotEmpty).toList();
  if (parts.any((p) => p == '.' || p == '..')) throw const OpFailure('invalidArgument');
  const privateParts = {
    '.ssh',
    '.gnupg',
    '.aws',
    '.azure',
    '.kube',
    '.docker',
    '.netrc',
    '.npmrc',
    '.pypirc',
    '.git-credentials',
    '.bash_history',
    '.zsh_history',
    '.python_history',
    '.mysql_history',
    '.psql_history',
  };
  if (parts.isNotEmpty && {'proc', 'sys', 'dev'}.contains(parts.first)) throw const OpFailure('denied');
  // Distinct from a policy denial: the user's secret filtering refuses these and can be turned off.
  if (SecretFilter.enabled &&
      (parts.any((p) => privateParts.contains(p) || p == '.env' || p.startsWith('.env.')) ||
          RegExp(r'^/etc/(?:shadow|gshadow|ssh)(?:/|$)').hasMatch(path.toLowerCase()) ||
          RegExp(r'\.(?:pem|key|p12|pfx|kdbx)$').hasMatch(path.toLowerCase()) ||
          RegExp(r'/\.config/(?:gcloud|gh|rclone)(?:/|$)').hasMatch(path.toLowerCase()) ||
          RegExp(r'/id_(?:rsa|dsa|ecdsa|ed25519)(?:\.|$)').hasMatch(path.toLowerCase()))) {
    throw const OpFailure('sensitive');
  }
}

Future<String> _checkedPath(FileSystem fs, String path, {RequestContext? context, bool mayBeMissing = false}) async {
  _checkRequest(context);
  _checkAgentPath(path);
  final entry = await fs.stat(path);
  _checkRequest(context);
  final String canonical;
  if (entry == null && mayBeMissing) {
    canonical = fs.style.join(await fs.resolve(fs.style.parent(path)), fs.style.name(path));
  } else {
    if (entry == null) throw const FsError(FsFailure.notFound);
    canonical = await fs.resolve(path);
  }
  _checkRequest(context);
  _checkAgentPath(canonical);
  return canonical;
}

Future<Object?> listFiles(FileSystem fs, Args a, RequestContext c, {String? at}) async {
  final path = at ?? a.require<String>('path');
  if (!c.origin.isAgent) return [for (final e in await fs.list(path)) fileEntryDto(e)];
  final offset = a.optional<int>('offset') ?? 0;
  if (offset < 0 || offset >= _maxDirectoryScan) throw const OpFailure('invalidArgument');
  if (fs is! BoundedFileListing) throw const FsError(FsFailure.unsupported, 'boundedListing');
  _checkRequest(c);
  final listing = await (fs as BoundedFileListing).listBounded(
    path,
    maxScanned: _maxDirectoryScan,
    cancel: c.cancellation,
  );
  _checkRequest(c);
  final entries = listing.entries, page = <Map<String, Object?>>[];
  var bytes = 2;
  for (final entry in entries.skip(offset)) {
    final dto = fileEntryDto(entry), size = utf8.encode(jsonEncode(dto)).length + 1;
    if (size > 24000) throw const FsError(FsFailure.unsupported, 'entryTooLarge');
    if (page.length == 200 || bytes + size > 24000) break;
    page.add(dto);
    bytes += size;
  }
  return {
    'entries': page,
    'total': listing.complete ? entries.length : null,
    'scanned': listing.scanned,
    'complete': listing.complete,
    'nextOffset': offset + page.length < entries.length ? offset + page.length : null,
  };
}

Future<Uint8List> _readTextBytes(FileSystem fs, String path, RequestContext? context) async {
  _checkRequest(context);
  final entry = await fs.stat(path);
  _checkRequest(context);
  if (entry == null) throw const FsError(FsFailure.notFound);
  if (entry.kind != FileKind.file) throw const FsError(FsFailure.unsupported, 'notFile');
  if (entry.size case final size? when size > _maxTextBytes) {
    throw const FsError(FsFailure.unsupported, 'tooLarge');
  }
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in fs.read(path)) {
    _checkRequest(context);
    if (bytes.length + chunk.length > _maxTextBytes) throw const FsError(FsFailure.unsupported, 'tooLarge');
    bytes.add(chunk);
  }
  _checkRequest(context);
  final raw = bytes.takeBytes();
  if (raw.any((byte) => byte < 32 && byte != 9 && byte != 10 && byte != 13 || byte == 127)) {
    throw const FsError(FsFailure.unsupported, 'binary');
  }
  try {
    utf8.decode(raw);
  } on FormatException {
    throw const FsError(FsFailure.unsupported, 'encoding');
  }
  return raw;
}

/// Redacts the whole bounded file before returning a page, so secrets cannot hide across page boundaries.
Future<Object?> readTextFile(FileSystem fs, Args a, {RequestContext? context}) async {
  final path = a.require<String>('path');
  final canonical = await _checkedPath(fs, path, context: context);
  return readTextPage(fs, canonical, path, a.optional<int>('offset') ?? 0, context: context);
}

/// One page of a checked [canonical] text file; [shown] is the path the caller named, returned in place of it.
Future<Object?> readTextPage(
  FileSystem fs,
  String canonical,
  String shown,
  int offset, {
  RequestContext? context,
}) async {
  final path = shown;
  final file = await _readTextBytes(fs, canonical, context);
  final redaction = redactSecrets(utf8.decode(file));
  final raw = redaction.count == 0 ? file : utf8.encode(redaction.text);
  if (offset < 0 || offset > raw.length || offset < raw.length && (raw[offset] & 0xC0) == 0x80) {
    throw const OpFailure('invalidArgument');
  }
  var end = (offset + _pageBytes).clamp(0, raw.length);
  while (end < raw.length && end > offset && (raw[end] & 0xC0) == 0x80) {
    end--;
  }
  return {
    'path': path,
    'text': utf8.decode(raw.sublist(offset, end)),
    'sha256': fileTextSha256(file),
    'offset': offset,
    'nextOffset': end < raw.length ? end : null,
    'eof': end == raw.length,
    'size': raw.length,
    if (redaction.count > 0) 'redacted': redaction.count,
  };
}

/// Empty staging is made private before any content is written; replacements preserve the original mode.
Future<Object?> writeTextFile(FileSystem fs, Args a, {RequestContext? context}) async {
  final path = a.require<String>('path');
  final canonical = await _checkedPath(fs, path, context: context, mayBeMissing: true);
  final text = a.require<String>('text'), bytes = utf8.encode(a.require<String>('text'));
  if (text.contains('\x00')) throw const FsError(FsFailure.unsupported, 'nul');
  if (bytes.length > _maxTextBytes) throw const FsError(FsFailure.unsupported, 'tooLarge');
  final existing = await fs.stat(path);
  _checkRequest(context);
  if (existing != null && existing.kind != FileKind.file) throw const FsError(FsFailure.unsupported, 'notFile');
  if (existing != null && !(a.optional<bool>('overwrite') ?? false)) throw const FsError(FsFailure.exists);
  if (existing != null && !fs.canReplace) throw const FsError(FsFailure.unsupported, 'atomicReplace');
  if (!fs.canChmod || existing != null && existing.mode == null) {
    throw const FsError(FsFailure.unsupported, 'privateStaging');
  }
  final expected = a.optional<String>('expectedSha256');
  if (existing != null && (expected == null || !RegExp(r'^[0-9a-f]{64}$').hasMatch(expected))) {
    throw const OpFailure('invalidArgument');
  }
  // A redacted read written back would replace the real values with the mark.
  if (text.contains(redactedMark)) {
    final before = existing == null
        ? 0
        : redactedMark.allMatches(utf8.decode(await _readTextBytes(fs, canonical, context))).length;
    if (redactedMark.allMatches(text).length > before) throw const OpFailure('redacted');
  }
  Future<void> checkBaseline() async {
    _checkRequest(context);
    final now = await fs.stat(path);
    _checkRequest(context);
    if (existing == null) {
      if (now != null) throw const OpFailure('conflict');
    } else {
      if (now == null || !existing.sameAs(now) || now.mode != existing.mode) throw const OpFailure('conflict');
      if (fileTextSha256(await _readTextBytes(fs, canonical, context)) != expected) {
        throw const OpFailure('conflict');
      }
    }
    if (await _checkedPath(fs, path, context: context, mayBeMissing: true) != canonical) {
      throw const OpFailure('conflict');
    }
    _checkRequest(context);
  }

  await checkBaseline();
  final temp = '$canonical.sshairy-tmp-${newId()}';
  // The unique name makes anything created under it ours, even when a revoked check interrupts the create.
  var owned = true;
  try {
    _checkRequest(context);
    await fs.create(
      temp,
      const Stream<Uint8List>.empty(),
      cancel: context?.cancellation,
      checkCurrent: () => _checkRequest(context),
    );
    _checkRequest(context);
    await fs.chmod(temp, 0x180);
    final private = await fs.stat(temp);
    if (private?.mode != 0x180) throw const FsError(FsFailure.permission, 'privateStaging');
    _checkRequest(context);
    final written = await fs.append(
      temp,
      Stream.value(Uint8List.fromList(bytes)),
      offset: 0,
      cancel: context?.cancellation,
      checkCurrent: () => _checkRequest(context),
    );
    _checkRequest(context);
    final staged = await fs.stat(temp);
    if (written != bytes.length || staged?.size != bytes.length) throw const OpFailure('sizeMismatch');
    if (existing?.mode case final mode?) {
      _checkRequest(context);
      await fs.chmod(temp, mode);
      if ((await fs.stat(temp))?.mode != mode) throw const FsError(FsFailure.permission, 'preserveMode');
    }
    await checkBaseline();
    _checkRequest(context);
    if (existing == null) {
      await fs.rename(temp, canonical, checkCurrent: () => _checkRequest(context));
    } else {
      await fs.replace(temp, canonical, checkCurrent: () => _checkRequest(context));
    }
    owned = false;
    return {'path': path, 'bytes': bytes.length, 'created': existing == null, 'sha256': fileTextSha256(bytes)};
  } finally {
    if (owned) {
      await fs.delete(temp).timeout(const Duration(seconds: 5)).then((_) {}, onError: (Object _) {});
    }
  }
}

/// Replaces the single exact occurrence of `oldText`; the write rechecks the baseline that was read.
Future<Object?> editTextFile(FileSystem fs, Args a, {RequestContext? context}) async {
  final path = a.require<String>('path');
  final oldText = a.require<String>('oldText'), newText = a.require<String>('newText');
  if (oldText.isEmpty || oldText == newText) throw const OpFailure('invalidArgument');
  final canonical = await _checkedPath(fs, path, context: context);
  final raw = await _readTextBytes(fs, canonical, context);
  final baseline = fileTextSha256(raw);
  if (a.optional<String>('expectedSha256') case final expected? when expected != baseline) {
    throw const OpFailure('conflict');
  }
  final text = utf8.decode(raw), at = text.indexOf(oldText);
  if (at < 0) throw const OpFailure('noMatch');
  if (text.indexOf(oldText, at + 1) >= 0) throw const OpFailure('notUnique');
  final written = await writeTextFile(
    fs,
    Args({
      'path': path,
      'text': text.replaceRange(at, at + oldText.length, newText),
      'overwrite': true,
      'expectedSha256': baseline,
    }),
    context: context,
  );
  return {...written! as Map<String, Object?>, 'line': '\n'.allMatches(text.substring(0, at)).length + 1};
}

const _searchDepth = 8, _searchEntries = 5000, _searchFiles = 300, _searchMatches = 50, _searchBytes = 20000;

/// A bounded read-only walk below one directory, by file name and/or text; refused paths and files are skipped.
Future<Object?> searchFiles(FileSystem fs, Args a, {RequestContext? context}) async {
  final name = a.optional<String>('name'), query = a.optional<String>('query');
  if ((name == null || name.isEmpty) && (query == null || query.isEmpty) ||
      query != null && query.contains(RegExp(r'[\r\n]')) ||
      name != null && name.contains('/')) {
    throw const OpFailure('invalidArgument');
  }
  final root = await _checkedPath(fs, a.require<String>('path'), context: context);
  if ((await fs.stat(root))?.kind != FileKind.directory) throw const FsError(FsFailure.unsupported, 'notDirectory');
  final pattern = name == null
      ? null
      : RegExp('^${RegExp.escape(name).replaceAll(r'\*', '.*').replaceAll(r'\?', '.')}\$');
  final needle = query?.toLowerCase();
  final matches = <Map<String, Object?>>[];
  final queue = [(root, 0)];
  var scanned = 0, read = 0, bytes = 2, complete = true;
  bool add(Map<String, Object?> match) {
    final size = utf8.encode(jsonEncode(match)).length + 1;
    if (matches.length == _searchMatches || bytes + size > _searchBytes) return complete = false;
    matches.add(match);
    bytes += size;
    return true;
  }

  walk:
  while (queue.isNotEmpty) {
    final (dir, depth) = queue.removeAt(0);
    _checkRequest(context);
    final List<FileEntry> entries;
    try {
      entries = await fs.list(dir);
    } on FsError {
      continue;
    }
    _checkRequest(context);
    for (final entry in entries) {
      if (entry.name == '.' || entry.name == '..') continue;
      if (++scanned > _searchEntries) {
        complete = false;
        break walk;
      }
      final path = fs.style.join(dir, entry.name);
      try {
        _checkAgentPath(path);
      } on OpFailure {
        continue;
      }
      if (entry.kind == FileKind.directory) {
        if (depth < _searchDepth) {
          queue.add((path, depth + 1));
        } else {
          complete = false;
        }
        continue;
      }
      if (entry.kind != FileKind.file || pattern != null && !pattern.hasMatch(entry.name)) continue;
      if (needle == null) {
        if (!add({'path': path})) break walk;
        continue;
      }
      if (entry.size case final size? when size > _maxTextBytes) continue;
      if (++read > _searchFiles) {
        complete = false;
        break walk;
      }
      final String text;
      try {
        text = redactSecrets(utf8.decode(await _readTextBytes(fs, path, context))).text;
      } on FsError {
        continue;
      }
      final lines = text.split('\n');
      for (var i = 0; i < lines.length; i++) {
        if (!lines[i].toLowerCase().contains(needle)) continue;
        final line = lines[i].trimRight();
        final shown = line.length > 200 ? '${String.fromCharCodes(line.runes.take(200))}…' : line;
        if (!add({'path': path, 'line': i + 1, 'text': shown})) break walk;
      }
    }
  }
  return {'matches': matches, 'scanned': scanned, 'filesRead': read, 'complete': complete};
}

List<PaletteEntry> filesPaletteEntries(PaletteContext c) {
  final l = c.l;
  return [
    PaletteEntry(
      section: PaletteSection.actions,
      title: l.sftp,
      keywords: l.files,
      icon: AppIcons.folder_copy_outlined,
      run: () => c.dispatch('workspace.focus', {'view': 'files'}),
    ),
    PaletteEntry(
      section: PaletteSection.actions,
      title: l.transfers,
      icon: AppIcons.swap_vert,
      run: () => showTransfers(c.context),
    ),
  ];
}
