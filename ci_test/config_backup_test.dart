import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/sync_local.dart';
import 'package:sshairy/features/credentials/api.dart';
import 'package:sshairy/features/credentials/adapters/secure_store.dart';
import 'package:sshairy/features/credentials/application/credential_access.dart' show secretStoreProvider;
import 'package:sshairy/features/files/api.dart';
import 'package:sshairy/features/hosts/api.dart';
import 'package:sshairy/features/snippets/api.dart';
import 'package:sshairy/features/sync/adapters/vault_crypto.dart';
import 'package:sshairy/features/sync/application/backup.dart';
import 'package:sshairy/features/sync/application/sync_service.dart';
import 'package:sshairy/features/sync/application/sync_local.dart';
import 'package:sshairy/features/sync/domain/remote.dart';
import 'package:sshairy/features/sync/domain/sync_content.dart';
import 'package:sshairy/features/sync/domain/vault.dart';
import 'package:sshairy/features/sync/domain/webdav_config.dart';
import 'package:sshairy/features/terminal/api.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/foundation/portable_directory.dart';
import 'package:sshairy/foundation/secret.dart';

class _Secrets extends SecretStore {
  final values = <SecretRef, Secret>{};
  @override
  Future<Secret?> read(SecretRef ref) async => values[ref];
  @override
  Future<void> write(SecretRef ref, Secret value) async => values[ref] = value;
  @override
  Future<void> delete(SecretRef ref) async => values.remove(ref);
}

class _Remote implements VaultRemote {
  final files = <String, WebDavFile>{};
  var tags = true, conditional = true, _etag = 0;

  @override
  void close() {}
  @override
  Future<void> ensureFolder() async {}
  @override
  Future<void> delete(String name) async => files.remove(name);
  @override
  Future<WebDavFile?> get(String name) async {
    final entry = files[name];
    return entry == null ? null : WebDavFile(entry.text, tags ? entry.etag : null);
  }

  @override
  Future<List<String>> list(String directory) async => [
    for (final name in files.keys)
      if (name.startsWith(directory)) name.substring(directory.length),
  ];

  @override
  Future<String?> put(String name, String text, {String? ifMatch, bool ifNoneMatch = false}) async {
    final current = files[name];
    if (conditional && ((ifNoneMatch && current != null) || (ifMatch != null && current?.etag != ifMatch))) {
      throw const WebDavException(WebDavError.conflict, status: 412);
    }
    final etag = '"${++_etag}"';
    files[name] = WebDavFile(text, etag);
    return tags ? etag : null;
  }
}

const _draft = WebDavDraft(WebDavConfig(url: 'https://dav.example.invalid'), 'dav-password');
const _passphrase = 'an archive passphrase';
const _shell = LocalShell(kind: LocalShellKind.pwsh, executable: 'C:/programs/pwsh.exe');
const _profile = LocalProfile(id: 'p', label: 'source terminal', shell: _shell);

class _Device {
  _Device(Directory dir, _Remote remote) {
    container = ProviderContainer(
      overrides: [
        syncLocalProvider.overrideWith((ref) => AppSyncLocal(ref)),
        keyReferencesProvider.overrideWith(
          (ref) =>
              (id) => ref.read(hostsProvider.notifier).library.keyReferences(id),
        ),
        dataDirProvider.overrideWithValue(dir.path),
        secretStoreProvider.overrideWithValue(secrets),
        vaultRemoteFactoryProvider.overrideWithValue((_, _) => remote),
        vaultKdfProvider.overrideWithValue(() => VaultKdf(salt: randomBytes(16), memory: 8, iterations: 1)),
      ],
    );
  }

  final secrets = _Secrets();
  late final ProviderContainer container;
  SyncController get sync => container.read(syncProvider.notifier);
  BackupService get backup => container.read(backupProvider);
  LocalProfiles get profiles => container.read(localProfilesProvider.notifier);
  List<LocalProfile> get terminals => container.read(localProfilesProvider);
  List<Snippet> get snippets => container.read(snippetsProvider);

  Future<void> setSnippet(String text, {String id = 's'}) => container.read(snippetsProvider.notifier).replaceSynced([
    ...snippets.where((s) => s.id != id),
    Snippet(id: id, label: id, text: text),
  ]);

  Future<void> hostWithSecret() async {
    await container
        .read(hostsProvider.notifier)
        .replaceSynced(
          HostLibrary(
            hosts: const [
              Host(id: HostId('h'), address: 'server.example.invalid', username: 'u', label: 'backup host'),
            ],
          ),
        );
    secrets.values[SecretRef.hostPassword(const HostId('h'))] = const Secret('PRIVATE-PASSWORD-MARKER');
  }
}

Matcher _failure(SyncFailure failure) => isA<SyncError>().having((e) => e.failure, 'failure', failure);

void main() {
  late Directory root;
  late _Remote remote;
  final devices = <_Device>[];
  _Device device() {
    final dir = Directory('${root.path}/${devices.length}')..createSync();
    final result = _Device(dir, remote);
    devices.add(result);
    return result;
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('sshairy-backup-');
    remote = _Remote();
  });
  tearDown(() {
    for (final d in devices) {
      d.container.dispose();
    }
    devices.clear();
    root.deleteSync(recursive: true);
  });

  test('offline backup encrypts selected categories and merges only the ones picked at import', () async {
    final source = device(), target = device();
    await source.profiles.save(_profile);
    await source.hostWithSecret();
    await source.setSnippet('from file');
    await target.setSnippet('keep local', id: 'local');
    await target.setSnippet('local conflict');
    final path = '${root.path}/test.sshairy-backup';
    await source.backup.exportTo(path, {SyncCategory.hosts, SyncCategory.snippets, SyncCategory.local}, _passphrase);
    final encrypted = await File(path).readAsString();
    for (final plain in [
      'backup host',
      'PRIVATE-PASSWORD-MARKER',
      'source terminal',
      'vault',
      'snippets',
      'pwsh.exe',
    ]) {
      expect(encrypted, isNot(contains(plain)));
    }
    await expectLater(target.backup.open(path, 'incorrect passphrase'), throwsA(_failure(SyncFailure.wrongPassphrase)));
    final archive = await target.backup.open(path, _passphrase);
    expect(archive.counts.keys.toSet(), {SyncCategory.hosts, SyncCategory.snippets, SyncCategory.local});
    final preview = await target.backup.preview(archive, {SyncCategory.snippets, SyncCategory.local});
    expect(preview.conflicts.single.key, 'snippets/s');
    expect(preview.newItems, 1);
    expect(target.terminals, isEmpty, reason: 'preview must not write');
    await target.backup.apply(preview);
    expect(target.container.read(hostsProvider), isEmpty);
    expect(target.secrets.values, isEmpty);
    expect(target.snippets.map((s) => s.text).toSet(), {'keep local', 'local conflict'});
    final profile = target.terminals.single;
    expect(profile.shell, isNull, reason: 'real shell paths never come from another device');
    expect(profile.portable?.kind, LocalShellKind.pwsh);
    expect(LocalProfiles.resolve(profile, const []), isNull);
    expect(LocalProfiles.resolve(profile, const [_shell])?.shell, _shell);
    expect(remote.files, isEmpty, reason: 'local import must not contact WebDAV');
  });

  test('credentials export is opt-in and importing without the owning category skips missing owners', () async {
    final source = device(), target = device();
    await source.hostWithSecret();
    final path = '${root.path}/credentials.sshairy-backup';
    final categories = {SyncCategory.credentials, SyncCategory.hosts};
    await source.backup.exportTo(path, categories, _passphrase);
    final archive = await target.backup.open(path, _passphrase);
    expect(archive.counts[SyncCategory.credentials], 1);
    final orphaned = await target.backup.preview(archive, {SyncCategory.credentials});
    expect(orphaned.skipped[SyncCategory.credentials], 1);
    await target.backup.apply(orphaned);
    expect(target.secrets.values, isEmpty);
    final selected = await target.backup.preview(archive, categories);
    await target.backup.apply(selected);
    expect(target.secrets.values[SecretRef.hostPassword(const HostId('h'))]?.reveal(), 'PRIVATE-PASSWORD-MARKER');
    final before = File(path).readAsStringSync();
    await expectLater(source.backup.exportTo(path, {SyncCategory.hosts}, _passphrase), throwsException);
    expect(File(path).readAsStringSync(), before);
  });

  test('an import plan cannot overwrite a store changed after preview', () async {
    final source = device(), target = device();
    await source.setSnippet('file');
    final path = '${root.path}/backup.sshairy-backup';
    await source.backup.exportTo(path, {SyncCategory.snippets}, _passphrase);
    final archive = await target.backup.open(path, _passphrase);
    final preview = await target.backup.preview(archive, {SyncCategory.snippets});
    await target.setSnippet('changed');
    await expectLater(target.backup.apply(preview), throwsA(_failure(SyncFailure.busy)));
    expect(target.snippets.single.text, 'changed');
  });

  test('portable bookmarks keep unavailable paths and only store the mapping locally', () async {
    final a = device();
    a.container.read(bookmarksProvider);
    final bookmarks = a.container.read(bookmarksProvider.notifier);
    const foreign = PortableDirectory('/foreign/folder', platform: 'other');
    await bookmarks.replacePortable({foreign.id: foreign});
    expect(a.container.read(bookmarksProvider)[Bookmarks.local], isNull);
    expect(bookmarks.unmappedLocal.keys, [foreign.id]);
    await bookmarks.mapLocal(foreign.id, root.path);
    expect(a.container.read(bookmarksProvider)[Bookmarks.local], [root.path]);
    expect(bookmarks.portableLocal[foreign.id]?.path, foreign.path);
  });

  test('malformed backup files do not overwrite any stores', () async {
    final a = device();
    await a.setSnippet('only local');
    final path = '${root.path}/malformed.sshairy-backup';
    await File(path).writeAsString('{"format":"sshairy-backup","version":1}');
    await expectLater(a.backup.open(path, _passphrase), throwsA(_failure(SyncFailure.damaged)));
    for (final version in [0, vaultVersion + 1]) {
      await File(path).writeAsString(jsonEncode({'format': backupFormat, 'version': version}));
      await expectLater(a.backup.open(path, _passphrase), throwsA(_failure(SyncFailure.unsupportedFormat)));
    }
    expect(a.snippets.single.text, 'only local');
  });

  test('backup payloads require the current sections field and reject unknown sections', () {
    const header = {'format': backupFormat, 'version': vaultVersion};
    for (final fields in [
      {
        'content': {'snippets': <String, Object?>{}},
      },
      {
        'sections': {'snippets': <String, Object?>{}, 'unknown': <String, Object?>{}},
      },
    ]) {
      final bytes = Uint8List.fromList(utf8.encode(jsonEncode({...header, ...fields})));
      expect(() => VaultPayload.decode(bytes, header), throwsA(isA<VaultFormatException>()));
    }
  });

  test('WebDAV keeps disabled categories on both sides and re-enabling does not propagate paused deletion', () async {
    final a = device(), b = device();
    const all = {SyncCategory.snippets, SyncCategory.local};
    await a.profiles.save(_profile);
    await a.setSnippet('first');
    await a.sync.create(WebDavDraft(_draft.config.copyWith(categories: all), _draft.password), _passphrase);
    await b.sync.unlock(WebDavDraft(_draft.config.copyWith(categories: all), _draft.password), _passphrase);
    expect(b.terminals.single.label, _profile.label);
    await b.sync.setCategories({SyncCategory.snippets}, credentials: false);
    final revision = (await b.sync.versions()).first.revision;
    b.container.invalidate(syncProvider);
    final resumed = b.container.read(syncProvider);
    expect(resumed.config.categories, {SyncCategory.snippets});
    expect(resumed.revision, revision);
    await b.profiles.delete(_profile.id);
    await a.profiles.save(const LocalProfile(id: 'p2', label: 'only on A', shell: _shell));
    await a.sync.sync();
    await b.setSnippet('after pause');
    await b.sync.sync();
    expect(b.terminals, isEmpty);
    await a.sync.sync();
    expect(a.terminals.map((p) => p.id).toSet(), {'p', 'p2'});
    await b.sync.setCategories(all, credentials: false);
    await b.sync.sync();
    expect(b.terminals.map((p) => p.id).toSet(), {'p', 'p2'});
    await a.sync.restore((await a.sync.versions()).last, categories: {SyncCategory.snippets});
    expect(a.terminals.map((p) => p.id).toSet(), {'p', 'p2'});
    expect(a.snippets.single.text, 'first');
  });

  test('without working preconditions the vault may be inspected but cannot be overwritten', () async {
    final a = device();
    remote.conditional = false;
    await expectLater(a.sync.create(_draft, _passphrase), throwsA(_failure(SyncFailure.readOnly)));
    expect(remote.files, isEmpty);
    remote.conditional = true;
    await a.sync.create(_draft, _passphrase);
    final ciphertext = remote.files[currentVault]!.text;
    await a.setSnippet('do not upload');
    remote.tags = false;
    await expectLater(a.sync.sync(), throwsA(_failure(SyncFailure.readOnly)));
    expect(remote.files[currentVault]!.text, ciphertext);
    expect((await a.sync.inspect((await a.sync.versions()).first)).counts[SyncSection.snippets], 0);
  });

  test('an explicit opt-in allows writes when the server ignores preconditions', () async {
    final a = device();
    final unsafe = WebDavDraft(_draft.config.copyWith(allowUnsafeWrites: true), _draft.password);
    expect(WebDavConfig.fromJson(unsafe.config.toJson()).allowUnsafeWrites, isTrue);
    remote.conditional = false;
    await expectLater(a.sync.create(_draft, _passphrase), throwsA(_failure(SyncFailure.readOnly)));
    expect(remote.files, isEmpty);
    await a.sync.create(unsafe, _passphrase);
    expect(a.container.read(syncProvider).config.allowUnsafeWrites, isTrue);
    final first = remote.files[currentVault]!.text;
    await a.setSnippet('unsafe upload');
    await a.sync.sync();
    expect(remote.files[currentVault]!.text, isNot(first));
    await a.sync.setUnsafeWrites(false);
    await a.setSnippet('blocked again');
    await expectLater(a.sync.sync(), throwsA(_failure(SyncFailure.readOnly)));
  });

  test('a vault with an unsupported format version stays intact', () async {
    final a = device();
    final text = jsonEncode({'format': vaultFormat, 'version': vaultVersion + 1});
    remote.files[currentVault] = WebDavFile(text, '"existing"');
    expect(await a.sync.probe(_draft), isTrue);
    await expectLater(a.sync.unlock(_draft, _passphrase), throwsA(_failure(SyncFailure.unsupportedFormat)));
    await expectLater(a.sync.create(_draft, _passphrase), throwsA(_failure(SyncFailure.busy)));
    expect(remote.files[currentVault]!.text, text);
  });
}
