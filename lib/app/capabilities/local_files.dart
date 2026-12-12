import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/ai/api.dart';
import '../../features/capabilities/api.dart';
import '../../features/files/api.dart';
import '../../foundation/file_system.dart';
import '../../foundation/result.dart';
import '../mcp/controller.dart';
import 'files.dart';

/// The conversation's local grant behind an agent request; null when the caller is not the current Agent turn.
LocalGrant? agentLocalGrant(Ref ref, RequestContext c, String id) {
  final authority = c.authority;
  if (c.origin == Origin.externalAgent && authority is McpCall) return authority.localGrant(id);
  if (!c.origin.isAgent || authority is! AgentRuntime || !identical(authority, ref.read(agentRuntimeProvider))) {
    return null;
  }
  return authority.localGrant(id);
}

bool _inside(PathStyle style, String root, String path) {
  return path == root || path.startsWith(style.join(root, ''));
}

/// Resolves [relative] inside [grant] on this computer. The real path, after links and junctions, must stay inside
/// the granted root; a file grant reaches only that file. Credential locations stay refused (docs/AI.md §7.1).
Future<String> resolveGrantPath(FileSystem fs, LocalGrant grant, String relative, {bool directory = false}) async {
  final parts = localRelativeParts(relative);
  if (parts == null) throw const OpFailure('invalidArgument');
  if (!grant.directory && parts.isNotEmpty) throw const OpFailure('outsideScope');
  if (localSensitivePath([grant.label, ...parts])) throw const OpFailure('sensitive');
  final root = await fs.resolve(grant.root);
  if (grant.pinned && root != grant.root) throw const OpFailure('outsideScope');
  if (localSensitivePath(_pathParts(root))) throw const OpFailure('sensitive');
  final rootEntry = await fs.stat(root);
  if (rootEntry == null || rootEntry.isDir != grant.directory) throw const FsError(FsFailure.notFound);
  final canonical = parts.isEmpty ? root : await fs.resolve(parts.fold(root, fs.style.join));
  if (!_inside(fs.style, root, canonical) || localSensitivePath(_pathParts(canonical))) {
    throw const OpFailure('denied');
  }
  final entry = parts.isEmpty ? rootEntry : await fs.stat(canonical);
  if (entry == null) throw const FsError(FsFailure.notFound);
  if (directory && !entry.isDir) throw const FsError(FsFailure.unsupported, 'notDirectory');
  return canonical;
}

List<String> _pathParts(String path) => path.split(RegExp(r'[\\/]')).where((part) => part.isNotEmpty).toList();

String? _requestPath(PathStyle style, String raw) {
  if (RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]').hasMatch(raw)) return null;
  if (style == PathStyle.windows) {
    final path = raw.replaceAll('\\', '/');
    if (!RegExp(r'^[A-Za-z]:/[^:*?"<>|]*$').hasMatch(path)) return null;
    final parts = _pathParts(path.substring(3));
    final device = RegExp(r'^(?:CON|PRN|AUX|NUL|COM[0-9¹²³]|LPT[0-9¹²³])\s*(?:\.|$)', caseSensitive: false);
    if (parts.any((p) => p.endsWith('.') || p.endsWith(' ') || device.hasMatch(p))) return null;
    return '${path.substring(0, 2).toUpperCase()}\\${parts.join('\\')}';
  }
  if (!raw.startsWith('/') || raw.startsWith('//') || raw.contains('\\')) return null;
  final parts = _pathParts(raw);
  if (parts.any((p) => p == '.' || p == '..')) return null;
  return '/${parts.join('/')}';
}

Future<Map<String, Object?>?> _reuseGrant(
  FileSystem fs,
  String path,
  Iterable<LocalGrant> grants, {
  required bool directory,
  required bool write,
  required bool Function(LocalGrant) isCurrent,
}) async {
  for (final grant in grants) {
    if (write && !grant.write) continue;
    final root = _requestPath(fs.style, grant.root);
    if (root == null) continue;
    final relative = path == root
        ? ''
        : grant.directory && _inside(fs.style, root, path)
        ? path.substring(fs.style.join(root, '').length).replaceAll(fs.style.separator, '/')
        : null;
    if (relative == null || !isCurrent(grant)) continue;
    try {
      final resolved = await resolveGrantPath(fs, grant, relative);
      if (_requestPath(fs.style, resolved) != path) continue;
      final entry = await fs.stat(resolved);
      if (entry != null && entry.isDir == directory && isCurrent(grant)) {
        return {...grant.description, 'relativePath': relative};
      }
    } on FsError {
      continue;
    } on OpFailure {
      continue;
    }
  }
  return null;
}

const _grant = {'type': 'string', 'minLength': 1, 'maxLength': 128};
const _relative = {
  'type': 'string',
  'maxLength': 4096,
  'description': 'path relative to the grant root using "/"; empty for the root',
};

/// Agent-only access to folders and files the user granted to the conversation.
List<Capability> localFileCapabilities(Ref ref) {
  Future<Result<Object?>> on(
    Args a,
    RequestContext c,
    Future<Object?> Function(FileSystem fs, LocalGrant grant, String relative) body,
  ) async {
    final grant = agentLocalGrant(ref, c, a.require<String>('grantId'));
    if (grant == null) return const Err(AppError('expired'));
    if (!c.isCurrent) return const Err(AppError('scopeChanged'));
    final handle = await ref.read(fileSystemsProvider).acquire(null, const NoPrompts());
    try {
      return Ok(await body(handle.fs, grant, a.optional<String>('path') ?? ''));
    } on FsError catch (e) {
      return Err(AppError(e.kind.name));
    } on OpFailure catch (e) {
      return Err(AppError(e.code));
    } finally {
      handle.release();
    }
  }

  return [
    FunctionCapability(
      'local.requestAccess',
      Effect.query,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'purpose': {'type': 'string', 'minLength': 1, 'maxLength': 160},
          'kind': {
            'type': 'string',
            'enum': ['directory', 'file'],
          },
          'write': {'type': 'boolean'},
          'path': {
            'type': 'string',
            'minLength': 1,
            'maxLength': 4096,
            'description': 'Exact absolute path on this computer provided by the user. Omit to let them pick.',
          },
        },
        'required': ['purpose', 'kind'],
        'additionalProperties': false,
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) async {
        final authority = c.authority;
        final mcp = c.origin == Origin.externalAgent && authority is McpCall ? authority : null;
        final airy =
            c.origin.isAgent && authority is AgentRuntime && identical(authority, ref.read(agentRuntimeProvider))
            ? authority
            : null;
        if (mcp == null && airy == null) return const Err(AppError('notExposed'));
        final directory = a.require<String>('kind') == 'directory';
        final write = a.optional<bool>('write') == true;
        if (write && !directory) return const Err(AppError('invalidArgument'));
        if (!c.isCurrent) return const Err(AppError('scopeChanged'));
        final handle = await ref.read(fileSystemsProvider).acquire(null, const NoPrompts());
        try {
          final fs = handle.fs;
          final raw = a.optional<String>('path');
          final path = raw == null ? null : _requestPath(fs.style, raw);
          if (raw != null && path == null) return const Err(AppError('invalidArgument'));
          if (path != null) {
            if (localSensitivePath(_pathParts(path))) return const Err(AppError('sensitive'));
            final grants = mcp?.activeLocalGrants ?? airy!.activeLocalGrants;
            final currentGrant = mcp?.localGrant ?? airy!.localGrant;
            final reused = await _reuseGrant(
              fs,
              path,
              grants,
              directory: directory,
              write: write,
              isCurrent: (grant) => c.isCurrent && identical(currentGrant(grant.id), grant),
            );
            if (reused != null) return Ok(reused);
          }
          if (!c.isCurrent) return const Err(AppError('scopeChanged'));
          Future<String> validate(String selected) async {
            if (!c.isCurrent) throw const OpFailure('scopeChanged');
            if ((path != null && selected != path) || localSensitivePath(_pathParts(selected))) {
              throw const OpFailure('denied');
            }
            final resolved = await fs.resolve(selected);
            if ((path != null && _requestPath(fs.style, resolved) != path) ||
                localSensitivePath(_pathParts(resolved))) {
              throw const OpFailure('denied');
            }
            final entry = await fs.stat(resolved);
            if (entry == null || entry.isDir != directory) throw const FsError(FsFailure.notFound);
            return resolved;
          }

          final args = {...a.raw, 'path': path};
          return await (mcp == null
              ? airy!.requestLocalAccess(args, validate)
              : mcp.requestLocalAccess(args, validate));
        } on FsError catch (e) {
          return Err(AppError(e.kind.name));
        } on OpFailure catch (e) {
          return Err(AppError(e.code));
        } finally {
          handle.release();
        }
      },
    ),
    FunctionCapability(
      'local.list',
      Effect.query,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'grantId': _grant,
          'path': _relative,
          'offset': {'type': 'integer', 'minimum': 0},
        },
        'required': ['grantId'],
        'additionalProperties': false,
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) => on(a, c, (fs, grant, relative) async {
        final at = await resolveGrantPath(fs, grant, relative, directory: true);
        final listing = await listFiles(fs, a, c, at: at) as Map<String, Object?>;
        // Credential names inside the folder are not even listed.
        return {
          ...listing,
          'entries': [
            for (final entry in listing['entries'] as List)
              if (!localSensitivePath([(entry as Map)['name'] as String])) entry,
          ],
        };
      }),
    ),
    FunctionCapability(
      'local.stat',
      Effect.query,
      inputSchema: const {
        'type': 'object',
        'properties': {'grantId': _grant, 'path': _relative},
        'required': ['grantId'],
        'additionalProperties': false,
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) => on(a, c, (fs, grant, relative) async {
        final entry = await fs.stat(await resolveGrantPath(fs, grant, relative));
        return entry == null ? null : {...fileEntryDto(entry), 'path': relative};
      }),
    ),
    FunctionCapability(
      'local.read',
      Effect.query,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'grantId': _grant,
          'path': _relative,
          'offset': {'type': 'integer', 'minimum': 0, 'maximum': 262144},
        },
        'required': ['grantId'],
        'additionalProperties': false,
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) => on(
        a,
        c,
        (fs, grant, relative) async => readTextPage(
          fs,
          await resolveGrantPath(fs, grant, relative),
          relative,
          a.optional<int>('offset') ?? 0,
          context: c,
        ),
      ),
    ),
  ];
}
