import 'dart:async';

import 'package:easypodcast/core/sync.dart';
import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:easypodcast/ui/settings_pages.dart';
import 'package:easypodcast/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'fixtures/demo_sync.dart';
import 'ui_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTestFonts);

  final page = find.byType(ServerPage);
  Finder button(String label) => find.widgetWithText(EinkButton, label);

  Future<UiHarness> open(
    WidgetTester tester, {
    Locale locale = const Locale('cs'),
    bool watch = true,
  }) async {
    final app = await UiHarness.open(
      tester,
      size: palmaSize,
      textScale: palmaTextScale,
      locale: locale,
    );
    (app.services.sync as DemoSyncService).findWatch = () async => watch;
    await app.section(LibrarySection.settings);
    await app.row(app.strings.server);
    return app;
  }

  testWidgets('without a watch the two original server actions remain', (
    tester,
  ) async {
    final app = await open(tester, watch: false);
    final l = app.strings;
    try {
      expect(button(l.signInWatch), findsNothing);
      expect(find.text(l.serverChangeHelp), findsOneWidget);
      final actions = find.descendant(
        of: page,
        matching: find.byType(EinkButton),
      );
      expect(tester.widgetList<EinkButton>(actions).map((b) => b.label), [
        l.logout,
        l.disconnectServer,
      ]);
    } finally {
      await app.finish();
    }
  });

  testWidgets('a slow watch lookup cannot move the sign-out button', (
    tester,
  ) async {
    final app = await UiHarness.open(tester);
    final l = app.strings;
    final watch = Completer<bool>();
    var started = false;
    (app.services.sync as DemoSyncService).findWatch = () {
      started = true;
      return watch.future;
    };
    try {
      await app.section(LibrarySection.settings);
      expect(started, isTrue);
      await tester.tap(find.widgetWithText(EinkRow, l.server));
      await tester.pump(const Duration(milliseconds: 60));
      final original = tester.getRect(button(l.logout));
      watch.complete(true);
      await app.services.sync.syncNow();
      await tester.pumpAndSettle();
      expect(button(l.signInWatch), findsNothing);
      expect(tester.getRect(button(l.logout)), original);
      await app.back();
      await app.row(l.server);
      expect(button(l.signInWatch), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  for (final locale in const [Locale('cs'), Locale('en')]) {
    testWidgets(
      'watch sign-in locks all actions and reports success in $locale',
      (tester) async {
        final app = await open(tester, locale: locale);
        final l = app.strings;
        final reply = Completer<void>();
        (app.services.sync as DemoSyncService).onSignInWatch = () =>
            reply.future;
        try {
          final original = tester.getRect(button(l.signInWatch));
          expect(
            original.top,
            greaterThan(tester.getBottomLeft(find.text('Demo')).dy),
          );
          expect(
            original.bottom,
            lessThan(tester.getTopLeft(find.text(l.serverChangeHelp)).dy),
          );
          await app.tap(button(l.signInWatch));
          expect(tester.getRect(button(l.signingInWatch)), original);
          for (final label in [
            l.signingInWatch,
            l.logout,
            l.disconnectServer,
          ]) {
            expect(tester.widget<EinkButton>(button(label)).onPressed, isNull);
          }
          reply.complete();
          await tester.pumpAndSettle();
          expect(
            find.widgetWithText(PageMessage, l.watchSignedIn),
            findsOneWidget,
          );
          expect(find.byType(EinkError), findsNothing);
          for (final label in [l.signInWatch, l.logout, l.disconnectServer]) {
            expect(
              tester.widget<EinkButton>(button(label)).onPressed,
              isNotNull,
            );
          }
        } finally {
          await app.finish();
        }
      },
    );
  }

  testWidgets('retry replaces the watch error and then clears it', (
    tester,
  ) async {
    final app = await open(tester);
    final sync = app.services.sync as DemoSyncService;
    final l = app.strings;
    try {
      for (final (error, message) in [
        (const WatchNotNearby(), l.watchNotNearby),
        (StateError('failed'), l.watchSignInFailed),
      ]) {
        sync.onSignInWatch = () async => throw error;
        await app.tap(button(l.signInWatch));
        expect(find.widgetWithText(EinkError, message), findsOneWidget);
        expect(find.byType(EinkError), findsOneWidget);
        expect(find.text(l.watchSignedIn), findsNothing);
      }
      sync.onSignInWatch = null;
      await app.tap(button(l.signInWatch));
      expect(find.byType(EinkError), findsNothing);
      expect(find.text(l.watchSignedIn), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  for (final disconnect in [true, false]) {
    final action = disconnect ? 'disconnecting' : 'signing out';
    testWidgets('the watch button is disabled while $action', (tester) async {
      final app = await open(tester);
      final l = app.strings;
      final leaving = Completer<void>();
      (app.services.sync as DemoSyncService).leavingServer = leaving.future;
      try {
        await app.tap(button(disconnect ? l.disconnectServer : l.logout));
        if (disconnect) await app.dialog(l.disconnect);
        expect(
          tester.widget<EinkButton>(button(l.signInWatch)).onPressed,
          isNull,
        );
        leaving.complete();
        await tester.pumpAndSettle();
        expect(button(l.signInWatch), findsNothing);
      } finally {
        await app.finish();
      }
    });
  }

  testWidgets('connecting a local library reveals the watch action', (
    tester,
  ) async {
    final app = await UiHarness.open(tester, loggedIn: false);
    final l = app.strings;
    (app.services.sync as DemoSyncService).findWatch = () async => true;
    try {
      await app.tapText(l.withoutServer);
      await app.section(LibrarySection.settings);
      await app.row(l.server);
      expect(button(l.signInWatch), findsNothing);
      await app.tapText(l.connectServer, within: page);
      await app.login();
      expect(button(l.signInWatch), findsOneWidget);
    } finally {
      await app.finish();
    }
  });
}
