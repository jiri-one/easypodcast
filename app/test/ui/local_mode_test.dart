import 'package:easypodcast/core/sync.dart';
import 'package:easypodcast/ui/account_pages.dart';
import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:easypodcast/ui/settings_pages.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'fixtures/demo_library.dart';
import 'fixtures/demo_sync.dart';
import 'ui_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String font;
  setUpAll(() async => font = await loadTestFonts());

  for (final locale in const [Locale('cs'), Locale('en')]) {
    testWidgets(
      'disconnect and replace confirmations fit a narrow $locale screen',
      (tester) async {
        final app = await UiHarness.open(
          tester,
          size: const Size(250, 560),
          textScale: 1.8,
          locale: locale,
        );
        final l = app.strings;
        try {
          await app.section(LibrarySection.settings);
          await app.row(l.server);
          await app.tapText(
            l.disconnectServer,
            within: find.byType(ServerPage),
          );
          expect(find.text(l.disconnectServerHelp), findsOneWidget);
          await app.dialog(l.cancel);
          expect(app.services.sync.isLocal, isFalse);
          await app.tapText(
            l.disconnectServer,
            within: find.byType(ServerPage),
          );
          await app.dialog(l.disconnect);
          expect(app.services.sync.isLocal, isTrue);
          await app.tapText(l.connectServer, within: find.byType(ServerPage));
          final form = find.byType(LoginPage);
          for (final name in ['login-name', 'login-password']) {
            final field = find.descendant(
              of: find.byKey(ValueKey(name)),
              matching: find.byType(TextField),
            );
            await app.scrollTo(field, form);
            await tester.enterText(field, 'fixture');
            await tester.pumpAndSettle();
          }
          await app.tapText(l.transferLibrary, within: form);
          expect(find.text(l.transferLibraryOff), findsOneWidget);
          final field =
              Theme.of(tester.element(form)).inputDecorationTheme.enabledBorder
                  as OutlineInputBorder;
          final frame =
              tester
                      .widget<DecoratedBox>(
                        find
                            .ancestor(
                              of: find.byType(EinkToggleRow),
                              matching: find.byType(DecoratedBox),
                            )
                            .first,
                      )
                      .decoration
                  as BoxDecoration;
          expect(frame.border, Border.fromBorderSide(field.borderSide));
          expect(frame.borderRadius, field.borderRadius);
          await app.tapText(l.signIn, within: form);
          expect(find.text(l.replaceLibraryTitle), findsOneWidget);
          await app.dialog(l.cancel);
          expect(app.services.sync.isLocal, isTrue);
          await app.tapText(l.signIn, within: form);
          await app.dialog(l.replaceLibrary);
          expect(app.services.sync.isLocal, isFalse);
          expect(find.byType(LoginPage), findsNothing);
          expect(tester.takeException(), isNull);
        } finally {
          await app.finish();
        }
      },
    );

    testWidgets('a narrow $locale first screen offers both modes and Back', (
      tester,
    ) async {
      final app = await UiHarness.open(
        tester,
        loggedIn: false,
        size: const Size(250, 560),
        textScale: 1.8,
        locale: locale,
      );
      final l = app.strings;
      try {
        expect(find.widgetWithText(EinkHeader, 'EasyPodcast'), findsOneWidget);
        expect(find.text(l.startQuestion), findsOneWidget);
        expect(
          tester
              .widget<EinkButton>(
                find.widgetWithText(EinkButton, l.withoutServer),
              )
              .primary,
          isTrue,
        );
        expect(find.text(l.withoutServerHelp), findsOneWidget);
        await app.scrollTo(
          find.text(l.connectServerHelp),
          find.byType(StartPage),
        );
        await app.tapText(l.connectServer, within: find.byType(StartPage));
        expect(find.byType(LoginPage), findsOneWidget);
        expect(find.text(l.transferLibrary), findsNothing);
        await app.back();
        expect(find.text(l.startQuestion), findsOneWidget);
        await app.tapText(l.connectServer, within: find.byType(StartPage));
        await app.tap(find.byIcon(Icons.arrow_back));
        await app.tapText(l.withoutServer);
        expect(app.services.sync.isLoggedIn, isTrue);
        expect(app.services.sync.isLocal, isTrue);
        expect(find.byType(StartPage), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await app.finish();
      }
    });

    testWidgets('local $locale settings and OPML omit server status', (
      tester,
    ) async {
      final app = await UiHarness.open(
        tester,
        loggedIn: false,
        locale: locale,
        textScale: 1.8,
      );
      final l = app.strings;
      try {
        await app.tapText(l.withoutServer);
        final status = app.services.sync.status as ValueNotifier<SyncStatus>;
        status.value = SyncStatus(
          phase: SyncPhase.offline,
          lastSuccess: DateTime.utc(2026),
          pending: 2,
          clockSkewWarning: const Duration(hours: 1),
        );
        await tester.pumpAndSettle();
        expect(find.text(l.offline), findsNothing);
        await app.section(LibrarySection.settings);
        expect(find.text(l.noServer), findsOneWidget);
        expect(find.byType(ServerStatusLine), findsNothing);
        expect(find.text(l.serverClockSkew(60)), findsNothing);
        expect(find.text(l.sendNow), findsNothing);
        await app.row(l.server);
        expect(find.text(l.noServerHelp), findsOneWidget);
        expect(find.text(l.logout), findsNothing);
        await app.tapText(l.connectServer, within: find.byType(ServerPage));
        await app.scrollTo(
          find.text(l.transferLibraryOn),
          find.byType(LoginPage),
        );
        expect(find.text(l.transferLibrary), findsOneWidget);
        await app.back();
        expect(find.byType(LoginPage), findsNothing);
        await app.back();
        final settings = find.byKey(const PageStorageKey('settings-list'));
        await app.scrollTo(find.text(l.alphabeticalPodcasts), settings);
        expect(find.text(l.liveUpdates), findsNothing);
        await app.scrollToRow(l.opml, settings);
        final page = find.byType(OpmlPage);
        await tester.enterText(find.byType(TextField), '<opml><body/></opml>');
        await app.tapText(l.opmlImport, within: page);
        await app.scrollTo(find.text(l.opmlSummary(1, 0, 0)), page);
        String? copied;
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.setData') {
            copied = call.arguments['text'] as String;
          }
          return null;
        });
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        await app.tapText(l.opmlExport, within: page);
        expect(copied, contains('<opml'));
        await app.scrollTo(find.text(l.opmlCopied), page);
        expect(tester.takeException(), isNull);
      } finally {
        await app.finish();
      }
    });
  }

  testWidgets('a failed local start shows the error and allows retry', (
    tester,
  ) async {
    final app = await UiHarness.open(tester, loggedIn: false);
    final sync = app.services.sync as DemoSyncService;
    try {
      sync.disconnectError = StateError('copy failed');
      await app.tapText(app.strings.withoutServer);
      expect(find.text(app.strings.disconnectFailed), findsOneWidget);
      expect(sync.isLoggedIn, isFalse);
      sync.disconnectError = null;
      await app.tapText(app.strings.withoutServer);
      expect(sync.isLocal, isTrue);
    } finally {
      await app.finish();
    }
  });

  testWidgets('an empty library starts where a podcast can be added', (
    tester,
  ) async {
    final library = DemoLibrary();
    for (final podcast in library.podcasts) {
      await library.unsubscribe(podcast.id);
    }
    final app = await UiHarness.open(tester, loggedIn: false, library: library);
    try {
      await app.tapText(app.strings.withoutServer);
      expect(find.text(app.strings.podcastsEmpty), findsOneWidget);
      expect(find.text(app.strings.addPodcast), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  testWidgets('Esc, Back and Cancel stop a move without leaving local mode', (
    tester,
  ) async {
    final app = await UiHarness.open(
      tester,
      loggedIn: false,
      desktopFont: font,
      size: paperlikeSize,
    );
    final l = app.strings;
    try {
      await app.tapText(l.withoutServer);
      await app.section(LibrarySection.settings);
      await app.row(l.server);
      final sync = app.services.sync as DemoSyncService;
      for (final (step, leave) in [
        app.back,
        () => app.press(LogicalKeyboardKey.escape),
        () => app.tapText(l.cancel),
      ].indexed) {
        late LibraryTransfer operation;
        sync.onTransfer = (transfer) async {
          operation = transfer;
          transfer.onProgress!(12, 48);
          transfer.onProgress!(13, 48);
          await transfer.abort.future;
        };
        await app.tapText(l.connectServer, within: find.byType(ServerPage));
        await app.login();
        expect(find.text(l.transferProgress(12, 48)), findsOneWidget);
        expect(operation.move, isTrue);
        await leave();
        expect(operation.abort.isCompleted, isTrue, reason: 'leaving $step');
        expect(find.byType(LoginPage), findsNothing);
        expect(sync.isLocal, isTrue);
      }
    } finally {
      await app.finish();
    }
  });

  testWidgets('the password eye keeps the caret and works with the keyboard', (
    tester,
  ) async {
    final app = await UiHarness.open(
      tester,
      loggedIn: false,
      size: const Size(392, 800),
    );
    final l = app.strings;
    try {
      await app.tapText(l.connectServer);
      Finder field(String name) => find.descendant(
        of: find.byKey(ValueKey('login-$name')),
        matching: find.byType(EditableText),
      );
      final input = field('password');
      EditableText password() => tester.widget<EditableText>(input);
      await tester.enterText(field('address'), 'https://podcast.example');
      await tester.enterText(field('name'), 'listener');
      await tester.enterText(input, 'fixture');
      const caret = TextSelection.collapsed(offset: 3);
      password().controller.selection = caret;
      await tester.pumpAndSettle();
      expect(password().obscureText, isTrue);
      final box = find.byKey(const ValueKey('login-password'));
      final size = tester.getSize(box);
      await app.tap(find.byTooltip(l.showPassword));
      expect(password().obscureText, isFalse);
      expect(password().controller.text, 'fixture');
      expect(password().controller.selection, caret);
      expect(password().focusNode.hasPrimaryFocus, isTrue);
      expect(tester.testTextInput.isVisible, isTrue);
      expect(tester.getSize(box), size);
      await app.tap(find.byTooltip(l.hidePassword));
      expect(password().obscureText, isTrue);
      await app.press(LogicalKeyboardKey.tab);
      await app.press(LogicalKeyboardKey.enter);
      expect(password().obscureText, isFalse);
      await app.press(LogicalKeyboardKey.space);
      expect(password().obscureText, isTrue);
      await tester.showKeyboard(input);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(app.services.sync.isLoggedIn, isTrue);
    } finally {
      await app.finish();
    }
  });

  testWidgets('Linux Esc leaves the form, including after signing out', (
    tester,
  ) async {
    final app = await UiHarness.open(
      tester,
      loggedIn: false,
      desktopFont: font,
      size: paperlikeSize,
    );
    final l = app.strings;
    try {
      await app.tapText(l.connectServer);
      await app.press(LogicalKeyboardKey.escape);
      expect(find.text(l.startQuestion), findsOneWidget);
      await app.tapText(l.connectServer);
      await app.login();
      expect(app.services.sync.isLocal, isFalse);
      await app.section(LibrarySection.settings);
      await app.row(l.server);
      await app.tapText(l.logout, within: find.byType(ServerPage));
      expect(find.byType(LoginPage), findsOneWidget);
      expect(find.text(l.startQuestion), findsNothing);
      await app.press(LogicalKeyboardKey.escape);
      expect(find.text(l.startQuestion), findsOneWidget);
    } finally {
      await app.finish();
    }
  });
}
