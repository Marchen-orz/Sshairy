import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/sync_content.dart';

/// The app's own configuration as sync content; the composition root implements it over each feature's store.
abstract interface class SyncLocal {
  /// The current content. The credentials section is filled only when [credentials] is set.
  Future<SyncContent> export({required bool credentials});

  /// Throws [SyncLocalInvalid] when [next] could not be stored as it is; nothing has been written then.
  void validate(SyncContent next);

  /// Writes the sections of [next] that differ from [current], each through its own store. Credentials are touched
  /// only when [credentials] is set, and deleted only when [deleteCredentials] is set as well.
  Future<void> apply(SyncContent current, SyncContent next, {required bool credentials, bool deleteCredentials = true});

  /// A short name for an item in a conflict list; never a secret. [value] is either side's copy.
  String label(SyncSection section, String id, Object? value);

  /// Fires after a synced store changed.
  Stream<void> get changes;
}

abstract interface class SyncLocalProtection {
  /// Detects owner deletions that would also delete device credentials outside the chosen scope.
  Future<Map<SyncSection, Set<String>>> protectedOwners(
    SyncContent current,
    SyncContent next, {
    required bool credentials,
  });

  Set<String> referencedKeys(SyncContent content);

  void validateRemote(SyncContent current, SyncContent next);
}

class SyncLocalInvalid implements Exception {
  const SyncLocalInvalid(this.section);
  final SyncSection section;

  @override
  String toString() => 'SyncLocalInvalid(${section.name})';
}

class SyncDependencyMissing extends SyncLocalInvalid {
  const SyncDependencyMissing(super.section, {this.id});
  final String? id;
}

final syncLocalProvider = Provider<SyncLocal>((_) => throw StateError('sync is not wired on this platform'));
