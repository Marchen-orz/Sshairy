import 'dart:io';

import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/composition.dart';
import 'package:sshairy/features/capabilities/api.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/result.dart';

class _Allow implements AgentAuthority {
  @override
  Future<Result<void>> authorize(Capability capability, Map<String, Object?> args, RequestContext context) async =>
      const Ok(null);
  @override
  Future<Result<void>> revalidate(Capability capability, Map<String, Object?> args, RequestContext context) async =>
      const Ok(null);
}

void main() {
  late ProviderContainer container;
  late CapabilityDispatcher dispatcher;
  setUp(() {
    final dir = Directory.systemTemp.createTempSync('sshairy-undo-');
    container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path), ...appOverrides()]);
    addTearDown(() {
      container.dispose();
      dir.deleteSync(recursive: true);
    });
    dispatcher = container.read(capabilityDispatcherProvider);
  });

  Future<({String capability, Map<String, Object?> args})> airyPatch(Map<String, Object?> patch) async {
    final result = await dispatcher.dispatch('settings.patch', {
      ...patch,
      'expectedRevision': container.read(settingsProvider.notifier).revision,
    }, RequestContext(Origin.agent, authority: _Allow()));
    final undo = ((result as Ok).value as Map)['undo'] as Map;
    return (capability: undo['capability'] as String, args: (undo['args'] as Map).cast<String, Object?>());
  }

  test('undo puts back only what still holds the value Airy set', () async {
    final undo = await airyPatch({'fontSize': 18, 'themeMode': 'dark'});
    expect(container.read(settingsProvider).fontSize, 18);
    await container.read(settingsProvider.notifier).patch({'themeMode': 'light'});
    final result = await dispatcher.dispatch(undo.capability, undo.args, RequestContext(Origin.ui));
    expect((result as Ok).value, {'restored': 1, 'conflicts': 1});
    expect(container.read(settingsProvider).fontSize, 14);
    expect(container.read(settingsProvider).get(SettingKeys.themeMode), ThemeMode.light);
  });

  test('Airy itself can neither see nor call the restore', () async {
    final undo = await airyPatch({'fontSize': 20});
    final refused = await dispatcher.dispatch(
      undo.capability,
      undo.args,
      RequestContext(Origin.agent, authority: _Allow()),
    );
    expect((refused as Err).error.code, 'notExposed');
    expect(container.read(settingsProvider).fontSize, 20);
    final ui = await dispatcher.dispatch('settings.patch', {'fontSize': 16}, RequestContext(Origin.ui));
    expect(ui, isA<Ok>().having((ok) => ok.value, 'value', isNull), reason: 'only Airy gets an undo record');
  });
}
