import 'dart:convert';

import '../../../foundation/cancellation.dart';
import '../../../foundation/ids.dart';
import '../../../foundation/known_secrets.dart';
import '../../../foundation/secret_redaction.dart';
import 'insertion.dart';
import 'terminal_target.dart';

/// A logical session target, without authentication details or a local executable path.
sealed class TerminalAiTarget {
  const TerminalAiTarget();
}

final class SshTerminalAiTarget extends TerminalAiTarget {
  const SshTerminalAiTarget(this.hostId);
  final HostId hostId;
}

final class LocalTerminalAiTarget extends TerminalAiTarget {
  const LocalTerminalAiTarget(this.kind);
  final LocalShellKind kind;
}

enum TerminalAiPrompt { unavailable, unknown, recognized, semantic }

class TerminalHistorySession {
  const TerminalHistorySession({
    required this.sessionId,
    required this.target,
    required this.label,
    required this.generation,
    required this.historyRevision,
    required this.binding,
    this.tabId,
    this.paneId,
  });

  final SessionId sessionId;
  final TerminalAiTarget target;
  final String label;
  final int generation, historyRevision;

  /// Local workspace IDs for layout actions; never credentials or transport identity.
  final String? tabId, paneId;

  /// Local identity only; never serialize or send it to a model.
  final Object binding;
}

class TerminalHistorySnapshot {
  const TerminalHistorySnapshot({required this.session, required this.prompt, required this.history, this.directory});

  final TerminalHistorySession session;
  final String? directory;
  final TerminalAiPrompt prompt;
  final List<TerminalAiHistoryEntry> history;
}

/// The visible screen only, never scrollback; text is already bounded by the caller's limits.
class TerminalScreenSnapshot {
  const TerminalScreenSnapshot({
    required this.session,
    required this.text,
    required this.firstLine,
    required this.lastLine,
    required this.truncated,
    this.wrapped = const {},
  });

  final TerminalHistorySession session;
  final String text;
  final int firstLine, lastLine;
  final bool truncated;

  /// Indexes of [text] lines that soft-wrap on from the line before.
  final Set<int> wrapped;
}

abstract interface class TerminalHistoryReader {
  List<TerminalHistorySession> get sessions;
  SessionId? get focusedSession;
  bool isCurrent(TerminalHistorySession expected);
  TerminalHistorySnapshot? read(TerminalHistorySession expected);
  TerminalScreenSnapshot? readScreen(TerminalHistorySession expected, {int maxLines = 200, int maxBytes = 32768});
}

/// Only currently echoed input and already known directory metadata. No output or history is read implicitly.
/// A recognized prompt is a compatibility heuristic, not proof of the remote account or nested shell identity.
class TerminalAiContext {
  const TerminalAiContext({
    required this.sessionId,
    required this.target,
    required this.generation,
    required this.revision,
    required this.prompt,
    this.historyRevision = 0,
    this.draft,
    this.directory,
    this.server,
  });

  final SessionId sessionId;
  final TerminalAiTarget target;
  final int generation, revision, historyRevision;
  final TerminalAiPrompt prompt;

  /// [server] is the raw SSH identification line; the AI lane sanitizes it before sending.
  final String? draft, directory, server;
  bool get ready => draft != null && (prompt == TerminalAiPrompt.recognized || prompt == TerminalAiPrompt.semantic);
}

class TerminalAiSnapshot {
  const TerminalAiSnapshot({
    required this.context,
    required this.text,
    required this.firstLine,
    required this.lastLine,
    required this.truncated,
  });

  final TerminalAiContext context;
  final String text;
  final int firstLine, lastLine;
  final bool truncated;
}

abstract interface class TerminalContextReader {
  TerminalAiContext readAiContext();

  /// Explicit local access only. Callers still need a separate grant before sending terminal content to a model.
  TerminalAiSnapshot? readAiSnapshot(TerminalAiContext expected, {int maxLines = 200, int maxBytes = 32768});
}

enum TerminalAiGenerationKind { command, done }

class TerminalAiGeneration {
  const TerminalAiGeneration(this.kind, {this.command, this.message, this.callId});
  final TerminalAiGenerationKind kind;
  final String? command, message, callId;
}

enum TerminalAiHistoryResultStatus { available, truncated, unavailable }

enum TerminalAiHistoryBoundary { prompt, osc133, osc633 }

class TerminalAiHistoryEntry {
  const TerminalAiHistoryEntry({
    required this.text,
    required this.at,
    required this.generation,
    this.output = '',
    this.resultStatus = TerminalAiHistoryResultStatus.unavailable,
    this.exitCode,
    this.boundary,
  });
  final String text, output;
  final DateTime at;
  final int generation;
  final TerminalAiHistoryResultStatus resultStatus;
  final int? exitCode;
  final TerminalAiHistoryBoundary? boundary;

  TerminalAiHistoryEntry withResult({
    required TerminalAiHistoryResultStatus status,
    required String output,
    int? exitCode,
    TerminalAiHistoryBoundary? boundary,
  }) => TerminalAiHistoryEntry(
    text: text,
    at: at,
    generation: generation,
    output: output,
    resultStatus: status,
    exitCode: exitCode,
    boundary: boundary,
  );
}

final _terminalAiSensitive = RegExp(
  r'(?:password|passwd|passphrase|secret|token|api[-_]?key|authorization|private[-_]?key|BEGIN [A-Z ]*PRIVATE KEY|\bBearer[ \t]+[A-Za-z0-9._~+/=\-]+)',
  caseSensitive: false,
);

/// Auxiliary filtering only; it cannot identify every unknown secret. Also matches secrets used in the last hour.
bool terminalAiSensitiveText(String text) => _terminalAiSensitive.hasMatch(text) || knownSecrets.foundIn(text);

/// Masks secret-like values in each logical line (rows joined across [wrapped]) and private key blocks, keeping the
/// rest; [lines] counts the logical lines changed. Auxiliary filtering only, like [terminalAiSensitiveText].
({String text, int lines}) terminalAiRedactSensitiveLines(String text, {Set<int> wrapped = const {}}) {
  final rows = text.split('\n'), shown = <String>[];
  final redactor = SecretRedactor();
  var count = 0;
  for (var start = 0; start < rows.length;) {
    var end = start + 1;
    while (end < rows.length && wrapped.contains(end)) {
      end++;
    }
    final group = rows.sublist(start, end), line = group.join(), before = redactor.count;
    final masked = redactor.line(line);
    if (masked == null || redactor.count != before) {
      if (masked != null) shown.add(masked);
      count++;
    } else {
      shown.addAll(group);
    }
    start = end;
  }
  return (text: shown.join('\n'), lines: count);
}

final _keyBegin = RegExp(r'-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----');
final _keyEnd = RegExp(r'-----END [A-Z0-9 ]*PRIVATE KEY-----');

/// A command result with secret-like values masked and everything else kept (docs/AI.md §4.3).
String terminalAiMaskedOutput(String output, {Set<int> wrapped = const {}}) {
  final text = terminalAiRedactSensitiveLines(output, wrapped: wrapped).text;
  final end = SecretFilter.enabled ? _keyEnd.firstMatch(text) : null;
  // The head of a private key may have scrolled away, leaving only its body and end.
  if (end == null || _keyBegin.hasMatch(text.substring(0, end.start))) return text;
  return '$redactedMark\n${text.substring(end.start)}';
}

final _terminalAiErrorOutput = RegExp(
  r'(?:command not found|not recognized as (?:the name of a cmdlet|an internal or external command)|'
  r'no such file or directory|permission denied|operation not permitted|'
  r'is not a git command|unknown (?:option|flag|command)|unrecognized option|invalid option|'
  r'syntax error|commandnotfoundexception|cannot find path|cannot access|fatal:|error:|failed:)',
  caseSensitive: false,
);

/// Conservative error-text check used only when no semantic OSC 133 exit code is available.
bool terminalAiOutputLooksFailed(String output) {
  final trimmed = output.trim();
  if (trimmed.isEmpty) return false;
  return _terminalAiErrorOutput.hasMatch(trimmed);
}

/// Whether [entry] represents a failed run. With semantic integration, exitCode is authoritative.
bool terminalAiEntryFailed(TerminalAiHistoryEntry entry, {required bool semantic}) {
  if (entry.exitCode != null) return entry.exitCode != 0;
  if (semantic) return false;
  return entry.resultStatus != TerminalAiHistoryResultStatus.unavailable && terminalAiOutputLooksFailed(entry.output);
}

Map<String, Object?> terminalAiHistoryData(TerminalAiHistoryEntry entry) => {
  'text': entry.text,
  'at': entry.at.toUtc().toIso8601String(),
  'result': {
    'status': entry.resultStatus.name,
    if (entry.resultStatus != TerminalAiHistoryResultStatus.unavailable) 'text': entry.output,
    if (entry.exitCode != null) 'exitCode': entry.exitCode,
    if (entry.boundary != null) 'boundary': entry.boundary!.name,
  },
};

/// Keeps complete command records and shares the remaining encoded budget between their results.
List<TerminalAiHistoryEntry> boundedTerminalAiHistory(
  Iterable<TerminalAiHistoryEntry> history, {
  int maxEntries = 8,
  int maxBytes = 4096,
}) {
  final selected = <TerminalAiHistoryEntry>[], originals = <TerminalAiHistoryEntry>[];
  var bytes = 2;
  for (var entry in history.toList().reversed) {
    if (selected.length == maxEntries) break;
    if (!validTerminalAiCommand(entry.text) ||
        entry.text.startsWith(' ') ||
        terminalAiSensitiveText(entry.text) ||
        !_terminalAiHistoryOutputValid(entry.output)) {
      continue;
    }
    // Again here: a secret the app used after the command ran is known only now.
    final masked = terminalAiMaskedOutput(entry.output);
    if (masked != entry.output) {
      entry = entry.withResult(
        status: entry.resultStatus,
        output: masked,
        exitCode: entry.exitCode,
        boundary: entry.boundary,
      );
    }
    final empty = entry.resultStatus == TerminalAiHistoryResultStatus.unavailable
        ? entry.output.isEmpty
              ? entry
              : entry.withResult(
                  status: TerminalAiHistoryResultStatus.unavailable,
                  output: '',
                  exitCode: entry.exitCode,
                  boundary: entry.boundary,
                )
        : entry.output.isEmpty
        ? entry
        : entry.withResult(
            status: TerminalAiHistoryResultStatus.truncated,
            output: '',
            exitCode: entry.exitCode,
            boundary: entry.boundary,
          );
    final size = utf8.encode(jsonEncode(terminalAiHistoryData(empty))).length + (selected.isEmpty ? 0 : 1);
    if (bytes + size > maxBytes) continue;
    originals.add(entry);
    selected.add(empty);
    bytes += size;
  }
  var remaining = originals
      .where((entry) => entry.output.isNotEmpty && entry.resultStatus != TerminalAiHistoryResultStatus.unavailable)
      .length;
  for (var i = 0; i < selected.length; i++) {
    final entry = originals[i];
    if (entry.output.isEmpty || entry.resultStatus == TerminalAiHistoryResultStatus.unavailable) continue;
    final allowance = (maxBytes - bytes) ~/ remaining--;
    final text = StringBuffer();
    var added = 0;
    for (final rune in entry.output.runes) {
      final char = String.fromCharCode(rune);
      final size = utf8.encode(jsonEncode(char)).length - 2;
      if (added + size > allowance) break;
      text.write(char);
      added += size;
    }
    final output = text.toString();
    selected[i] = output == entry.output
        ? entry
        : entry.withResult(
            status: TerminalAiHistoryResultStatus.truncated,
            output: output,
            exitCode: entry.exitCode,
            boundary: entry.boundary,
          );
    bytes += added;
  }
  return List.unmodifiable(selected.reversed);
}

bool _terminalAiHistoryOutputValid(String text) => !text.runes.any(
  (r) =>
      r < 32 && r != 9 && r != 10 ||
      r >= 127 && r <= 159 ||
      r >= 0xd800 && r <= 0xdfff ||
      r == 0x2028 ||
      r == 0x2029 ||
      r == 0x061c ||
      r == 0x200e ||
      r == 0x200f ||
      r >= 0x202a && r <= 0x202e ||
      r >= 0x2066 && r <= 0x2069,
);

/// An earlier inline task in the same shell: what was asked and the last note shown for it.
class TerminalAiExchange {
  const TerminalAiExchange({required this.request, required this.reply, required this.generation});
  final String request, reply;
  final int generation;
}

/// A proposal and the identity of the submitted line. Results come only from filtered history.
typedef TerminalAiStep = ({String command, String message, DateTime? submittedAt, String? callId});

abstract interface class TerminalAiService {
  bool canGenerate(TerminalAiContext context);
  bool canComplete(TerminalAiContext context);
  Stream<void> get changes;
  Future<TerminalAiGeneration> generate(
    TerminalAiContext context,
    String instruction,
    CancellationToken cancel, {
    List<TerminalAiHistoryEntry> history = const [],
    List<TerminalAiStep> steps = const [],
    int stepsLeft = 12,
    List<TerminalAiExchange> previous = const [],
    void Function(String message)? onMessage,
  });

  /// The user took a shown AI completion; only a local count.
  void recordCompletionAccepted();

  /// Still valid earlier completions that the current draft extends, best first; answered locally without a request.
  List<String> cachedCompletions(TerminalAiContext context);
  Future<String?> complete(
    TerminalAiContext context,
    List<TerminalAiHistoryEntry> history,
    CancellationToken cancel, {
    void Function()? onStarted,
    void Function(Duration)? onDeferred,
  });
}

/// Why an inline request produced no usable command; carries no user text or credential.
enum TerminalAiFailureReason { unavailable, cancelled, timeout, network, http, invalid }

class TerminalAiFailure implements Exception {
  const TerminalAiFailure(this.reason, {this.statusCode});
  final TerminalAiFailureReason reason;
  final int? statusCode;
}

bool sameTerminalAiContext(TerminalAiContext a, TerminalAiContext b, {bool draft = true}) =>
    sameTerminalAiEnvironment(a, b) &&
    (!draft || (a.revision == b.revision && a.draft == b.draft)) &&
    a.historyRevision == b.historyRevision &&
    a.prompt == b.prompt;

bool sameTerminalAiEnvironment(TerminalAiContext a, TerminalAiContext b) =>
    a.sessionId == b.sessionId &&
    a.generation == b.generation &&
    a.directory == b.directory &&
    switch ((a.target, b.target)) {
      (SshTerminalAiTarget(hostId: final x), SshTerminalAiTarget(hostId: final y)) => x == y,
      (LocalTerminalAiTarget(kind: final x), LocalTerminalAiTarget(kind: final y)) => x == y,
      _ => false,
    };

abstract interface class TerminalDraftAcceptor {
  /// Full commands replace the exact echoed draft, verifying an empty echo before paste; suffixes only append.
  /// Never sends Enter or executes. The caller owns focus/IME authorization and cancels if it changes.
  Future<InsertResult> acceptAiDraft(
    TerminalAiContext expected,
    String text, {
    bool suffix = false,
    CancellationToken? cancel,
    bool Function()? isCurrent,
  });
}

bool validTerminalAiCommand(String text) =>
    text.trim().isNotEmpty &&
    text.length <= 2048 &&
    utf8.encode(text).length <= 4096 &&
    !text.runes.any(
      (r) =>
          r < 32 ||
          (r >= 127 && r <= 159) ||
          (r >= 0xd800 && r <= 0xdfff) ||
          r == 0x2028 ||
          r == 0x2029 ||
          r == 0x061c ||
          r == 0x200e ||
          r == 0x200f ||
          (r >= 0x202a && r <= 0x202e) ||
          (r >= 0x2066 && r <= 0x2069),
    );

/// Like [validTerminalAiCommand], but also accepts pasted newlines in a user's own echoed prompt draft.
bool validTerminalAiDraft(String text) =>
    text.length <= 2048 &&
    utf8.encode(text).length <= 4096 &&
    !text.runes.any(
      (r) =>
          (r < 32 && r != 10) ||
          (r >= 127 && r <= 159) ||
          (r >= 0xd800 && r <= 0xdfff) ||
          r == 0x2028 ||
          r == 0x2029 ||
          r == 0x061c ||
          r == 0x200e ||
          r == 0x200f ||
          (r >= 0x202a && r <= 0x202e) ||
          (r >= 0x2066 && r <= 0x2069),
    );
