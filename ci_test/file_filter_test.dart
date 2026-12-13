import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/files/application/browser.dart';
import 'package:sshairy/features/files/application/file_systems.dart';
import 'package:sshairy/features/files/presentation/file_pane.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/file_system.dart';
import 'package:sshairy/l10n/app_localizations.dart';

void main() {
  testWidgets('a filter hides visible items only, and can be cleared without navigating', (tester) async {
    final dir = Directory.systemTemp.createTempSync('sshairy-filter-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final scope = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(scope.dispose);
    final browser = FileBrowser(scope.read(connectionManagerProvider))
      ..fs = localFiles
      ..status = BrowserStatus.ready
      ..path = dir.path;
    addTearDown(browser.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildTheme(Brightness.light, Accent.blue, 14, null, null),
          home: Scaffold(body: FilePane(browser: browser)),
        ),
      ),
    );
    final l = AppLocalizations.of(tester.element(find.byType(FilePane)));
    final filter = find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == l.filter);
    await tester.enterText(filter, 'pdf');
    await tester.pump();
    expect(find.text(l.emptyFolder), findsOneWidget);
    browser.setShowHidden(false);
    browser.entries = const [FileEntry('.secret.pdf', FileKind.file)];
    browser.setFilter('pdf');
    await tester.pump();
    expect(find.text(l.emptyFolder), findsOneWidget);
    browser.setShowHidden(true);
    await tester.pump();
    expect(find.text('.secret.pdf'), findsOneWidget);
    browser.setShowHidden(false);
    browser.entries = [...browser.entries, const FileEntry('report.csv', FileKind.file)];
    await tester.enterText(filter, 'CSV');
    await tester.pump();
    expect(find.text('report.csv'), findsOneWidget);
    await tester.enterText(filter, 'pdf');
    await tester.pump();
    expect(find.text(l.emptyFolder), findsNothing);
    expect(find.text(l.fileFilterNoMatches), findsOneWidget);
    await tester.tap(find.text(l.clearFileFilter));
    await tester.pump();
    expect(tester.widget<TextField>(filter).controller!.text, isEmpty);
    expect(browser.path, dir.path);
    expect(find.text('report.csv'), findsOneWidget);
    expect(find.text('.secret.pdf'), findsNothing);
    browser.loading = true;
    browser.setFilter('pdf');
    await tester.pump();
    expect(find.text(l.clearFileFilter), findsNothing);
    browser.loading = false;
    browser.listError = const FsError(FsFailure.permission);
    browser.setFilter('pdf');
    await tester.pump();
    expect(find.text(l.clearFileFilter), findsNothing);
    expect(find.text(l.emptyFolder), findsNothing);
  });
}
