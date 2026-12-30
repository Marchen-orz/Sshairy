import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/features/snippets/application/snippets.dart';
import 'package:sshairy/features/snippets/domain/snippet.dart';
import 'package:sshairy/features/snippets/domain/snippet_tree.dart';
import 'package:sshairy/features/snippets/presentation/snippets_panel.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _MemorySettingsNotifier extends SettingsNotifier {
  _MemorySettingsNotifier([this._initial = const {}]);

  final Map<String, dynamic> _initial;

  @override
  Settings build() => Settings.fromJson(_initial);
}

class _MemorySnippets extends Snippets {
  _MemorySnippets(this.items);

  final List<Snippet> items;

  @override
  List<Snippet> build() => items;

  @override
  Future<void> save(Snippet snippet) async {
    final index = state.indexWhere((s) => s.id == snippet.id);
    state = index < 0 ? [...state, snippet] : ([...state]..[index] = snippet);
  }

  @override
  Future<int> renameGroup(List<String> from, List<String> to) async {
    final source = normalizedSnippetTags(from);
    if (source.isEmpty) return 0;
    final target = normalizedSnippetTags(to);
    var updated = 0;
    state = [
      for (final snippet in state)
        if (snippetPathHasPrefix(snippet.tags, source))
          () {
            updated++;
            return Snippet(
              id: snippet.id,
              label: snippet.label,
              text: snippet.text,
              tags: rewriteSnippetPathPrefix(snippet.tags, source, target),
              kind: snippet.kind,
            );
          }()
        else
          snippet,
    ];
    return updated;
  }
}

Widget _app(Widget child) => MaterialApp(
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: Scaffold(
    body: Align(alignment: Alignment.bottomCenter, child: child),
  ),
);

ProviderContainer _container(List<Snippet> items, {Map<String, dynamic> settings = const {}}) {
  final container = ProviderContainer(
    overrides: [
      settingsProvider.overrideWith(() => _MemorySettingsNotifier(settings)),
      snippetsProvider.overrideWith(() => _MemorySnippets(items)),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  testWidgets('variable badges insert at selection and return focus to command', (tester) async {
    tester.view.physicalSize = const Size(480, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final container = _container([]);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: _app(const SizedBox(width: 400, height: 600, child: SnippetEditor(null))),
    ));
    final command = find.byWidgetPredicate((w) => w is TextField && w.minLines == 5);
    final field = tester.widget<TextField>(command);
    field.controller!.value = const TextEditingValue(text: 'echo old end', selection: TextSelection(baseOffset: 5, extentOffset: 8));
    await tester.tap(find.text(r'${{clipboard}}'));
    await tester.pumpAndSettle();
    expect(field.controller!.text, r'echo ${{clipboard}} end');
    expect(field.controller!.selection.baseOffset, 19);
    expect(field.focusNode!.hasFocus, isTrue);
    await tester.tap(find.text(r'${{date}}'));
    await tester.pumpAndSettle();
    expect(field.controller!.text, r'echo ${{clipboard}}${{date}} end');
    field.controller!.value = const TextEditingValue(text: 'tail');
    await tester.tap(find.text(r'${{time}}'));
    await tester.pumpAndSettle();
    expect(field.controller!.text, r'tail${{time}}');
    await tester.tap(find.text('Keys'));
    await tester.pumpAndSettle();
    expect(find.text(r'${{clipboard}}'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('buildSnippetTree returns an empty tree for no snippets', () {
    final tree = buildSnippetTree(const []);
    expect(tree.isEmpty, isTrue);
    expect(tree.folders, isEmpty);
    expect(tree.rootSnippets, isEmpty);
  });

  test('buildSnippetTree nests tags in first-seen order and computes counts', () {
    final snippets = [
      Snippet(id: 'a', label: 'Deep fish', text: 'echo 1', tags: const ['鱼', '谨慎']),
      Snippet(id: 'b', label: 'Top fish', text: 'echo 2', tags: const ['鱼']),
      Snippet(id: 'c', label: 'Compose', text: 'docker compose up', tags: const ['docker', 'compose', 'prod']),
      Snippet(id: 'd', label: 'Loose', text: 'ls'),
      Snippet(id: 'e', label: 'Blank tag', text: 'pwd', tags: const ['']),
    ];

    final tree = buildSnippetTree(snippets);
    expect(tree.isEmpty, isFalse);
    expect(tree.folders.map((f) => f.name), ['鱼', 'docker']);

    final fish = tree.folders[0];
    expect(fish.depth, 0);
    expect(fish.pathKey, '鱼');
    expect(fish.totalCount, 2);
    expect(fish.snippets.map((s) => s.id), ['b']);
    expect(fish.folders.length, 1);

    final careful = fish.folders[0];
    expect(careful.name, '谨慎');
    expect(careful.depth, 1);
    expect(careful.pathKey, '鱼\x00谨慎');
    expect(careful.totalCount, 1);
    expect(careful.snippets.map((s) => s.id), ['a']);
    expect(careful.folders, isEmpty);

    final docker = tree.folders[1];
    expect(docker.depth, 0);
    expect(docker.totalCount, 1);
    final compose = docker.folders.single;
    expect(compose.name, 'compose');
    expect(compose.depth, 1);
    expect(compose.pathKey, 'docker\x00compose');
    expect(compose.totalCount, 1);
    final prod = compose.folders.single;
    expect(prod.name, 'prod');
    expect(prod.depth, 2);
    expect(prod.pathKey, 'docker\x00compose\x00prod');
    expect(prod.totalCount, 1);
    expect(prod.snippets.map((s) => s.id), ['c']);

    expect(tree.rootSnippets.map((s) => s.id), ['d', 'e']);
    expect(fish.path, ['鱼']);
    expect(careful.path, ['鱼', '谨慎']);
    expect(prod.path, ['docker', 'compose', 'prod']);
    expect(allSnippetFolders(tree).map((f) => f.pathKey), [
      '鱼',
      '鱼\x00谨慎',
      'docker',
      'docker\x00compose',
      'docker\x00compose\x00prod',
    ]);
    expect(collectSnippetTagPaths(snippets), [
      ['鱼'],
      ['鱼', '谨慎'],
      ['docker'],
      ['docker', 'compose'],
      ['docker', 'compose', 'prod'],
    ]);
  });

  test('flattenSnippetTree respects folder expansion and places root snippets last', () {
    final tree = buildSnippetTree([
      Snippet(id: 'a', label: 'Deep fish', text: 'echo 1', tags: const ['鱼', '谨慎']),
      Snippet(id: 'b', label: 'Top fish', text: 'echo 2', tags: const ['鱼']),
      Snippet(id: 'c', label: 'Compose', text: 'docker compose up', tags: const ['docker', 'compose', 'prod']),
      Snippet(id: 'd', label: 'Loose', text: 'ls'),
      Snippet(id: 'e', label: 'Blank tag', text: 'pwd', tags: const ['']),
    ]);

    final levelOneRows = flattenSnippetTree(tree, isExpanded: (folder) => folder.depth == 0);
    expect(
      levelOneRows.map(
        (row) => switch (row) {
          SnippetFolderRow(:final folder, :final expanded) => 'F:${folder.pathKey}:$expanded',
          SnippetItemRow(:final snippet, :final depth) => 'S:${snippet.id}:$depth',
        },
      ),
      [
        'F:鱼:true',
        'F:鱼\x00谨慎:false',
        'S:b:1',
        'F:docker:true',
        'F:docker\x00compose:false',
        'S:d:0',
        'S:e:0',
      ],
    );

    final allRows = flattenSnippetTree(tree, isExpanded: (_) => true);
    expect(
      allRows.whereType<SnippetItemRow>().map((row) => '${row.snippet.id}:${row.depth}'),
      ['a:2', 'b:1', 'c:3', 'd:0', 'e:0'],
    );
  });

  testWidgets('snippets panel defaults to tree view with level-1 expanded and toggles folders', (tester) async {
    tester.view.physicalSize = const Size(480, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final container = _container([
      Snippet(id: 'deep-fish', label: 'Deep fish', text: 'echo deep', tags: const ['鱼', '谨慎']),
      Snippet(id: 'top-fish', label: 'Top fish', text: 'echo top', tags: const ['鱼']),
      Snippet(id: 'loose', label: 'Loose', text: 'ls'),
    ]);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: _app(const SizedBox(width: 400, height: 600, child: SnippetsPanel())),
      ),
    );

    final topFolder = find.byKey(const ValueKey('snippet-folder-鱼'));
    final subFolder = find.byKey(const ValueKey('snippet-folder-鱼\x00谨慎'));
    expect(topFolder, findsOneWidget);
    expect(find.text('Top fish'), findsOneWidget);
    expect(subFolder, findsOneWidget);
    expect(find.text('Deep fish'), findsNothing);
    expect(find.text('Loose'), findsOneWidget);

    await tester.tap(subFolder);
    await tester.pump();
    expect(find.text('Deep fish'), findsOneWidget);

    await tester.tap(topFolder);
    await tester.pump();
    expect(subFolder, findsNothing);
    expect(find.text('Top fish'), findsNothing);
    expect(find.text('Deep fish'), findsNothing);
    expect(find.text('Loose'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('snippets panel auto-expands matching folders while searching and restores state', (tester) async {
    tester.view.physicalSize = const Size(480, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final container = _container([
      Snippet(id: 'deep-fish', label: 'Deep fish', text: 'echo deep', tags: const ['鱼', '谨慎']),
      Snippet(id: 'top-fish', label: 'Top fish', text: 'echo top', tags: const ['鱼']),
      Snippet(id: 'loose', label: 'Loose', text: 'ls'),
    ]);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: _app(const SizedBox(width: 400, height: 600, child: SnippetsPanel())),
      ),
    );

    expect(find.text('Deep fish'), findsNothing);

    await tester.enterText(find.byType(TextField), 'Deep');
    await tester.pump();
    expect(find.byKey(const ValueKey('snippet-folder-鱼')), findsOneWidget);
    expect(find.byKey(const ValueKey('snippet-folder-鱼\x00谨慎')), findsOneWidget);
    expect(find.text('Deep fish'), findsOneWidget);
    expect(find.text('Top fish'), findsNothing);
    expect(find.text('Loose'), findsNothing);

    await tester.enterText(find.byType(TextField), '');
    await tester.pump();
    expect(find.text('Top fish'), findsOneWidget);
    expect(find.byKey(const ValueKey('snippet-folder-鱼\x00谨慎')), findsOneWidget);
    expect(find.text('Deep fish'), findsNothing);
    expect(find.text('Loose'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('snippets panel toggles between tree view and flat list', (tester) async {
    tester.view.physicalSize = const Size(480, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final container = _container([
      Snippet(id: 'deep-fish', label: 'Deep fish', text: 'echo deep', tags: const ['鱼', '谨慎']),
      Snippet(id: 'top-fish', label: 'Top fish', text: 'echo top', tags: const ['鱼']),
      Snippet(id: 'loose', label: 'Loose', text: 'ls'),
    ]);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: _app(const SizedBox(width: 400, height: 600, child: SnippetsPanel())),
      ),
    );

    final toggle = find.byKey(const ValueKey('snippets-view-toggle'));
    expect(find.byKey(const ValueKey('snippet-folder-鱼')), findsOneWidget);
    expect(find.text('Deep fish'), findsNothing);

    await tester.tap(toggle);
    await tester.pump();
    expect(find.byKey(const ValueKey('snippet-folder-鱼')), findsNothing);
    expect(find.text('Deep fish'), findsOneWidget);
    expect(find.text('Top fish'), findsOneWidget);
    expect(find.text('Loose'), findsOneWidget);

    await tester.tap(toggle);
    await tester.pump();
    expect(find.byKey(const ValueKey('snippet-folder-鱼')), findsOneWidget);
    expect(find.text('Deep fish'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('snippets panel expands all and collapses all folders in one tap', (tester) async {
    tester.view.physicalSize = const Size(480, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final container = _container([
      Snippet(id: 'deep-fish', label: 'Deep fish', text: 'echo deep', tags: const ['鱼', '谨慎']),
      Snippet(id: 'top-fish', label: 'Top fish', text: 'echo top', tags: const ['鱼']),
      Snippet(id: 'loose', label: 'Loose', text: 'ls'),
    ]);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: _app(const SizedBox(width: 400, height: 600, child: SnippetsPanel())),
      ),
    );

    final expandCollapse = find.byKey(const ValueKey('snippets-expand-collapse-all'));
    final subFolder = find.byKey(const ValueKey('snippet-folder-鱼\x00谨慎'));
    expect(expandCollapse, findsOneWidget);
    expect(find.text('Top fish'), findsOneWidget);
    expect(find.text('Deep fish'), findsNothing);

    await tester.tap(expandCollapse);
    await tester.pump();
    expect(find.text('Top fish'), findsOneWidget);
    expect(find.text('Deep fish'), findsOneWidget);

    await tester.tap(expandCollapse);
    await tester.pump();
    expect(subFolder, findsNothing);
    expect(find.text('Top fish'), findsNothing);
    expect(find.text('Deep fish'), findsNothing);
    expect(find.text('Loose'), findsOneWidget);

    await tester.tap(expandCollapse);
    await tester.pump();
    expect(subFolder, findsOneWidget);
    expect(find.text('Top fish'), findsOneWidget);
    expect(find.text('Deep fish'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('folder add button opens editor prefilled with the folder tag path', (tester) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final container = _container([
      Snippet(id: 'deep-fish', label: 'Deep fish', text: 'echo deep', tags: const ['鱼', '谨慎']),
      Snippet(id: 'top-fish', label: 'Top fish', text: 'echo top', tags: const ['鱼']),
    ]);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: _app(const SizedBox(width: 400, height: 600, child: SnippetsPanel())),
      ),
    );

    await tester.tap(find.byKey(const ValueKey('snippet-folder-add-鱼\x00谨慎')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('snippet-editor')), findsOneWidget);
    final tagsField = tester.widget<TextField>(find.byKey(const ValueKey('snippet-tags-field')));
    expect(tagsField.controller!.text, '鱼/谨慎');

    // Saving a new snippet inside a collapsed folder auto-expands it so the new item is visible.
    final editorFields = find.descendant(
      of: find.byKey(const ValueKey('snippet-editor')),
      matching: find.byType(TextField),
    );
    await tester.enterText(editorFields.at(0), 'Added deep');
    await tester.enterText(editorFields.at(1), 'echo added');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Added deep'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  test('group path helpers parse slashes, commas and spaces and rewrite prefixes', () {
    expect(parseSnippetGroupPath('docker/compose/prod'), ['docker', 'compose', 'prod']);
    expect(parseSnippetGroupPath(' docker / compose , prod '), ['docker', 'compose', 'prod']);
    expect(parseSnippetGroupPath('运维，容器\\日志'), ['运维', '容器', '日志']);
    expect(formatSnippetGroupPath(const [' docker ', '', 'compose']), 'docker/compose');
    expect(rewriteSnippetPathPrefix(const ['docker', 'compose', 'prod'], const ['docker'], const ['ops']), [
      'ops',
      'compose',
      'prod',
    ]);
    expect(rewriteSnippetPathPrefix(const ['docker', 'compose'], const ['docker', 'compose'], const ['docker']), [
      'docker',
    ]);
  });

  test('Snippets.renameGroup and dissolveGroup persist atomic updates to disk', () async {
    final dir = Directory.systemTemp.createTempSync('snippet-groups-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(container.dispose);
    final notifier = container.read(snippetsProvider.notifier);
    await notifier.save(Snippet(id: 'a', label: 'Up', text: 'docker compose up', tags: const ['docker', 'compose']));
    await notifier.save(Snippet(id: 'b', label: 'Ps', text: 'docker ps', tags: const ['docker']));
    await notifier.save(Snippet(id: 'c', label: 'Loose', text: 'ls'));

    expect(await notifier.renameGroup(const ['docker'], const ['ops', 'containers']), 2);
    expect(container.read(snippetsProvider).firstWhere((s) => s.id == 'a').tags, ['ops', 'containers', 'compose']);
    expect(container.read(snippetsProvider).firstWhere((s) => s.id == 'b').tags, ['ops', 'containers']);

    expect(await notifier.dissolveGroup(const ['ops', 'containers']), 2);
    expect(container.read(snippetsProvider).firstWhere((s) => s.id == 'a').tags, ['ops', 'compose']);
    expect(container.read(snippetsProvider).firstWhere((s) => s.id == 'b').tags, ['ops']);
    expect(container.read(snippetsProvider).firstWhere((s) => s.id == 'c').tags, isEmpty);
  });

  test('buildSnippetTree trims padded and whitespace-only tags', () {
    final tree = buildSnippetTree([
      Snippet(id: 'a', label: 'A', text: 'echo a', tags: const ['  docker ', ' compose']),
      Snippet(id: 'b', label: 'B', text: 'echo b', tags: const ['docker', 'compose']),
      Snippet(id: 'c', label: 'C', text: 'echo c', tags: const ['   ', '\t']),
    ]);
    expect(tree.folders.length, 1);
    expect(tree.folders.single.name, 'docker');
    expect(tree.folders.single.folders.single.name, 'compose');
    expect(tree.folders.single.folders.single.totalCount, 2);
    expect(tree.rootSnippets.map((s) => s.id), ['c']);
  });

  testWidgets('snippets panel creates groups, subgroups, renames and dissolves groups', (tester) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final container = _container([
      Snippet(id: 'up', label: 'Compose up', text: 'docker compose up', tags: const ['docker', 'compose']),
      Snippet(id: 'ps', label: 'Docker ps', text: 'docker ps', tags: const ['docker']),
    ]);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: _app(const SizedBox(width: 400, height: 600, child: SnippetsPanel())),
      ),
    );

    // Toolbar "New group" opens dialog then pre-fills editor with slash path.
    await tester.tap(find.byKey(const ValueKey('snippets-new-group')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('snippet-group-dialog-field')), 'ops/k8s');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('snippet-group-dialog-confirm')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byKey(const ValueKey('snippet-tags-field'))).controller!.text,
      'ops/k8s',
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Folder menu -> New subgroup prefixes parent path automatically.
    await tester.tap(find.byKey(const ValueKey('snippet-folder-menu-docker')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('New subgroup'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('snippet-group-dialog-field')), 'logs');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('snippet-group-dialog-confirm')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byKey(const ValueKey('snippet-tags-field'))).controller!.text,
      'docker/logs',
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Folder menu -> Rename group rewrites every snippet under that folder.
    await tester.tap(find.byKey(const ValueKey('snippet-folder-menu-docker')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('snippet-group-dialog-field')), 'containers');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('snippet-group-dialog-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('snippet-folder-containers')), findsOneWidget);
    expect(find.byKey(const ValueKey('snippet-folder-containers\x00compose')), findsOneWidget);

    // Folder menu -> Dissolve group moves nested snippets up one level without deleting them.
    await tester.tap(find.byKey(const ValueKey('snippet-folder-menu-containers\x00compose')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Dissolve group'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Dissolve group'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('snippet-folder-containers\x00compose')), findsNothing);
    expect(find.text('Compose up'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('snippet editor offers existing group chips, sublevel button and slash/comma splitting', (tester) async {
    tester.view.physicalSize = const Size(480, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final container = _container([
      Snippet(id: 'deep-fish', label: 'Deep fish', text: 'echo deep', tags: const ['鱼', '谨慎']),
      Snippet(id: 'top-fish', label: 'Top fish', text: 'echo top', tags: const ['鱼']),
    ]);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: _app(const SizedBox(width: 400, height: 600, child: SnippetEditor(null))),
      ),
    );

    final fishChip = find.byKey(const ValueKey('snippet-group-chip-鱼'));
    final deepChip = find.byKey(const ValueKey('snippet-group-chip-鱼\x00谨慎'));
    expect(fishChip, findsOneWidget);
    expect(deepChip, findsOneWidget);

    final tagsField = find.byKey(const ValueKey('snippet-tags-field'));

    // With focus initially in the label field, tapping a tree row's subgroup button must move
    // focus to the group field with the caret collapsed after '/' (not selecting all text).
    await tester.tap(find.byKey(const ValueKey('snippet-group-sub-鱼')));
    await tester.pumpAndSettle();
    final afterUnfocusedSub = tester.widget<TextField>(tagsField).controller!;
    expect(afterUnfocusedSub.text, '鱼/');
    expect(afterUnfocusedSub.selection, const TextSelection.collapsed(offset: 2));

    await tester.tap(deepChip);
    await tester.pump();
    expect(tester.widget<TextField>(tagsField).controller!.text, '鱼/谨慎');

    // Quick sublevel button on the field appends '/' for rapid nested group entry.
    await tester.tap(find.byKey(const ValueKey('snippet-group-add-level')));
    await tester.pumpAndSettle();
    final afterFieldSub = tester.widget<TextField>(tagsField).controller!;
    expect(afterFieldSub.text, '鱼/谨慎/');
    expect(afterFieldSub.selection, const TextSelection.collapsed(offset: 5));

    // Per-row subgroup button in the existing-group tree sets '<folder>/' directly
    // and leaves the caret collapsed after '/' (never selecting all text on desktop focus).
    await tester.tap(find.byKey(const ValueKey('snippet-group-sub-鱼')));
    await tester.pumpAndSettle();
    final afterSub = tester.widget<TextField>(tagsField).controller!;
    expect(afterSub.text, '鱼/');
    expect(afterSub.selection, const TextSelection.collapsed(offset: 2));

    // Clear button resets group path.
    await tester.tap(find.byKey(const ValueKey('snippet-group-clear')));
    await tester.pump();
    expect(tester.widget<TextField>(tagsField).controller!.text, isEmpty);

    await tester.enterText(find.byType(TextField).at(0), 'New deep');
    await tester.enterText(find.byType(TextField).at(1), 'echo hi');
    await tester.enterText(tagsField, '鱼/谨慎，脚本');
    await tester.pump();

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final saved = container.read(snippetsProvider).last;
    expect(saved.label, 'New deep');
    expect(saved.tags, ['鱼', '谨慎', '脚本']);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('snippetsCollapsedByDefault collapses top-level folders until expanded or searched', (tester) async {
    tester.view.physicalSize = const Size(480, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    expect(SettingKeys.snippetsCollapsedByDefault.defaultValue, isFalse);

    final container = _container(
      [
        Snippet(id: 'deep-fish', label: 'Deep fish', text: 'echo deep', tags: const ['鱼', '谨慎']),
        Snippet(id: 'top-fish', label: 'Top fish', text: 'echo top', tags: const ['鱼']),
        Snippet(id: 'loose', label: 'Loose', text: 'ls'),
      ],
      settings: const {'snippetsCollapsedByDefault': true},
    );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: _app(const SizedBox(width: 400, height: 600, child: SnippetsPanel())),
      ),
    );

    final topFolder = find.byKey(const ValueKey('snippet-folder-鱼'));
    final subFolder = find.byKey(const ValueKey('snippet-folder-鱼\x00谨慎'));
    final expandAll = find.byKey(const ValueKey('snippets-expand-collapse-all'));
    expect(topFolder, findsOneWidget);
    expect(subFolder, findsNothing);
    expect(find.text('Top fish'), findsNothing);
    expect(find.text('Deep fish'), findsNothing);
    expect(find.text('Loose'), findsOneWidget);
    expect(tester.widget<IconButton>(expandAll).tooltip, 'Expand all');

    await tester.tap(topFolder);
    await tester.pump();
    expect(subFolder, findsOneWidget);
    expect(find.text('Top fish'), findsOneWidget);
    expect(find.text('Deep fish'), findsNothing);

    await tester.tap(topFolder);
    await tester.pump();
    expect(subFolder, findsNothing);
    expect(find.text('Top fish'), findsNothing);

    await tester.enterText(find.byType(TextField).first, 'echo deep');
    await tester.pump();
    expect(subFolder, findsOneWidget);
    expect(find.text('Deep fish'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, '');
    await tester.pump();
    expect(subFolder, findsNothing);
    expect(find.text('Top fish'), findsNothing);
    expect(find.text('Deep fish'), findsNothing);

    await tester.tap(expandAll);
    await tester.pump();
    expect(subFolder, findsOneWidget);
    expect(find.text('Top fish'), findsOneWidget);
    expect(find.text('Deep fish'), findsOneWidget);
    expect(tester.widget<IconButton>(expandAll).tooltip, 'Collapse all');

    await tester.tap(expandAll);
    await tester.pump();
    expect(subFolder, findsNothing);
    expect(find.text('Top fish'), findsNothing);
    expect(find.text('Deep fish'), findsNothing);
    expect(tester.widget<IconButton>(expandAll).tooltip, 'Expand all');

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });
}
