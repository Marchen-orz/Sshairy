import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/app_info.dart';
import '../../../foundation/cancellation.dart';
import '../../../foundation/file_system.dart';
import '../settings.dart';

/// One file attached to a published release.
class ReleaseAsset {
  const ReleaseAsset({required this.name, required this.url, required this.size});

  final String name;
  final String url;
  final int size;

  bool get isChecksums => name.toLowerCase() == 'sha256sums';
}

/// One published release, newest first.
class ReleaseNote {
  const ReleaseNote({
    required this.version,
    required this.title,
    required this.notes,
    required this.url,
    this.assets = const [],
  });

  final String version;
  final String title;
  final String notes;
  final String url;
  final List<ReleaseAsset> assets;

  ReleaseAsset? get checksums {
    for (final asset in assets) {
      if (asset.isChecksums) return asset;
    }
    return null;
  }
}

const releaseFeedUrl = 'https://api.github.com/repos/Marchen-orz/Sshairy/releases?per_page=20';
/// The mirror's copy of the release list, in GitHub's API shape with download addresses rewritten to the mirror.
/// CI uploads it with every published release (tool/cnb_mirror.sh); the mirror's own API needs a login, this does not.
const mirrorSite = 'https://cnb.cool';
const mirrorRepository = 'sshairy/sshairy';
const mirrorFeedUrl = '$mirrorSite/$mirrorRepository/-/releases/download/feed/releases.json';

/// Where the mirror keeps one file of release [version] (the tag is `v<version>`).
String mirrorAssetUrl(String version, String name) => '$mirrorSite/$mirrorRepository/-/releases/download/v$version/$name';
const releaseFeedPath = '/releases.json';
const maxUpdateApkBytes = 256 * 1024 * 1024;
const maxUpdateZipBytes = 512 * 1024 * 1024;
const androidReleaseAbis = {'arm64-v8a', 'armeabi-v7a', 'x86_64'};

typedef OpenUpdateRelay = Future<FileSystem> Function();

class AndroidUpdatePackage {
  const AndroidUpdatePackage({required this.version, required this.abi, required this.size});

  static final _version = RegExp(r'^\d{1,6}\.\d{1,6}\.\d{1,6}$');

  final String version, abi;
  final int size;

  String get name => 'sshairy-$version-android-$abi.apk';
  String get path => '/$version/$name';
  String get checksumsPath => '/$version/SHA256SUMS';
  bool get valid =>
      _version.stringMatch(version) == version &&
      androidReleaseAbis.contains(abi) &&
      size > 0 &&
      size <= maxUpdateApkBytes;
}

/// A connected Android device with the ABI preference reported by the device.
typedef PeerUpdate = ({
  String deviceId,
  String name,
  String version,
  List<String> abis,
  CancellationToken lifetime,
  bool requested,
});
typedef PushPeerUpdate = Future<bool> Function(
  PeerUpdate peer,
  AndroidUpdatePackage package,
  String path,
  String sha256,
  CancellationToken cancel,
);
typedef IncomingUpdate = ({
  AndroidUpdatePackage package,
  OpenUpdateRelay open,
  Future<void> Function(bool received) complete,
});

final updateRelayProvider = Provider<OpenUpdateRelay?>((_) => null);

/// Asks the connected computer to download the update and send the finished package; null when none is connected.
final updateRequestProvider = Provider<Future<bool> Function()?>((_) => null);
final updateOffersProvider = Provider<Stream<void>?>((_) => null);
final updatePushesProvider = Provider<Stream<IncomingUpdate>?>((_) => null);
final updateSuggestionsProvider = Provider<Stream<PeerUpdate>?>((_) => null);
final currentUpdatePeerProvider = Provider<PeerUpdate? Function(String)>((_) => (_) => null);
final updatePushProvider = Provider<PushPeerUpdate?>((_) => null);

/// Published, non-prerelease entries in the order the API returned them; anything malformed is skipped.
List<ReleaseNote> parseReleases(Object? json) {
  if (json is! List) return const [];
  final out = <ReleaseNote>[];
  for (final entry in json) {
    if (entry is! Map<String, dynamic> || entry['draft'] == true || entry['prerelease'] == true) {
      continue;
    }
    if (_note(entry) case final note?) out.add(note);
  }
  return out;
}

ReleaseNote? _note(Map<String, dynamic> entry) {
  final tag = entry['tag_name'];
  final url = entry['html_url'];
  if (tag is! String || url is! String) return null;
  final version = tag.startsWith('v') ? tag.substring(1) : tag;
  if (version.isEmpty) return null;
  final title = switch (entry['name']) {
    final String name when name.trim().isNotEmpty => name,
    _ => tag,
  };
  final notes = switch (entry['body']) {
    final String body => body.trim(),
    _ => '',
  };
  return ReleaseNote(version: version, title: title, notes: notes, url: url, assets: _assets(entry['assets']));
}

List<ReleaseAsset> _assets(Object? json) {
  if (json is! List) return const [];
  final out = <ReleaseAsset>[];
  for (final entry in json) {
    if (entry is! Map) continue;
    final name = entry['name'], url = entry['browser_download_url'], size = entry['size'];
    if (name is! String || name.isEmpty || url is! String) continue;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) continue;
    out.add(ReleaseAsset(name: name, url: url, size: size is int && size > 0 ? size : 0));
  }
  return out;
}

/// How this copy of the app reached the machine; the download follows the same habit.
class UpdateDelivery {
  const UpdateDelivery({
    required this.operatingSystem,
    this.installed = false,
    this.windowsArm64 = false,
    this.portableWindows = false,
    this.portableAppImage = false,
    this.androidAbis = const [],
  });

  factory UpdateDelivery.current({List<String> androidAbis = const []}) {
    final operatingSystem = Platform.operatingSystem;
    return UpdateDelivery(
      operatingSystem: operatingSystem,
      installed: operatingSystem == 'windows' && _hasUninstaller(),
      windowsArm64: operatingSystem == 'windows' && _isWindowsArm64(),
      portableWindows:
          operatingSystem == 'windows' && (Platform.environment['SSHAIRY_PORTABLE_ROOT']?.trim().isNotEmpty ?? false),
      portableAppImage:
          operatingSystem == 'linux' &&
          ((Platform.environment['APPIMAGE']?.isNotEmpty ?? false) ||
              Platform.resolvedExecutable.toLowerCase().endsWith('.appimage')),
      androidAbis: androidAbis,
    );
  }

  final String operatingSystem;
  final bool installed;
  final bool windowsArm64;
  final bool portableWindows;
  final bool portableAppImage;
  final List<String> androidAbis;

  /// Windows installs and portable copies unpack the release zip themselves; every other build has no such package.
  bool get inPlace => operatingSystem == 'windows' && (installed || portableWindows);

  ReleaseAsset? inPlaceAssetFor(List<ReleaseAsset> assets) => inPlace ? selectWindowsZip(assets, arm64: windowsArm64) : null;

  ReleaseAsset? assetFor(List<ReleaseAsset> assets) => selectUpdateAsset(
    assets,
    operatingSystem: operatingSystem,
    installed: installed,
    windowsArm64: windowsArm64,
    portableAppImage: portableAppImage,
    androidAbis: androidAbis,
  );
}

/// A packaged install for the running platform, preferring the kind of build the app was started from.
ReleaseAsset? selectUpdateAsset(
  List<ReleaseAsset> assets, {
  required String operatingSystem,
  bool installed = false,
  bool windowsArm64 = false,
  bool portableAppImage = false,
  List<String> androidAbis = const [],
}) {
  ReleaseAsset? ending(String suffix) {
    for (final asset in assets) {
      if (asset.name.toLowerCase().endsWith(suffix)) return asset;
    }
    return null;
  }

  ReleaseAsset? macZip() {
    for (final asset in assets) {
      final name = asset.name.toLowerCase();
      if (name.endsWith('.zip') && !name.contains('-windows-')) return asset;
    }
    return null;
  }

  if (operatingSystem == 'android') {
    for (final abi in androidAbis.where(androidReleaseAbis.contains)) {
      if (ending('-android-$abi.apk') case final asset?) return asset;
    }
    return null;
  }
  return switch (operatingSystem) {
    'windows' => _selectWindowsAsset(ending, installed: installed, arm64: windowsArm64),
    'macos' => ending('.dmg') ?? macZip(),
    'linux' => portableAppImage ? ending('.appimage') ?? ending('.deb') : ending('.deb') ?? ending('.appimage'),
    _ => null,
  };
}

/// The application directory zip of this architecture; ARM64 machines fall back to x64 like the installers do.
ReleaseAsset? selectWindowsZip(List<ReleaseAsset> assets, {required bool arm64}) {
  ReleaseAsset? ending(String suffix) {
    for (final asset in assets) {
      if (asset.name.toLowerCase().endsWith(suffix)) return asset;
    }
    return null;
  }

  final x64 = ending('-windows-x64.zip');
  return arm64 ? ending('-windows-arm64.zip') ?? x64 : x64;
}

/// ARM64 Windows packages end with `-arm64.exe` so older x64 clients that match `-setup.exe` / `-portable.exe`
/// never pick an ARM64 build. ARM64 machines still fall back to x64 when a release ships only x64.
ReleaseAsset? _selectWindowsAsset(
  ReleaseAsset? Function(String suffix) ending, {
  required bool installed,
  required bool arm64,
}) {
  final x64Setup = ending('-windows-x64-setup.exe') ?? ending('-setup.exe');
  final x64Portable = ending('-windows-x64-portable.exe') ?? ending('-portable.exe');
  if (!arm64) return installed ? x64Setup ?? x64Portable : x64Portable ?? x64Setup;
  final armSetup = ending('-setup-arm64.exe') ?? ending('-windows-arm64-setup.exe');
  final armPortable = ending('-portable-arm64.exe') ?? ending('-windows-arm64-portable.exe');
  return installed
      ? armSetup ?? x64Setup ?? armPortable ?? x64Portable
      : armPortable ?? x64Portable ?? armSetup ?? x64Setup;
}

bool _isWindowsArm64() {
  final env = Platform.environment;
  return env['PROCESSOR_ARCHITECTURE']?.toUpperCase() == 'ARM64' ||
      env['PROCESSOR_ARCHITEW6432']?.toUpperCase() == 'ARM64';
}

/// Inno Setup keeps `unins000.exe` next to the app; the portable launcher unpacks without one.
bool _hasUninstaller() {
  try {
    for (final entry in File(Platform.resolvedExecutable).parent.listSync()) {
      final name = entry.uri.pathSegments.last.toLowerCase();
      if (name.startsWith('unins') && name.endsWith('.exe')) return true;
    }
  } on FileSystemException {
    return false;
  }
  return false;
}

final _languageBlock = RegExp(r'<!--\s*([a-zA-Z-]+)\s*-->([\s\S]*?)<!--\s*/\1\s*-->');

/// A body may carry one block per language, marked `<!-- zh -->`; pick the one the app speaks.
/// Bodies without markers are shown as they are, which keeps older releases readable.
String releaseNotesFor(String notes, String languageCode) {
  final blocks = <String, String>{};
  for (final match in _languageBlock.allMatches(notes)) {
    // The first block for a language wins, so a stray repeated marker cannot shadow the real one.
    blocks.putIfAbsent(match[1]!.toLowerCase(), () => match[2]!.trim());
  }
  if (blocks.isEmpty) return _alternatingNotes(notes, languageCode);
  final wanted = languageCode.toLowerCase();
  final exact = blocks[wanted];
  if (exact != null) return exact;
  for (final entry in blocks.entries) {
    if (entry.key.startsWith('$wanted-')) return entry.value;
  }
  return blocks['en'] ?? blocks.values.first;
}

final _cjk = RegExp(r'[㐀-䶿一-鿿豈-﫿]');
final _latin = RegExp(r'[A-Za-z]');

/// A body written as one Chinese line followed by its English line, without marker blocks. Only non-empty
/// lines outside code fences count, and at least two pairs must strictly alternate between the two languages;
/// a mixed line or any other arrangement is shown as written rather than risking dropped content.
String _alternatingNotes(String notes, String languageCode) {
  final lines = notes.split('\n');
  final chinese = List<bool?>.filled(lines.length, null);
  var previous = false, seen = 0, zh = 0, en = 0, fenced = false;
  for (var i = 0; i < lines.length; i++) {
    final text = lines[i].trim();
    if (text.startsWith('```')) {
      fenced = !fenced;
      continue;
    }
    if (fenced || text.isEmpty) continue;
    final hasCjk = _cjk.hasMatch(text), hasLatin = _latin.hasMatch(text);
    if (!hasCjk && !hasLatin) return notes.trim();
    final isZh = hasCjk;
    if (seen > 0 && isZh == previous) return notes.trim();
    previous = isZh;
    chinese[i] = isZh;
    seen++;
    isZh ? zh++ : en++;
  }
  // Two pairs is the smallest body that reads as a translation rather than one sentence beside another.
  if (zh < 2 || en < 2) return notes.trim();
  final wanted = languageCode.toLowerCase().startsWith('zh');
  final kept = [
    for (var i = 0; i < lines.length; i++)
      if (chinese[i] == null || chinese[i] == wanted) lines[i],
  ];
  final text = kept.join('\n').replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
  return text.isEmpty ? notes.trim() : text;
}

typedef AndroidUpdate = ({ReleaseNote release, ReleaseAsset asset, String abi});

/// The newest checksummed release with an APK for one of the peer's preferred ABIs.
AndroidUpdate? latestAndroidUpdate(Iterable<ReleaseNote> releases, List<String> abis) {
  for (final release in releases) {
    if (release.checksums == null) continue;
    for (final abi in abis) {
      for (final asset in release.assets) {
        final package = AndroidUpdatePackage(version: release.version, abi: abi, size: asset.size);
        if (asset.name == package.name && package.valid) return (release: release, asset: asset, abi: abi);
      }
    }
  }
  return null;
}

/// Whether [candidate] is a later dotted number than [current]; anything unreadable counts as not newer.
bool isNewerVersion(String candidate, String current) {
  final a = _numbers(candidate), b = _numbers(current);
  if (a.isEmpty || b.isEmpty) return false;
  for (var i = 0; i < a.length || i < b.length; i++) {
    final left = i < a.length ? a[i] : 0;
    final right = i < b.length ? b[i] : 0;
    if (left != right) return left > right;
  }
  return false;
}

List<int> _numbers(String version) {
  final out = <int>[];
  for (final part in version.split(RegExp(r'[.+-]'))) {
    final number = int.tryParse(part);
    if (number == null) break;
    out.add(number);
  }
  return out;
}

abstract class ReleaseSource {
  Future<List<ReleaseNote>> fetch();
}

/// A release list in GitHub's API shape: GitHub itself, or the mirror's static copy ([url]).
class GithubReleaseSource implements ReleaseSource {
  GithubReleaseSource({
    HttpClient Function()? clientFactory,
    this.timeout = const Duration(seconds: 10),
    this.url = releaseFeedUrl,
  }) : _clientFactory = clientFactory ?? HttpClient.new;

  final HttpClient Function() _clientFactory;
  final String url;
  final Duration timeout;
  static const maxResponseBytes = 2 << 20;

  @override
  Future<List<ReleaseNote>> fetch() async {
    final client = _clientFactory();
    client.connectionTimeout = timeout;
    try {
      final request = await client.getUrl(Uri.parse(url)).timeout(timeout);
      request.headers
        ..set(HttpHeaders.acceptHeader, 'application/vnd.github+json')
        ..set(HttpHeaders.userAgentHeader, 'Sshairy/$appVersion');
      final response = await request.close().timeout(timeout);
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      return await _decodeReleaseFeed(response).timeout(timeout);
    } finally {
      client.close(force: true);
    }
  }
}

Future<List<ReleaseNote>> _decodeReleaseFeed(Stream<List<int>> chunks) async {
  final body = <int>[];
  await for (final chunk in chunks) {
    if (body.length + chunk.length > GithubReleaseSource.maxResponseBytes) {
      throw const HttpException('release list too large');
    }
    body.addAll(chunk);
  }
  return parseReleases(jsonDecode(utf8.decode(body, allowMalformed: true)));
}

Future<List<ReleaseNote>> _relayedReleaseFeed(OpenUpdateRelay open) async {
  final fs = await open();
  try {
    return await _decodeReleaseFeed(fs.read(releaseFeedPath));
  } finally {
    await fs.close();
  }
}

/// Applies the "update route" setting: one source, or both at once where the first usable answer wins.
class RoutedReleaseSource implements ReleaseSource {
  RoutedReleaseSource({
    required this.github,
    required this.mirror,
    required this.route,
    this.grace = const Duration(milliseconds: 1500),
  });

  final ReleaseSource github, mirror;
  final UpdateRoute Function() route;

  /// How long the second answer is awaited once the first has arrived, so a stale mirror cannot hide a newer release.
  final Duration grace;

  @override
  Future<List<ReleaseNote>> fetch() => switch (route()) {
    UpdateRoute.github => github.fetch(),
    UpdateRoute.mirror => mirror.fetch(),
    UpdateRoute.auto => _race(),
  };

  Future<List<ReleaseNote>> _race() => pickUpdateAnswer(
    [github.fetch(), mirror.fetch()],
    versionOf: (releases) => releases.firstOrNull?.version,
    grace: grace,
  );
}

/// The first usable answer, unless another that arrives within [grace] has a newer version (a stale mirror, say).
/// Answers with the same version go to whoever came first, which is also the quicker download.
/// Throws when every attempt fails.
Future<T> pickUpdateAnswer<T>(
  Iterable<Future<T>> attempts, {
  required String? Function(T answer) versionOf,
  required Duration grace,
}) async {
  final answers = <T>[];
  final first = Completer<void>(), all = Completer<void>();
  var pending = attempts.length;
  void settle() {
    if (!first.isCompleted) first.complete();
    if (--pending == 0) all.complete();
  }

  for (final attempt in attempts) {
    unawaited(
      attempt.then<void>(
        (answer) {
          answers.add(answer);
          settle();
        },
        onError: (Object _) => --pending == 0 ? all.complete() : null,
      ),
    );
  }
  // A failure only ends the wait when it was the last attempt.
  unawaited(all.future.then((_) => first.isCompleted ? null : first.complete()));
  await first.future;
  if (answers.isEmpty) throw const HttpException('no update source answered');
  if (pending > 0) await Future.any([all.future, Future<void>.delayed(grace)]);
  var best = answers.first;
  for (final answer in answers.skip(1)) {
    final a = versionOf(answer), b = versionOf(best);
    if (a != null && (b == null || isNewerVersion(a, b))) best = answer;
  }
  return best;
}

final releaseSourceProvider = Provider<ReleaseSource>(
  (ref) => RoutedReleaseSource(
    github: GithubReleaseSource(),
    mirror: GithubReleaseSource(url: mirrorFeedUrl),
    route: () => ref.read(settingsProvider).get(SettingKeys.updateRoute),
  ),
);

enum UpdateStatus { idle, checking, upToDate, available, failed }

class UpdateState {
  const UpdateState(this.status, {this.releases = const []});

  final UpdateStatus status;
  final List<ReleaseNote> releases;

  Iterable<ReleaseNote> get newerReleases => releases.where(_isUpdate);

  ReleaseNote? get latest => (status == UpdateStatus.available ? newerReleases : releases).firstOrNull;

  static bool _isUpdate(ReleaseNote release) => isNewerVersion(release.version, appVersion);
}

class UpdateCheck extends Notifier<UpdateState> {
  Future<void>? _checking;

  @override
  UpdateState build() => const UpdateState(UpdateStatus.idle);

  /// A [silent] check runs behind the user's back: it shows no checking or failed state and keeps
  /// whatever the last visible answer was, so the title-bar reminder does not flicker or lie.
  Future<void> check({bool silent = false, bool preferRelay = false}) =>
      _checking ??= _check(silent: silent, preferRelay: preferRelay).whenComplete(() => _checking = null);

  Future<void> _check({required bool silent, required bool preferRelay}) async {
    if (!silent) state = const UpdateState(UpdateStatus.checking);
    try {
      final releases = await _fetchReleases(preferRelay: preferRelay);
      if (!ref.mounted) return;
      state = UpdateState(
        releases.any(UpdateState._isUpdate) ? UpdateStatus.available : UpdateStatus.upToDate,
        releases: releases,
      );
    } on Object {
      if (!silent && ref.mounted) state = const UpdateState(UpdateStatus.failed);
    }
  }

  Future<List<ReleaseNote>> _fetchReleases({required bool preferRelay}) async {
    final relay = ref.read(updateRelayProvider);
    if (preferRelay && relay != null) return _relayedReleaseFeed(relay);
    try {
      return await ref.read(releaseSourceProvider).fetch();
    } on Object {
      final fallback = ref.mounted ? ref.read(updateRelayProvider) : null;
      if (fallback == null) rethrow;
      return _relayedReleaseFeed(fallback);
    }
  }
}

final updateCheckProvider = NotifierProvider<UpdateCheck, UpdateState>(UpdateCheck.new);
