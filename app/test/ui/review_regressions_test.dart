import 'dart:async';
import 'dart:math' as math;

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/core/services.dart';
import 'package:easypodcast/core/sync.dart';
import 'package:easypodcast/ui/account_pages.dart';
import 'package:easypodcast/ui/app_root.dart';
import 'package:easypodcast/ui/desktop_views.dart';
import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/episode_page.dart';
import 'package:easypodcast/ui/episode_text.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:easypodcast/ui/feed_refresh.dart';
import 'package:easypodcast/ui/settings_pages.dart';
import 'package:easypodcast/ui/theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'fixtures/demo_api.dart';
import 'fixtures/demo_library.dart';
import 'fixtures/demo_sync.dart';
import 'ui_test_support.dart';

const _settings = PageStorageKey('settings-list');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String font;
  setUpAll(() async => font = await loadTestFonts());

  testWidgets(
    'sync problems survive retries and Settings can send pending changes',
    (tester) async {
      final app = await _phone(tester);
      final l = app.strings;
      final status = app.services.sync.status as ValueNotifier<SyncStatus>;
      final lastSync = DateTime.now();
      try {
        void setPhase(SyncPhase phase, {bool syncing = false}) {
          status.value = SyncStatus(
            phase: phase,
            syncing: syncing,
            lastSuccess: lastSync,
            pending: 2,
          );
        }

        final row = find.widgetWithText(EinkRow, app.episode(101));
        setPhase(SyncPhase.offline);
        await tester.pumpAndSettle();
        final position = tester.getTopLeft(row);
        expect(find.text(l.offline), findsOneWidget);
        setPhase(status.value.phase, syncing: true);
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(row), position);
        expect(find.text(l.offline), findsOneWidget);

        await app.section(LibrarySection.settings);
        final pending = find.text(
          l.pendingChanges(2) + metadataSeparator + l.sendNow,
        );
        expect(pending, findsOneWidget);
        expect(
          find.ancestor(of: pending, matching: find.byType(UnderlinedText)),
          paints..rect(),
        );
        expect(find.text(l.offline), findsOneWidget);
        setPhase(SyncPhase.error);
        await tester.pumpAndSettle();
        final problem = find.widgetWithText(EinkError, l.syncError);
        final bounds = tester.getRect(problem);
        setPhase(status.value.phase, syncing: true);
        await tester.pumpAndSettle();
        expect(tester.getRect(problem), bounds);

        await app.tap(pending);
        expect(status.value.pending, 0);
        expect(pending, findsNothing);
        expect(
          find.text(l.serverLastSync(clockText(l, status.value.lastSuccess!))),
          findsOneWidget,
        );
        expect(problem, findsNothing);

        await app.scrollToRow(l.keepQueueDownloaded, find.byKey(_settings));
        expect(app.services.settings.keepQueueDownloaded, isTrue);
        expect(tester.takeException(), isNull);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('the first sync reports loading on each empty list', (
    tester,
  ) async {
    final app = await _phone(tester, library: _EmptyLibrary());
    final status = app.services.sync.status as ValueNotifier<SyncStatus>;
    final l = app.strings;
    try {
      status.value = const SyncStatus(phase: SyncPhase.idle, syncing: true);
      await tester.pumpAndSettle();
      expect(find.text(l.syncLoading), findsOneWidget);
      expect(find.text(l.inProgressEmpty), findsNothing);
      for (final section in [
        LibrarySection.queue,
        LibrarySection.newEpisodes,
        LibrarySection.downloads,
        LibrarySection.podcasts,
      ]) {
        await app.section(section);
        expect(find.text(l.syncLoading), findsOneWidget, reason: section.name);
      }
      status.value = SyncStatus(
        phase: SyncPhase.idle,
        lastSuccess: DateTime.now(),
      );
      await tester.pumpAndSettle();
      expect(find.text(l.podcastsEmpty), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'manual refresh follows progress across headers and resumes polling',
    (tester) async {
      final library = _StaleFeedLibrary();
      final api = _ProgressApi(library);
      final sync = _RefreshSync(api, library);
      final app = await _phone(
        tester,
        library: library,
        configure: _withApi(api, sync: sync),
      );
      final l = app.strings;
      final header = find.byType(EinkHeader);
      Future<void> poll() async {
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
      }

      try {
        await app.section(LibrarySection.newEpisodes);
        final refreshFocus = Focus.of(
          tester.element(find.byIcon(Icons.refresh)),
        )..requestFocus();
        await app.tap(find.byTooltip(l.refresh));
        expect(find.text(l.refreshing), findsOneWidget);
        expect(tester.widget<EinkHeader>(header).progress, isNull);
        final ring = find.byType(ProgressRing);
        expect(tester.widget<ProgressRing>(ring).progress, 0);
        expect(find.byIcon(Icons.refresh), findsNothing);
        await app.tap(find.byTooltip(l.refresh));
        await _pull(tester);
        expect(library.refreshes, 1);

        api.status = (running: true, done: 1, total: 3);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await poll();
        expect(api.polls, 0);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(find.text(l.refreshProgress(1, 3)), findsOneWidget);
        expect(tester.widget<EinkHeader>(header).progress, 1 / 3);
        expect(tester.widget<ProgressRing>(ring).progress, 1 / 3);
        expect(
          ring,
          paints..arc(startAngle: -math.pi / 2, sweepAngle: 2 * math.pi / 3),
        );
        expect(refreshFocus.hasPrimaryFocus, isTrue);
        final unchangedHeader = tester.widget<EinkHeader>(header);
        await poll();
        expect(api.polls, 2);
        expect(tester.widget<EinkHeader>(header), same(unchangedHeader));
        expect(sync.pulls, 0);

        await app.section(LibrarySection.podcasts);
        await app.scrollToRow(
          library.podcast(7)!.title,
          find.byType(PodcastList),
        );
        expect(find.text(l.refreshProgress(1, 3)), findsOneWidget);
        expect(tester.widget<ProgressRing>(ring).progress, 1 / 3);
        library.finishRefresh();
        api.status = (running: false, done: 0, total: 0);
        await poll();
        expect(sync.pulls, 1);
        final updated = library.podcast(7)!.lastSuccessAt!;
        expect(find.text(l.loadedAt(clockText(l, updated))), findsOneWidget);
        expect(tester.widget<EinkHeader>(header).progress, isNull);
        expect(ring, findsNothing);
        expect(find.byIcon(Icons.refresh), findsOneWidget);

        await app.back();
        await app.section(LibrarySection.newEpisodes);
        await app.tap(find.byTooltip(l.refresh));
        api.failStatus = true;
        await poll();
        expect(find.text(l.refreshFailed), findsOneWidget);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('legacy refresh syncs once without polling', (tester) async {
    final library = _StaleFeedLibrary();
    final api = DemoApiClient(library);
    final sync = _RefreshSync(api, library);
    final app = await _phone(
      tester,
      library: library,
      configure: _withApi(api, sync: sync),
    );
    final refresh = FeedRefresh(app.services);
    try {
      final before = sync.pulls;
      await refresh.request();
      expect(refresh.runningFor(null), isFalse);
      expect(refresh.failedFor(null), isFalse);
      expect(library.refreshes, 1);
      expect(sync.pulls, before + 1);
    } finally {
      refresh.dispose();
      await app.finish();
    }
  });

  for (final section in [LibrarySection.newEpisodes, LibrarySection.podcasts]) {
    testWidgets('${section.name} refreshes once when a long pull is released', (
      tester,
    ) async {
      final library = _NoNewEpisodesLibrary();
      final api = _RefreshApi(library);
      final sync = _RefreshSync(api, library);
      final app = await _phone(
        tester,
        library: library,
        configure: _withApi(api, sync: sync),
      );
      final l = app.strings;
      try {
        final isPodcast = section == LibrarySection.podcasts;
        await app.section(section);
        if (isPodcast) {
          await app.scrollToRow(
            library.podcast(1)!.title,
            find.byType(PodcastList),
          );
        } else {
          expect(find.text(l.newEmpty), findsOneWidget);
        }
        expect(find.byTooltip(l.refresh), findsOneWidget);
        final list = find.byType(EpisodeList);
        await tester.drag(list, const Offset(0, 80));
        await tester.pump();
        // An e-ink screen can redraw for a frame that changes nothing.
        expect(tester.binding.hasScheduledFrame, isFalse);
        expect(library.refreshes, 0);
        expect(api.podcastRequests, isEmpty);

        final gesture = await tester.startGesture(tester.getCenter(list));
        await gesture.moveBy(const Offset(0, 25));
        await tester.pump();
        await gesture.moveBy(const Offset(0, 70));
        expect(tester.binding.hasScheduledFrame, isFalse);
        // A finger rarely moves straight: the small step back must not cancel.
        for (final distance in [-2.0, 70.0]) {
          await gesture.moveBy(Offset(0, distance));
        }
        await tester.pump();
        expect(library.refreshes, 0);
        expect(api.podcastRequests, isEmpty);
        expect(sync.pulls, 0);
        await gesture.up();
        await tester.pumpAndSettle();
        expect(library.refreshes, isPodcast ? 0 : 1);
        expect(api.podcastRequests, isPodcast ? [1] : isEmpty);
        expect(api.polls, 0);
        expect(sync.pulls, 1);
        expect(find.widgetWithText(EinkHeader, l.refreshing), findsNothing);
        expect(find.text(l.refreshPodcastFailed), findsNothing);

        if (!isPodcast) {
          library.finishRefresh();
          await tester.pumpAndSettle();
        }
        final updated = library.podcast(1)!.lastSuccessAt!;
        expect(
          find.widgetWithText(EinkHeader, l.loadedAt(clockText(l, updated))),
          findsOneWidget,
        );
      } finally {
        await app.finish();
      }
    });
  }

  testWidgets(
    'podcast refreshes can overlap each other and the all-feed pass',
    (tester) async {
      final library = _StaleFeedLibrary()..finishRefresh();
      final first = Completer<void>();
      final second = Completer<void>();
      final api = _ProgressApi(library)
        ..beforePodcastRefresh = (id) => (id == 1 ? first : second).future;
      final sync = _RefreshSync(api, library);
      final app = await _phone(
        tester,
        library: library,
        configure: _withApi(api, sync: sync),
      );
      final l = app.strings;
      final header = find.byType(EinkHeader);
      final ring = find.byType(ProgressRing);
      final refresh = find.byTooltip(l.refresh);
      final loaded = find.text(
        l.loadedAt(clockText(l, library.podcast(1)!.lastSuccessAt!)),
      );

      void expectRefreshing() {
        expect(find.text(l.refreshing), findsOneWidget);
        expect(tester.widget<ProgressRing>(ring).progress, 0);
        expect(tester.widget<EinkHeader>(header).progress, isNull);
      }

      try {
        await app.section(LibrarySection.podcasts);
        await _openPodcast(app, 1);
        expect(loaded, findsOneWidget);
        await _pull(tester);
        expectRefreshing();
        expect(loaded, findsNothing);
        await _pull(tester);
        await app.tap(refresh);
        expect(api.podcastRequests, [1]);
        expect(library.refreshes, 0);

        await app.back();
        await _openPodcast(app, 2);
        expect(loaded, findsOneWidget);
        expect(find.byIcon(Icons.refresh), findsOneWidget);
        await app.tap(refresh);
        expectRefreshing();
        expect(api.podcastRequests, [1, 2]);
        expect(library.refreshes, 0);
        expect(api.polls, 0);
        expect(sync.pulls, 0);

        await app.back();
        await app.section(LibrarySection.newEpisodes);
        expect(loaded, findsOneWidget);
        expect(find.byIcon(Icons.refresh), findsOneWidget);
        await app.tap(refresh);
        expect(library.refreshes, 1);
        api.status = (running: true, done: 1, total: 3);
        await tester.pump(const Duration(seconds: 2));
        await app.section(LibrarySection.podcasts);
        await _openPodcast(app, 3);
        expect(find.text(l.refreshProgress(1, 3)), findsOneWidget);
        expect(tester.widget<EinkHeader>(header).progress, 1 / 3);
        await _pull(tester);
        expect(api.podcastRequests, [1, 2]);

        first.complete();
        await tester.pumpAndSettle();
        expect(sync.pulls, 1);
        expect(find.text(l.refreshProgress(1, 3)), findsOneWidget);

        api.status = (running: false, done: 0, total: 0);
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        expect(sync.pulls, 2);
        expect(api.polls, 2);
        await app.back();
        await _openPodcast(app, 2);
        expectRefreshing();
        second.complete();
        await tester.pumpAndSettle();
        expect(sync.pulls, 3);
        expect(find.text(l.refreshing), findsNothing);
        expect(ring, findsNothing);
        expect(find.byIcon(Icons.refresh), findsOneWidget);
        expect(
          find.text(
            l.loadedAt(clockText(l, library.podcast(2)!.lastSuccessAt!)),
          ),
          findsOneWidget,
        );
        expect(api.podcastRequests, [1, 2]);
        expect(library.refreshes, 1);
        expect(api.polls, 2);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets(
    'podcast refresh errors follow their page and clear when covered',
    (tester) async {
      final library = _StaleFeedLibrary();
      final api = _ProgressApi(library)
        ..beforePodcastRefresh = (_) async =>
            throw ApiException(504, 'timeout');
      final sync = _RefreshSync(api, library);
      final app = await _phone(
        tester,
        library: library,
        configure: _withApi(api, sync: sync),
      );
      final l = app.strings;
      final refresh = find.byTooltip(l.refresh);
      final error = find.widgetWithText(EinkError, l.refreshPodcastFailed);

      try {
        await app.section(LibrarySection.podcasts);
        await _openPodcast(app, 1);
        await app.tap(refresh);
        expect(error, findsOneWidget);
        await app.back();
        await _openPodcast(app, 2);
        expect(error, findsNothing);
        await app.tap(refresh);
        expect(error, findsOneWidget);
        expect(sync.pulls, 0);
        expect(library.refreshes, 0);
        expect(api.polls, 0);

        await app.back();
        await _openPodcast(app, 1);
        expect(error, findsOneWidget);
        final retry = Completer<void>();
        api.beforePodcastRefresh = (_) => retry.future;
        await app.tap(refresh);
        expect(error, findsNothing);
        await app.back();
        await _openPodcast(app, 2);
        expect(error, findsOneWidget);

        await app.back();
        await app.section(LibrarySection.newEpisodes);
        expect(error, findsNothing);
        expect(find.widgetWithText(EinkError, l.refreshFailed), findsNothing);
        await app.tap(refresh);
        await app.section(LibrarySection.podcasts);
        await _openPodcast(app, 2);
        expect(error, findsNothing);
        retry.complete();
        await tester.pumpAndSettle();
        expect(sync.pulls, 1);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('a podcast refresh waits for resume and notifies twice', (
    tester,
  ) async {
    final library = _StaleFeedLibrary();
    final reply = Completer<void>();
    final api = _RefreshApi(library)
      ..beforePodcastRefresh = (_) => reply.future;
    final sync = _RefreshSync(api, library);
    final app = await _phone(
      tester,
      library: library,
      configure: _withApi(api, sync: sync),
    );
    final refresh = FeedRefresh(app.services);
    var notifications = 0;
    refresh.addListener(() => notifications++);
    try {
      final pending = refresh.request(podcastId: 1);
      expect(refresh.runningFor(1), isTrue);
      expect(refresh.runningFor(null), isFalse);
      expect(notifications, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      reply.complete();
      await tester.pump(const Duration(seconds: 4));
      expect(sync.pulls, 0);
      expect(notifications, 1);
      expect(refresh.runningFor(1), isTrue);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pending;
      expect(sync.pulls, 1);
      expect(notifications, 2);
      expect(refresh.runningFor(1), isFalse);
      expect(api.podcastRequests, [1]);
      expect(api.polls, 0);
    } finally {
      refresh.dispose();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await app.finish();
    }
  });

  for (final logout in [false, true]) {
    testWidgets('${logout ? 'logout' : 'dispose'} ends both refreshes', (
      tester,
    ) async {
      final library = _StaleFeedLibrary();
      final reply = Completer<void>();
      final api = _ProgressApi(library)
        ..beforePodcastRefresh = (_) => reply.future;
      final sync = _RefreshSync(api, library);
      final app = await _phone(
        tester,
        library: library,
        configure: _withApi(api, sync: sync),
      );
      final l = app.strings;
      var disposed = false;
      try {
        await app.section(LibrarySection.podcasts);
        await _openPodcast(app, 1);
        await app.tap(find.byTooltip(l.refresh));
        await app.back();
        await app.section(LibrarySection.newEpisodes);
        await app.tap(find.byTooltip(l.refresh));
        expect(api.podcastRequests, [1]);
        expect(library.refreshes, 1);
        expect(find.text(l.refreshing), findsOneWidget);

        if (logout) {
          await sync.logout();
          await tester.pumpAndSettle();
          expect(find.byType(LoginPage), findsOneWidget);
          await app.login();
          expect(find.byType(LoginPage), findsNothing);
        } else {
          await app.finish();
          disposed = true;
        }
        reply.complete();
        await tester.pump(const Duration(seconds: 4));
        await tester.pumpAndSettle();
        expect(sync.pulls, 0);
        expect(api.polls, 0);
        expect(tester.takeException(), isNull);
      } finally {
        if (!disposed) await app.finish();
      }
    });
  }

  for (final phase in [SyncPhase.error, SyncPhase.offline]) {
    testWidgets('a podcast refresh reports ${phase.name} after sync', (
      tester,
    ) async {
      final library = _StaleFeedLibrary();
      final api = _RefreshApi(library);
      final sync = _RefreshSync(api, library);
      sync.afterPull = () {
        (sync.status as ValueNotifier<SyncStatus>).value = SyncStatus(
          phase: phase,
        );
      };
      final app = await _phone(
        tester,
        library: library,
        configure: _withApi(api, sync: sync),
      );
      final l = app.strings;
      try {
        await app.section(LibrarySection.podcasts);
        await _openPodcast(app, 1);
        await app.tap(find.byTooltip(l.refresh));
        expect(
          find.widgetWithText(EinkError, l.refreshPodcastFailed),
          findsOneWidget,
        );
        expect(sync.pulls, 1);
      } finally {
        await app.finish();
      }
    });
  }

  testWidgets('a stored feed error after a podcast refresh is feed status', (
    tester,
  ) async {
    final library = _UnavailableFeedLibrary();
    final api = _RefreshApi(library);
    final sync = _RefreshSync(api, library);
    final app = await _phone(
      tester,
      library: library,
      configure: _withApi(api, sync: sync),
    );
    final l = app.strings;
    try {
      await app.section(LibrarySection.podcasts);
      await _openPodcast(app, 7);
      await app.tap(find.byTooltip(l.refresh));
      expect(api.podcastRequests, [7]);
      expect(sync.pulls, 1);
      expect(
        find.widgetWithText(
          FeedStatusText,
          '${l.feedUnavailable} ${library.podcast(7)!.lastError}',
        ),
        findsOneWidget,
      );
      expect(find.text(l.refreshPodcastFailed), findsNothing);
    } finally {
      await app.finish();
    }
  });

  testWidgets('Linux headers can refresh and show a failed request', (
    tester,
  ) async {
    final library = _StaleFeedLibrary()..failRefresh = true;
    final reply = Completer<void>();
    final api = _RefreshApi(library)
      ..beforePodcastRefresh = (_) async {
        await reply.future;
        throw ApiException(504, 'timeout');
      };
    final app = await UiHarness.open(
      tester,
      size: dasungSize,
      desktopFont: font,
      library: library,
      configure: _withApi(api),
    );
    final l = app.strings;
    final header = find.byType(DesktopHeader);
    try {
      final refreshAll = find.byTooltip(withKeys(l.refreshAll, 'F5'));
      expect(tester.getSize(refreshAll).shortestSide, greaterThanOrEqualTo(48));
      await tester.tap(refreshAll, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(library.refreshes, 1);
      expect(
        find.descendant(of: header, matching: find.text(l.refreshFailedShort)),
        findsOneWidget,
      );
      // The widest status fits beside whole tabs on the Dasung and shortens
      // in the narrowest wide window.
      final tabs = find.descendant(
        of: header,
        matching: find.byType(Scrollable),
      );
      final failed = tester.renderObject<RenderParagraph>(
        find.descendant(of: header, matching: find.text(l.refreshFailedShort)),
      );
      expect(tester.state<ScrollableState>(tabs).position.maxScrollExtent, 0);
      expect(failed.didExceedMaxLines, isFalse);
      tester.view.physicalSize = const Size(1160, 868);
      await tester.pump();
      expect(tester.state<ScrollableState>(tabs).position.maxScrollExtent, 0);
      expect(failed.didExceedMaxLines, isTrue);
      tester.view.physicalSize = dasungSize;
      await tester.pump();
      await app.section(LibrarySection.newEpisodes);
      expect(find.widgetWithText(EinkError, l.refreshFailed), findsOneWidget);

      await app.section(LibrarySection.podcasts);
      await app.scrollToRow(
        library.podcast(1)!.title,
        find.byType(PodcastList),
      );
      await app.press(LogicalKeyboardKey.f5);
      expect(library.refreshes, 2);
      library.failRefresh = false;
      await app.press(LogicalKeyboardKey.keyR, control: true);
      expect(library.refreshes, 3);
      expect(api.podcastRequests, isEmpty);
      expect(find.widgetWithText(EinkError, l.refreshFailed), findsNothing);
      final refresh = find.descendant(
        of: find.byType(EinkHeader),
        matching: find.byTooltip(l.refresh),
      );
      String? windowStatus() =>
          (tester.widget<DesktopHeader>(header).status as Text?)?.data;
      final loaded = windowStatus();
      expect(loaded, isNotNull);
      await tester.tap(refresh, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      final ring = find.byType(ProgressRing);
      expect(
        find.descendant(of: find.byType(EinkHeader), matching: ring),
        findsOneWidget,
      );
      expect(find.descendant(of: header, matching: ring), findsNothing);
      expect(windowStatus(), loaded);
      reply.complete();
      await tester.pumpAndSettle();
      expect(windowStatus(), loaded);
      expect(library.refreshes, 3);
      expect(api.podcastRequests, [1]);
      expect(api.polls, 0);
      expect(
        find.widgetWithText(EinkError, l.refreshPodcastFailed),
        findsOneWidget,
      );
    } finally {
      await app.finish();
    }
  });

  for (final (size, textScale) in const [
    (Size(392, 785), 1.8),
    (palmaSize, palmaTextScale),
  ]) {
    testWidgets(
      'refresh progress keeps both headers the same height at ${size.width} dp',
      (tester) async {
        final library = _StaleFeedLibrary()..finishRefresh();
        final api = _ProgressApi(library)
          ..status = (running: true, done: 123, total: 456);
        final app = await UiHarness.open(
          tester,
          size: size,
          textScale: textScale,
          // Only the longer English text needs the one-line subtitle.
          locale: const Locale('en'),
          library: library,
          configure: _withApi(api),
        );
        final l = app.strings;
        final header = find.byType(EinkHeader);
        Future<double> height() async {
          await tester.pumpAndSettle();
          return tester.getSize(header).height;
        }

        try {
          await app.section(LibrarySection.newEpisodes);
          final newHeight = await height();
          await app.section(LibrarySection.podcasts);
          await app.scrollToRow(
            library.podcast(7)!.title,
            find.byType(PodcastList),
          );
          final podcastHeight = await height();
          await app.back();
          await app.section(LibrarySection.newEpisodes);
          await app.tap(find.byTooltip(l.refresh));
          await tester.pump(const Duration(seconds: 2));
          expect(await height(), newHeight);
          expect(find.text(l.refreshProgress(123, 456)), findsOneWidget);
          await app.section(LibrarySection.podcasts);
          await app.scrollToRow(
            library.podcast(7)!.title,
            find.byType(PodcastList),
          );
          expect(await height(), podcastHeight);
          expect(find.text(l.refreshProgress(123, 456)), findsOneWidget);
          final bar = find.descendant(
            of: header,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is FractionallySizedBox &&
                  widget.widthFactor == 123 / 456,
            ),
          );
          expect(tester.getSize(bar).height, 4);
          expect(
            tester.getSize(find.byType(ProgressRing)).height,
            closeTo(24 * textScale, 0.01),
          );
          expect(tester.takeException(), isNull);
        } finally {
          await app.finish();
        }
      },
    );

    for (final locale in const [Locale('cs'), Locale('en')]) {
      testWidgets(
        'podcast refresh error fits at ${size.width} dp in ${locale.languageCode}',
        (tester) async {
          final library = _StaleFeedLibrary();
          final api = _RefreshApi(library)
            ..beforePodcastRefresh = (_) async =>
                throw ApiException(504, 'timeout');
          final app = await UiHarness.open(
            tester,
            size: size,
            textScale: textScale,
            locale: locale,
            library: library,
            configure: _withApi(api),
          );
          final l = app.strings;
          try {
            await app.section(LibrarySection.podcasts);
            await _openPodcast(app, 1);
            await app.tap(find.byTooltip(l.refresh));
            final message = tester.renderObject<RenderParagraph>(
              find.text(l.refreshPodcastFailed).hitTestable(),
            );
            expect(message.didExceedMaxLines, isFalse);
            expect(tester.takeException(), isNull);
          } finally {
            await app.finish();
          }
        },
      );
    }

    testWidgets('header buttons grow with the text at ${size.width} dp', (
      tester,
    ) async {
      final app = await UiHarness.open(
        tester,
        size: size,
        textScale: textScale,
      );
      final l = app.strings;
      try {
        await app.section(LibrarySection.podcasts);
        await app.scrollToRow(
          app.services.library.podcast(1)!.title,
          find.byType(PodcastList),
        );
        for (final label in [l.refresh, l.aboutPodcast]) {
          final button = find.byTooltip(label);
          final icon = find.descendant(of: button, matching: find.byType(Icon));
          expect(tester.getSize(icon).height, closeTo(24 * textScale, 0.01));
          expect(tester.getSize(button).shortestSide, greaterThanOrEqualTo(48));
        }
      } finally {
        await app.finish();
      }
    });
  }

  testWidgets(
    'open episode notes reload after a podcast update and a same-version reset',
    (tester) async {
      final library = _UpdatedNotesLibrary();
      final app = await _phone(tester, library: library);
      Finder notes(String text) => find.text(text, findRichText: true);
      try {
        await app.openEpisode(101);
        final page = tester.state(find.byType(EpisodePage));
        expect(notes('Original notes'), findsOneWidget);

        library.update('2', 'Revised notes');
        await tester.pumpAndSettle();
        expect(notes('Revised notes'), findsOneWidget);
        expect(notes('Original notes'), findsNothing);

        library.update(null, '');
        library.update('2', 'Restored notes');
        await tester.pumpAndSettle();
        expect(tester.state(find.byType(EpisodePage)), same(page));
        expect(notes('Restored notes'), findsOneWidget);
        expect(notes('Revised notes'), findsNothing);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('an episode page shows the year only for other years', (
    tester,
  ) async {
    final year = DateTime.now().year;
    final app = await UiHarness.open(
      tester,
      size: palmaSize,
      textScale: palmaTextScale,
      library: DemoLibrary.withContent((
        podcasts: const {
          1: Podcast(id: 1, feedUrl: 'https://1.example', title: 'Noční vlak'),
        },
        episodes: {
          for (final (id, date) in [
            (1, DateTime(year)),
            (2, DateTime(year - 1, 12, 31, 23, 59)),
          ])
            id: Episode(
              id: id,
              podcastId: 1,
              title: 'Díl $id',
              enclosureUrl: 'https://1.example/$id.mp3',
              publishedAt: date.toUtc(),
            ),
        },
        states: {},
        queue: QueueState(episodeIds: const [], updatedAt: DateTime.now()),
      )),
    );
    try {
      await app.section(LibrarySection.podcasts);
      await app.row('Noční vlak');
      for (final (id, date) in [(1, '1. 1.'), (2, '31. 12. ${year - 1}')]) {
        await app.openEpisode(id);
        expect(find.text(app.strings.published(date)), findsOneWidget);
        await app.back();
      }
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'Back restores the podcast scroll position and long headings wrap',
    (tester) async {
      final library = _LongPodcastLibrary();
      final app = await _phone(tester, library: library);
      try {
        await app.section(LibrarySection.podcasts);
        await app.scrollToRow(
          _LongPodcastLibrary.title,
          find.byType(PodcastList),
        );
        final header = find.widgetWithText(
          EinkHeader,
          _LongPodcastLibrary.title,
        );
        expect(tester.getSize(header).height, greaterThan(52));
        final label = find.descendant(
          of: header,
          matching: find.text(_LongPodcastLibrary.title),
        );
        expect(
          tester.widget<Text>(label).style!.fontSize,
          greaterThanOrEqualTo(rowTitleStyle.fontSize!),
        );
        expect(
          find.descendant(of: header, matching: find.byType(FittedBox)),
          findsNothing,
        );

        final view = find.byType(EpisodeList);
        final scroll = find.descendant(
          of: view,
          matching: find.byType(Scrollable),
        );
        final state = tester.state<ScrollableState>(scroll);
        final rows = find.descendant(of: view, matching: find.byType(EinkRow));
        expect(rows.evaluate().length, lessThan(25));
        for (var i = 0; i < 10; i++) {
          await tester.drag(view, const Offset(0, -420));
          await tester.pumpAndSettle();
        }
        final offset = state.position.pixels;
        expect(offset, greaterThan(3000));
        final visible = rows.hitTestable().last;
        await tester.tap(visible);
        await tester.pumpAndSettle();
        expect(find.byType(EpisodePage), findsOneWidget);
        await app.back();
        final restored = tester.state<ScrollableState>(scroll);
        expect(restored, isNot(same(state)));
        expect(restored.position.pixels, offset);
        expect(rows.evaluate().length, lessThan(25));
        expect(tester.takeException(), isNull);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets(
    'New lists the past 30 days and links the reader back to the catalogue',
    (tester) async {
      final app = await _phone(tester);
      final l = app.strings;
      final old = app.episode(118);
      final recent = app.episode(201);
      try {
        await app.section(LibrarySection.newEpisodes);
        expect(find.text(recent), findsOneWidget);
        final view = find.byType(EpisodeList);
        await tester.scrollUntilVisible(
          find.text(l.olderEpisodesInPodcasts),
          450,
          scrollable: find.descendant(
            of: view,
            matching: find.byType(Scrollable),
          ),
        );
        expect(
          find.text(l.olderEpisodesInPodcasts).hitTestable(),
          findsOneWidget,
        );
        expect(find.text(old), findsNothing);
        final episodes = tester.widget<EpisodeList>(view).episodes;
        final cutoff = DateTime.now().subtract(const Duration(days: 30));
        expect(episodes, isNotEmpty);
        expect(
          episodes.every((episode) => !episode.publishedAt!.isBefore(cutoff)),
          isTrue,
        );

        await app.section(LibrarySection.podcasts);
        await app.scrollToRow(
          app.services.library.podcast(1)!.title,
          find.byType(PodcastList),
        );
        await app.scrollToRow(old, find.byType(EpisodeList));
        expect(find.byType(EpisodePage), findsOneWidget);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets(
    'unsubscribe requires confirmation and the same button restores the subscription',
    (tester) async {
      final library = _StaleFeedLibrary();
      final app = await _phone(tester, library: library);
      final l = app.strings;
      try {
        await app.section(LibrarySection.podcasts);
        await app.scrollToRow(
          library.podcast(1)!.title,
          find.byType(PodcastList),
        );
        await app.tap(find.byTooltip(l.aboutPodcast));
        expect(find.byType(AboutPodcastPage), findsOneWidget);
        await app.tapText(l.unsubscribe);
        expect(library.podcast(1)!.subscribed, isTrue);
        await app.dialog(l.cancel);
        expect(library.podcast(1)!.subscribed, isTrue);

        await tester.pump(const Duration(milliseconds: 601));
        await app.tapText(l.unsubscribe);
        await app.dialog(l.unsubscribe);
        expect(library.podcast(1)!.subscribed, isFalse);
        expect(find.text(l.resubscribe), findsOneWidget);
        expect(find.text(l.showInNewEpisodes), findsNothing);
        await app.back();
        expect(find.byTooltip(l.refresh), findsNothing);
        await tester.drag(find.byType(EpisodeList), const Offset(0, 400));
        await tester.pumpAndSettle();
        expect(library.refreshes, 0);
        await app.tap(find.byTooltip(l.aboutPodcast));
        await tester.pump(const Duration(milliseconds: 601));
        await app.tapText(l.resubscribe);
        expect(library.podcast(1)!.subscribed, isTrue);
        expect(find.text(l.unsubscribe), findsOneWidget);
        final toggle = find.widgetWithText(EinkRow, l.showInNewEpisodes);
        await app.scrollTo(toggle, find.byType(AboutPodcastPage));
        await tester.pumpAndSettle();
        expect(toggle.hitTestable(), findsOneWidget);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('OPML import shows failure reasons with credentials removed', (
    tester,
  ) async {
    final app = await _phone(
      tester,
      configure: (demo) {
        (demo.sync as DemoSyncService).api = _FailedOpmlApi(
          demo.library as DemoLibrary,
        );
        return demo;
      },
    );
    final l = app.strings;
    try {
      await app.section(LibrarySection.settings);
      await app.scrollToRow(l.opml, find.byKey(_settings));
      await tester.enterText(find.byType(TextField), '<opml><body/></opml>');
      await app.tapText(l.opmlImport);
      final reason = find.text('HTTP 401 for https://feed.example/rss');
      await app.scrollTo(reason, find.byType(OpmlPage));
      expect(reason, findsOneWidget);
      expect(find.text('https://feed.example/rss'), findsOneWidget);
      expect(find.textContaining('test-user'), findsNothing);
      expect(find.textContaining('test-pass'), findsNothing);
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'a new login keeps the last address even after the page is rebuilt',
    (tester) async {
      final app = await UiHarness.open(tester, loggedIn: false);
      final server = find.descendant(
        of: find.byKey(const ValueKey('login-address')),
        matching: find.byType(TextField),
      );
      const address = 'https://my-podcast.example';
      try {
        await app.tapText(app.strings.connectServer);
        expect(tester.widget<TextField>(server).controller!.text, isEmpty);
        await tester.enterText(server, address);
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(EasyPodcastApp(services: app.services));
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(server).controller!.text, address);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('Escape dismisses a named dialog on Linux', (tester) async {
    final semantics = tester.ensureSemantics();
    final app = await UiHarness.open(
      tester,
      size: dasungSize,
      desktopFont: font,
    );
    final l = app.strings;
    try {
      app.services.settings.showSpeedAndSleep = true;
      await app.section(LibrarySection.settings);
      await app.tapText(l.desktopSpeed(speedText(l, 1)));
      final route = find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.properties.scopesRoute == true &&
            widget.properties.namesRoute == true &&
            widget.properties.label == l.speed,
      );
      expect(route, findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(EinkDialogPanel), findsNothing);
      expect(find.byKey(_settings), findsOneWidget);
    } finally {
      semantics.dispose();
      await app.finish();
    }
  });

  testWidgets(
    'long durations use hours and a stale short duration falls back to elapsed time',
    (tester) async {
      final app = await _phone(tester);
      final l = app.strings;
      try {
        expect(
          playbackTime(
            l,
            const Duration(minutes: 31),
            const Duration(minutes: 95),
            showTotal: true,
          ),
          'zbývá 1\u00a0h 4\u00a0min z 1\u00a0h 35\u00a0min',
        );
        expect(
          playbackTime(
            l,
            const Duration(minutes: 47),
            const Duration(minutes: 40),
          ),
          'přehráno 47\u00a0min',
        );
        final weekday = dayGroup(
          l,
          DateTime.now().subtract(const Duration(days: 3)),
        );
        expect(weekday[0], weekday[0].toUpperCase());
        expect(l.storageUsed('119 MB'), 'Staženo 119 MB');
        expect(l.loggingOut, 'Odhlašuji…');
        final tooltip = einkTheme().tooltipTheme;
        expect((tooltip.decoration! as BoxDecoration).color, Colors.black);
        expect(tooltip.textStyle!.color, Colors.white);
      } finally {
        await app.finish();
      }
    },
  );
}

Future<UiHarness> _phone(
  WidgetTester tester, {
  DemoLibrary? library,
  AppServices Function(AppServices)? configure,
}) => UiHarness.open(tester, library: library, configure: configure);

Future<void> _openPodcast(UiHarness app, int id) => app.scrollToRow(
  app.services.library.podcast(id)!.title,
  find.byType(PodcastList),
);

Future<void> _pull(WidgetTester tester) async {
  final gesture = await tester.startGesture(
    tester.getCenter(find.byType(EpisodeList)),
  );
  await gesture.moveBy(const Offset(0, 25));
  await gesture.moveBy(const Offset(0, 150));
  await gesture.up();
  await tester.pumpAndSettle();
}

AppServices Function(AppServices) _withApi(
  ApiClient api, {
  SyncService? sync,
}) =>
    (demo) => AppServices(
      settings: demo.settings,
      library: demo.library,
      sync: ((sync ?? demo.sync) as DemoSyncService)..api = api,
      player: demo.player,
      downloads: demo.downloads,
    );

class _EmptyLibrary extends DemoLibrary {
  @override
  Episode? episode(int id) => null;

  @override
  List<Podcast> get podcasts => const [];

  @override
  List<Episode> get inProgress => const [];

  @override
  List<Episode> get queue => const [];

  @override
  List<Episode> newEpisodes({required DateTime since}) => const [];
}

class _RefreshSync extends DemoSyncService {
  _RefreshSync(super.api, super.library) : super(loggedIn: true);

  int pulls = 0;
  VoidCallback? afterPull;

  @override
  Future<void> syncNow() async {
    pulls++;
    await super.syncNow();
    afterPull?.call();
  }
}

class _RefreshApi extends DemoApiClient {
  _RefreshApi(super.library);
  int polls = 0;
  final podcastRequests = <int>[];
  Future<void> Function(int)? beforePodcastRefresh;

  @override
  Future<RefreshStatus> refreshStatus() {
    polls++;
    return super.refreshStatus();
  }

  @override
  Future<void> refreshPodcast(int podcastId, {Duration? timeout}) async {
    podcastRequests.add(podcastId);
    await beforePodcastRefresh?.call(podcastId);
    await super.refreshPodcast(podcastId, timeout: timeout);
  }
}

class _ProgressApi extends _RefreshApi {
  _ProgressApi(super.library);
  RefreshStatus status = (running: true, done: 0, total: 0);
  bool failStatus = false;

  @override
  Future<RefreshStatus> refresh({Duration? timeout}) async {
    await super.refresh(timeout: timeout);
    return (running: true, done: 0, total: 0);
  }

  @override
  Future<RefreshStatus> refreshStatus() async {
    await super.refreshStatus();
    if (failStatus) throw OfflineException();
    return status;
  }
}

class _StaleFeedLibrary extends DemoLibrary {
  int refreshes = 0;
  bool failRefresh = false;

  @override
  void refreshFeeds() {
    refreshes++;
    if (failRefresh) throw ApiException(500, 'Demo refresh error');
  }

  void finishRefresh() => super.refreshFeeds();
}

class _UnavailableFeedLibrary extends DemoLibrary {
  @override
  void refreshPodcast(int podcastId) {}
}

class _NoNewEpisodesLibrary extends _StaleFeedLibrary {
  @override
  List<Episode> newEpisodes({required DateTime since}) => const [];
}

class _UpdatedNotesLibrary extends DemoLibrary {
  String? _version = '1';
  String _notes = 'Original notes';

  void update(String? version, String notes) {
    _version = version;
    _notes = notes;
    notifyListeners();
  }

  @override
  Episode? episode(int id) => _version == null ? null : super.episode(id);

  @override
  Podcast? podcast(int id) => _version == null
      ? null
      : super.podcast(id)?.copyWith(episodesVersion: _version);

  @override
  Future<String> description(int id) async => _notes;
}

class _LongPodcastLibrary extends DemoLibrary {
  static const title =
      'Rozhovory s lidmi, kteří v historických archivech nacházejí zapomenuté příběhy plné překvapení';

  late final _older = [
    for (var i = 0; i < 300; i++)
      Episode(
        id: 10000 + i,
        podcastId: 1,
        title: 'Starší díl číslo $i',
        enclosureUrl: 'https://podcast.example/past/$i',
        publishedAt: nowUtc().subtract(Duration(days: 365 + i)),
      ),
  ];

  @override
  List<Podcast> get podcasts => [
    for (final podcast in super.podcasts)
      podcast.id == 1 ? _withTitle(podcast) : podcast,
  ];

  @override
  Podcast? podcast(int id) {
    final show = super.podcast(id);
    return id == 1 && show != null ? _withTitle(show) : show;
  }

  Podcast _withTitle(Podcast show) => show.copyWith(title: title);

  @override
  Episode? episode(int id) =>
      id >= 10000 ? _older[id - 10000] : super.episode(id);

  @override
  List<Episode> episodesOf(int podcastId) => podcastId == 1
      ? [...super.episodesOf(1), ..._older]
      : super.episodesOf(podcastId);
}

class _FailedOpmlApi extends DemoApiClient {
  _FailedOpmlApi(super.library);

  @override
  Future<OpmlImportResult> importOpml(String opml, {Duration? timeout}) async =>
      const OpmlImportResult(
        added: 0,
        existing: 0,
        failed: [
          (
            feedUrl: 'https://test-user:test-pass@feed.example/rss',
            error: 'HTTP 401 for https://test-user:test-pass@feed.example/rss',
          ),
        ],
      );
}
