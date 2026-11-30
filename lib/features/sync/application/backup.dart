import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../adapters/backup_file.dart';
import '../adapters/vault_crypto.dart';
import '../domain/sync_content.dart';
import '../domain/vault.dart';
import 'sync_local.dart';
import 'sync_service.dart';

final backupProvider = Provider<BackupService>((ref) => BackupService(ref));

class BackupArchive {
  const BackupArchive._(this._content, this.unknown);
  final SyncContent _content;
  final int unknown;

  Map<SyncCategory, int> get counts => {
    for (final category in SyncCategory.values)
      if (_content.includes(category)) category: _content.categoryCount(category),
  };
}

class BackupPlan {
  const BackupPlan._(
    this._before,
    this._after,
    this.credentials,
    this.newItems,
    this.same,
    this.conflicts,
    this.skipped,
  );

  final SyncContent _before, _after;
  final bool credentials;
  final int newItems, same;
  final List<SyncConflict> conflicts;
  final Map<SyncCategory, int> skipped;
}

class BackupWriteFailure implements Exception {
  const BackupWriteFailure(this.completed, this.pending);
  final Set<SyncCategory> completed, pending;
}

class BackupService {
  const BackupService(this._ref);
  final Ref _ref;
  SyncLocal get _local => _ref.read(syncLocalProvider);

  Future<void> exportTo(String path, Set<SyncCategory> categories, String passphrase) async {
    if (categories.isEmpty || passphrase.length < minPassphraseLength) throw ArgumentError('backup options');
    final scope = SyncCategory.sectionsOf(categories);
    final snapshot = await _export(categories.contains(SyncCategory.credentials));
    final content = snapshot.select(scope);
    final kdf = _ref.read(vaultKdfProvider)();
    final key = await deriveVaultKey(passphrase, kdf);
    final envelope = sealVault(
      format: backupFormat,
      version: 1,
      vault: '',
      revision: 0,
      kdf: kdf,
      key: key,
      payload: VaultPayload(content: content, digestKey: Uint8List(0), device: '', savedAt: DateTime.now()),
    );
    try {
      await writeBackup(path, envelope.encode());
    } on BackupTooLarge {
      throw const SyncError(SyncFailure.tooLarge);
    }
  }

  Future<Set<SyncCategory>> missingDependencies(Set<SyncCategory> categories) async {
    if (_local case final SyncLocalProtection protection) {
      final snapshot = await _export(categories.contains(SyncCategory.credentials));
      var selected = snapshot.select(SyncCategory.sectionsOf(categories));
      final needed = <SyncCategory>{};
      // Walk the same validator as import. Keep dependent categories in the user's explicit selection.
      while (true) {
        try {
          protection.validateRemote(SyncContent({}, const {}), selected);
          return needed;
        } on SyncDependencyMissing catch (e) {
          final category = _category(e.section);
          needed.add(category);
          final narrower = selected.present.difference(category.sections.toSet());
          if (narrower.length == selected.present.length) return needed;
          selected = selected.select(narrower);
        } on SyncLocalInvalid catch (e) {
          throw SyncError(SyncFailure.localInvalid, section: e.section);
        }
      }
    }
    return const {};
  }

  Future<BackupArchive> open(String path, String passphrase) async {
    try {
      final envelope = VaultEnvelope.decode(await readBackup(path), format: backupFormat);
      final key = await deriveVaultKey(passphrase, envelope.kdf);
      final payload = openVault(envelope, key);
      return BackupArchive._(payload.content, payload.unknownSections);
    } on BackupTooLarge {
      throw const SyncError(SyncFailure.tooLarge);
    } on VaultOpenFailure {
      throw const SyncError(SyncFailure.wrongPassphrase);
    } on VaultFormatException catch (e) {
      throw SyncError(e.reason == 'newer' ? SyncFailure.newer : SyncFailure.damaged);
    } on FormatException {
      throw const SyncError(SyncFailure.damaged);
    }
  }

  Future<BackupPlan> preview(
    BackupArchive archive,
    Set<SyncCategory> categories, {
    Map<String, SyncSide> choices = const {},
    BackupPlan? previous,
  }) async {
    final credentials = categories.contains(SyncCategory.credentials);
    final before = await _export(credentials);
    if (previous != null && !before.sameAs(previous._before)) throw const SyncError(SyncFailure.busy);
    final selected = archive._content.select(SyncCategory.sectionsOf(categories));
    final skipped = <SyncCategory, int>{};
    var incoming = selected;
    while (true) {
      final merge = mergeSync(base: null, local: before.select(incoming.present), remote: incoming, choices: choices);
      final after = before.withSections(merge.content.select(incoming.present));
      try {
        if (_local case final SyncLocalProtection protection) protection.validateRemote(before, after);
        _local.validate(after);
        var added = 0, same = 0;
        final differences = [...merge.conflicts];
        for (final section in incoming.present) {
          for (final MapEntry(:key, :value) in incoming[section].entries) {
            if (!before[section].containsKey(key)) {
              added++;
            } else if (canonicalJson(before[section][key]) == canonicalJson(value)) {
              same++;
            } else if (section == SyncSection.knownHosts) {
              // Local trust records with another fingerprint are never overwritten.
              skipped.update(SyncCategory.knownHosts, (n) => n + 1, ifAbsent: () => 1);
            }
          }
        }
        return BackupPlan._(before, after, credentials, added, same, [
          for (final c in differences)
            if (c.section == SyncSection.credentials) SyncConflict(c.section, c.id) else c,
        ], skipped);
      } on SyncDependencyMissing catch (e) {
        final category = _category(e.section);
        final String? id = e.id;
        if (id != null && incoming[e.section].containsKey(id)) {
          incoming[e.section].remove(id);
          skipped.update(category, (n) => n + 1, ifAbsent: () => 1);
        } else if (incoming.includes(category)) {
          skipped.update(
            category,
            (n) => n + incoming.categoryCount(category),
            ifAbsent: () => incoming.categoryCount(category),
          );
          incoming = incoming.select(incoming.present.difference(category.sections.toSet()));
        } else {
          throw SyncError(SyncFailure.localInvalid, section: e.section);
        }
      } on SyncLocalInvalid catch (e) {
        throw SyncError(SyncFailure.localInvalid, section: e.section);
      }
    }
  }

  Future<void> apply(BackupPlan plan) => _ref.read(syncProvider.notifier).withLocalWrite(() async {
    final before = await _export(plan.credentials);
    if (!before.sameAs(plan._before)) throw const SyncError(SyncFailure.busy);
    try {
      await _local.apply(before, plan._after, credentials: plan.credentials, deleteCredentials: false);
    } on Object {
      final changed = {
        for (final category in SyncCategory.values)
          if (category.sections.any((s) => canonicalJson(before[s]) != canonicalJson(plan._after[s]))) category,
      };
      final completed = <SyncCategory>{};
      try {
        final actual = await _export(plan.credentials);
        for (final category in changed) {
          if (category.sections.every((s) => canonicalJson(actual[s]) == canonicalJson(plan._after[s]))) {
            completed.add(category);
          }
        }
      } on Object {
        // An unreadable store cannot be reported as successfully imported.
      }
      throw BackupWriteFailure(completed, changed.difference(completed));
    }
  });

  static SyncCategory _category(SyncSection section) =>
      SyncCategory.values.firstWhere((c) => c.sections.contains(section));

  Future<SyncContent> _export(bool credentials) async {
    try {
      return await _local.export(credentials: credentials);
    } on Object {
      throw const SyncError(SyncFailure.localInvalid);
    }
  }
}
