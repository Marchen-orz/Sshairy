import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/capabilities/api.dart';
import 'package:sshairy/foundation/audit_log.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/foundation/result.dart';

class _Allow implements AgentAuthority {
  _Allow(this.allow);
  final bool allow;
  @override
  Future<Result<void>> authorize(Capability capability, Map<String, Object?> args, RequestContext context) async =>
      allow ? const Ok(null) : const Err(AppError('denied'));
  @override
  Future<Result<void>> revalidate(Capability capability, Map<String, Object?> args, RequestContext context) async =>
      const Ok(null);
}

void main() {
  late Directory directory;
  setUp(() async => directory = await Directory.systemTemp.createTemp('sshairy-audit-'));
  tearDown(() => directory.delete(recursive: true));

  Capability capability(Result<Object?> result) => FunctionCapability(
    'command.execute',
    Effect.remoteWrite,
    (_, _) async => result,
    agentExposed: true,
    externalAgentExposed: true,
    inputSchema: const {
      'type': 'object',
      'properties': {
        'hostId': {'type': 'string'},
        'command': {'type': 'string'},
      },
    },
  );

  test('AI calls are audited with identifiers and codes only; UI calls are not', () async {
    final log = AuditLog(directory.path);
    const secret = 'rm -rf /srv/private-path';
    final dispatcher = CapabilityDispatcher(audit: log, [capability(const Ok('output text'))]);
    final args = {'hostId': 'host-1', 'command': secret};
    await dispatcher.dispatch('command.execute', args, RequestContext(Origin.agent, authority: _Allow(true)));
    await dispatcher.dispatch(
      'command.execute',
      args,
      RequestContext(Origin.externalAgent, authority: _Allow(false), operationId: const OperationId('op-2')),
    );
    await dispatcher.dispatch('command.execute', args, RequestContext(Origin.ui));
    await dispatcher.dispatch('missing.tool', args, RequestContext(Origin.agent, authority: _Allow(true)));
    final records = await log.readRecent();
    final text = directory.listSync().whereType<File>().map((file) => file.readAsStringSync()).join();
    expect(text, isNot(contains(secret)));
    expect(text, isNot(contains('output text')));
    expect(records, hasLength(3));
    final [unknown, refused, done] = records;
    expect((done.origin, done.capability, done.approved, done.result), ('agent', 'command.execute', true, 'ok'));
    expect(done.hosts, ['host-1']);
    expect(
      (refused.origin, refused.operation, refused.approved, refused.result),
      ('externalAgent', 'op-2', false, 'denied'),
    );
    expect((unknown.capability, unknown.result), ('unknown', 'unknownCapability'));
  });

  test('old days are removed and the total stays within the size limit', () async {
    var now = DateTime.utc(2026, 12, 1);
    File('${directory.path}/audit-20261001.jsonl').writeAsStringSync('{}\n');
    File('${directory.path}/audit-20261125.jsonl').writeAsStringSync('x' * 300);
    final log = AuditLog(directory.path, maxBytes: 600, now: () => now);
    void write() => log.record(
      origin: 'agent',
      capability: 'host.list',
      version: 1,
      operation: 'op',
      hosts: const [],
      approved: true,
      result: 'ok',
    );
    write();
    await log.idle;
    final names = directory.listSync().map((entity) => entity.uri.pathSegments.last).toSet();
    expect(names, {'audit-20261125.jsonl', 'audit-20261201.jsonl'});
    now = DateTime.utc(2026, 12, 2);
    for (var i = 0; i < 6; i++) {
      write();
    }
    await log.idle;
    final sizes = directory.listSync().whereType<File>().fold<int>(0, (sum, file) => sum + file.lengthSync());
    expect(sizes, lessThanOrEqualTo(600));
    expect(File('${directory.path}/audit-20261125.jsonl').existsSync(), isFalse);
    final records = await log.readRecent();
    expect(records.any((record) => record.dropped > 0), isFalse);
  });

  test('a record that does not fit today is dropped and counted on the next one', () async {
    var now = DateTime.utc(2026, 12, 1);
    final log = AuditLog(directory.path, maxBytes: 300, now: () => now);
    void write() => log.record(
      origin: 'agent',
      capability: 'host.list',
      version: 1,
      operation: 'op',
      hosts: const [],
      approved: true,
      result: 'ok',
    );
    for (var i = 0; i < 4; i++) {
      write();
    }
    now = DateTime.utc(2026, 12, 2);
    write();
    await log.idle;
    final records = await log.readRecent();
    expect(records.first.dropped, greaterThan(0));
  });

  test('malformed or extra-field lines are not shown', () async {
    File('${directory.path}/audit-20261201.jsonl').writeAsStringSync(
      '{"time":"2026-12-01T00:00:00Z","origin":"agent","capability":"host.list","version":1,"op":"a",'
      '"decision":"approved","result":"ok","command":"ls"}\n'
      '{"time":"2026-12-01T00:00:00Z","origin":"agent","capability":"host.list","version":1,"op":"b",'
      '"decision":"approved","result":"ok"}\n',
    );
    final records = await AuditLog(directory.path).readRecent();
    expect(records.single.operation, 'b');
  });
}
