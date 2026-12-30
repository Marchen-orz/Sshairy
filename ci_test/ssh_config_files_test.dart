import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/hosts/adapters/ssh_config_files.dart';
import 'package:sshairy/features/hosts/domain/ssh_config.dart';

void main() {
  late Directory home;
  setUp(() => home = Directory.systemTemp.createTempSync('sshairy-config-'));
  tearDown(() => home.deleteSync(recursive: true));

  void write(String path, String text) => File('${home.path}/$path')
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  Future<SshConfig> load() async {
    final file = await readSshConfig('${home.path}/.ssh/config', homeDirectory: home.path);
    return parseSshConfig(file.input, defaultUser: 'me', home: file.home);
  }

  SshConfigHost host(SshConfig config, String alias) => config.hosts.singleWhere((h) => h.alias == alias);

  // Issue #31: OrbStack writes this Include itself, and it used to block every host in the file.
  test('a home Include outside the config folder is read and blocks no other host', () async {
    write('.orbstack/ssh/config', 'Host orb\n  HostName 127.0.0.1\n  Port 32222\n  ProxyCommand helper\n');
    write('.ssh/config', 'Include ~/.orbstack/ssh/config\nHost web\n  HostName web.example\n');
    final config = await load();
    expect(config.complete, isTrue);
    expect(host(config, 'web').blocked, isFalse);
    expect(host(config, 'orb').port, 32222);
    expect(host(config, 'orb').issues.single.kind, SshConfigIssueKind.proxyCommand);
    expect(host(config, 'orb').file, '~/.orbstack/ssh/config');
  });

  test('absolute, parent and wildcard Includes are read; dot files are not matched', () async {
    write('abs/one', 'Host one\n');
    write('up/two', 'Host two\n');
    write('.ssh/conf.d/three', 'Host three\n');
    File('${home.path}/.ssh/conf.d/.DS_Store').writeAsBytesSync([0xff, 0xfe, 0x00]);
    write('.ssh/config', 'Include "${home.path.replaceAll(r'\', '/')}/abs/one" ../up/two conf.d/*\n');
    final config = await load();
    expect(config.hosts.map((h) => h.alias), ['one', 'two', 'three']);
    expect(config.hosts.any((h) => h.blocked), isFalse);
    expect(host(config, 'three').file, 'conf.d/three');
  });

  test('options after an Include keep the scope they had before it', () async {
    write('.ssh/extra', 'Host extra\n  HostName extra.example\n');
    write('.ssh/config', 'Include extra\nProxyJump bastion\nHost web\n  Include extra\n  User deploy\n');
    final config = await load();
    expect(host(config, 'web').jumps, ['bastion']);
    expect(host(config, 'web').username, 'deploy');
    expect(host(config, 'extra').jumps, ['bastion']);
    expect(host(config, 'extra').username, 'me');
    expect(config.issues, isEmpty);
  });

  test('a missing Include is reported without blocking, as OpenSSH skips it', () async {
    write('.ssh/config', 'Include ~/gone/config none.d/*\nHost web\n');
    final config = await load();
    expect(config.issues.map((i) => i.kind), everyElement(SshConfigIssueKind.includeMissing));
    expect(config.issues, hasLength(2));
    expect(host(config, 'web').blocked, isFalse);
  });

  test('unsupported paths, cycles and limits still block every host', () async {
    write('.ssh/loop', 'Include config\n');
    for (var i = 0; i <= sshConfigMaxFiles; i++) {
      write('.ssh/many/$i', '');
    }
    for (final (include, kind) in [
      ('~other/config', SshConfigIssueKind.includeUnsupported),
      (r'${HOME}/config', SshConfigIssueKind.includeUnsupported),
      ('//server/share/config', SshConfigIssueKind.includeUnsupported),
      ('loop', SshConfigIssueKind.includeCycle),
      ('many/*', SshConfigIssueKind.includeLimit),
    ]) {
      write('.ssh/config', 'Include $include\nHost web\n');
      final config = await load();
      expect(config.issues.map((i) => i.kind), [kind], reason: include);
      expect(host(config, 'web').issues.single.kind, SshConfigIssueKind.incomplete, reason: include);
    }
  });
}
