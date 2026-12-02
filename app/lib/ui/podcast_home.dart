import 'dart:async';
import 'dart:ui' show AppExitType;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../core/services.dart';
import 'account_pages.dart';
import 'app_root.dart';
import 'desktop_views.dart';
import 'downloads_page.dart';
import 'eink_widgets.dart';
import 'episode_actions.dart';
import 'episode_page.dart';
import 'episode_text.dart';
import 'feed_refresh.dart';
import 'library_views.dart';
import 'playback_actions.dart';
import 'player_views.dart';
import 'podcast_search.dart';
import 'podcast_search_field.dart';
import 'settings_pages.dart';
import 'theme.dart';

class PodcastHome extends StatelessWidget {
  const PodcastHome({super.key});

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    return ValueListenableBuilder(
      valueListenable: services.sync.status,
      child: _LibraryHome(key: ObjectKey(services), services: services),
      builder: (context, _, library) => services.sync.isLoggedIn
          ? library!
          : LoginPage(key: ObjectKey(services), services: services),
    );
  }
}

enum _Screen {
  episode,
  player,
  podcast,
  about,
  add,
  settings,
  server,
  feeds,
  opml,
}

typedef _Page = ({_Screen screen, int? id});

class _LibraryHome extends StatefulWidget {
  const _LibraryHome({super.key, required this.services});

  final AppServices services;

  @override
  State<_LibraryHome> createState() => _LibraryHomeState();
}

class _LibraryHomeState extends State<_LibraryHome> {
  late final _playback = PlaybackActions(widget.services);
  late final _refresh = FeedRefresh(widget.services);
  final _podcastSearch = EpisodeSearch();
  final _globalSearch = EpisodeSearch();
  late final _updates = Listenable.merge([
    widget.services.library,
    widget.services.settings,
    _playback,
    _refresh,
    _podcastSearch,
    _globalSearch,
    widget.services.sync.status,
  ]);
  final _pages = <_Page>[];
  final _scrollPositions = PageStorageBucket();
  int? _searchPodcastId;
  final _searchTitles = <String, String>{};
  String _directoryQuery = '';

  LibrarySection _section = LibrarySection.inProgress;
  LibrarySection _searchOrigin = LibrarySection.inProgress;
  bool _menuOpen = false;
  bool _rowMenuOpen = false;
  final _keys = FocusScopeNode(debugLabel: 'library keys');
  final _menu = MenuController();
  final _menuFirstItem = FocusNode(debugLabel: 'menu first item');
  int? _podcastCursor;
  int? _episodeCursor;

  static const _tabs = [
    LibrarySection.inProgress,
    LibrarySection.queue,
    LibrarySection.newEpisodes,
    LibrarySection.podcasts,
  ];
  // Positions, so Alt+1 works on layouts that type other characters there.
  static const _tabKeys = [
    PhysicalKeyboardKey.digit1,
    PhysicalKeyboardKey.digit2,
    PhysicalKeyboardKey.digit3,
    PhysicalKeyboardKey.digit4,
  ];

  bool get _linux => !kIsWeb && defaultTargetPlatform == TargetPlatform.linux;

  // A list needs 22 em and a page 20 em beside it.
  bool get _wide =>
      _linux &&
      MediaQuery.sizeOf(context).width >=
          42 * MediaQuery.textScalerOf(context).scale(einkBodyFontSize);

  bool get _atHome =>
      _section == LibrarySection.inProgress && _pages.isEmpty && !_menuOpen;

  _Page? get _podcastPage =>
      _pages.where((page) => page.screen == _Screen.podcast).firstOrNull;

  _Page? get _settingsPage =>
      _pages.where((page) => page.screen == _Screen.settings).firstOrNull;

  List<LibrarySection> get _sections => [
    for (final section in LibrarySection.values)
      if (downloadsAvailable || section != LibrarySection.downloads) section,
  ];

  @override
  void dispose() {
    _podcastSearch.dispose();
    _globalSearch.dispose();
    _playback.dispose();
    _refresh.dispose();
    _keys.dispose();
    _menuFirstItem.dispose();
    super.dispose();
  }

  void _back() {
    if (_atHome) return;
    setState(() {
      if (_menuOpen) {
        _menuOpen = false;
      } else if (_pages.lastOrNull case final page?) {
        if (!_closePodcastSearchOn(page)) _pages.removeLast();
      } else if (_section == LibrarySection.search) {
        _closeGlobalSearch();
      } else {
        _section = LibrarySection.inProgress;
        _clearCursors();
      }
    });
  }

  void _clearCursors() {
    _podcastCursor = null;
    _episodeCursor = null;
  }

  void _switchList(LibrarySection section) {
    setState(() {
      _menuOpen = false;
      if (section == LibrarySection.settings) {
        if (_settingsPage == null) {
          _pages.add((screen: _Screen.settings, id: null));
        }
        return;
      }
      if (section == LibrarySection.search) {
        if (_section != section) _searchOrigin = _section;
      } else if (_section == LibrarySection.search) {
        _closeGlobalSearch();
      }
      _closePodcastSearch();
      _section = section;
      _pages.clear();
      _clearCursors();
    });
    if (section == LibrarySection.search) _globalSearch.focus.requestFocus();
  }

  void _open(_Screen screen, [int? id]) => setState(() {
    final page = (screen: screen, id: id);
    if (_pages.lastOrNull != page) _pages.add(page);
  });

  void _openPlayer() {
    // A page the player opened leads back to it, not to a second player.
    if (_pages.reversed.elementAtOrNull(1)?.screen == _Screen.player) {
      _back();
    } else {
      _open(_Screen.player);
    }
  }

  void _openEpisode(Episode episode) {
    final wide = _wide;
    setState(() {
      if (wide) _pages.removeWhere((page) => page.screen != _Screen.podcast);
      _pages.add((screen: _Screen.episode, id: episode.id));
      _episodeCursor = episode.id;
    });
  }

  Future<void> _guarded(Future<void> Function() action) async {
    try {
      await action();
    } on Object catch (error) {
      if (!mounted) return;
      await showEinkDialog<void>(
        context: context,
        builder: (_) => EinkDialogPanel(title: actionError(context, error)),
      );
    }
  }

  Future<void> _openEpisodeMenu(Episode episode) async {
    if (_rowMenuOpen) return;
    _rowMenuOpen = true;
    try {
      await _guarded(
        () => EpisodeActions(episode: episode, playback: _playback).showMenu(
          context,
          queueMoves:
              _section == LibrarySection.queue &&
              _podcastPage == null &&
              _settingsPage == null,
        ),
      );
    } finally {
      _rowMenuOpen = false;
    }
  }

  Future<void> _openPodcastMenu(Podcast podcast) async {
    if (_rowMenuOpen) return;
    _rowMenuOpen = true;
    try {
      await showPodcastMenu(context, widget.services, podcast);
    } finally {
      _rowMenuOpen = false;
    }
  }

  void _openPodcast(Podcast podcast) => setState(() {
    _closePodcastSearch();
    _podcastCursor = podcast.id;
    // Keeps the player on top when an add finishes under it.
    final add = _pages.indexWhere((page) => page.screen == _Screen.add);
    _pages.removeWhere((page) => page.screen == _Screen.add);
    _pages.insert(add < 0 ? _pages.length : add, (
      screen: _Screen.podcast,
      id: podcast.id,
    ));
  });

  void _openAddPodcast(String query) {
    _directoryQuery = query;
    _open(_Screen.add);
  }

  void _openPodcastSearch(int podcastId) {
    setState(() => _searchPodcastId = podcastId);
    _podcastSearch.focus.requestFocus();
  }

  void _closePodcastSearch() {
    if (_searchPodcastId == null) return;
    _searchPodcastId = null;
    _podcastSearch.reset();
  }

  bool _closePodcastSearchOn(_Page page) {
    if (page.screen != _Screen.podcast || _searchPodcastId != page.id) {
      return false;
    }
    _closePodcastSearch();
    return true;
  }

  void _closeGlobalSearch() {
    _section = _searchOrigin;
    _pages.clear();
    _clearCursors();
    _searchTitles.clear();
    _globalSearch.reset();
  }

  EpisodeMatches _globalEpisodes() {
    final library = widget.services.library;
    return matchLibraryEpisodes(
      library.podcasts
          .expand((podcast) => library.episodesOf(podcast.id))
          .where((episode) => _globalSearch.keeps(library, episode)),
      _globalSearch.words,
      _globalSearch.matches,
      _searchTitles,
    );
  }

  EpisodeMatches _podcastEpisodes(int id) {
    final library = widget.services.library;
    final searching = _searchPodcastId == id;
    return matchPodcastEpisodes(
      [
        for (final episode in library.episodesOf(id))
          if (!searching || _podcastSearch.keeps(library, episode)) episode,
      ],
      searching ? _podcastSearch.words : const [],
      _podcastSearch.matches,
    );
  }

  bool get _listInView {
    if (_settingsPage != null || _menuOpen) return false;
    if (_wide) return true;
    final top = _pages.lastOrNull;
    return top == null || top.screen == _Screen.podcast;
  }

  int? get _listPodcastId {
    if (_wide) return _podcastPage?.id;
    final top = _pages.lastOrNull;
    return top?.screen == _Screen.podcast ? top?.id : null;
  }

  bool get _podcastsInView =>
      _listInView &&
      _listPodcastId == null &&
      _section == LibrarySection.podcasts;

  List<Episode> _activeEpisodeList() {
    if (!_listInView) return const [];
    final podcastId = _listPodcastId;
    return podcastId == null
        ? _sectionEpisodes()
        : _podcastEpisodes(podcastId).episodes;
  }

  List<Episode> _sectionEpisodes() {
    final library = widget.services.library;
    return switch (_section) {
      LibrarySection.inProgress => library.inProgress,
      LibrarySection.queue => library.projectedQueue,
      LibrarySection.newEpisodes => _recentNewEpisodes(),
      LibrarySection.search => _globalEpisodes().episodes,
      _ => const [],
    };
  }

  List<Episode> _recentNewEpisodes() =>
      widget.services.library.newEpisodes(since: newEpisodesCutoff());

  int? get _listSelection => _wide ? _selectedEpisodeId : _episodeCursor;

  Podcast? get _cursorPodcast => switch (_podcastCursor) {
    final int id when _podcastsInView => widget.services.library.podcast(id),
    _ => null,
  };

  Episode? get _currentEpisode {
    final top = _pages.lastOrNull;
    if (top?.screen == _Screen.episode) {
      return widget.services.library.episode(top!.id!);
    }
    if (_wide || _episodeCursor == null) return null;
    return _activeEpisodeList()
        .where((episode) => episode.id == _episodeCursor)
        .firstOrNull;
  }

  void _openSearch() {
    if (_section == LibrarySection.search && _settingsPage == null) {
      _globalSearch.focus.requestFocus();
    } else {
      _switchList(LibrarySection.search);
    }
  }

  void _refreshAll() => unawaited(_refresh.request());

  void _showShortcuts() => unawaited(showShortcutHelp(context, wide: _wide));

  void _quit() => unawaited(
    ServicesBinding.instance.exitApplication(AppExitType.cancelable),
  );

  // Enter goes to the list only while no button or field holds the focus.
  void _focusLists() {
    final focused = FocusManager.instance.primaryFocus;
    if (focused != _keys) focused?.unfocus();
  }

  void _reveal(GlobalKey row, int delta) => WidgetsBinding.instance
    ..addPostFrameCallback((_) {
      final context = row.currentContext;
      if (!mounted || context == null) return;
      unawaited(
        Scrollable.ensureVisible(
          context,
          alignmentPolicy: delta < 0
              ? ScrollPositionAlignmentPolicy.keepVisibleAtStart
              : ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        ),
      );
    })
    ..ensureVisualUpdate();

  VoidCallback? _moveAction(int delta) {
    if (_podcastsInView) {
      final podcasts = PodcastList.sorted(
        widget.services,
        context.strings.localeName,
      );
      if (podcasts.isEmpty) return null;
      return () {
        final index = podcasts.indexWhere(
          (podcast) => podcast.id == _podcastCursor,
        );
        final target = podcasts[(index + delta).clamp(0, podcasts.length - 1)];
        _focusLists();
        setState(() {
          _podcastCursor = target.id;
          if (_wide) _pages.clear();
        });
        _reveal(PodcastRowKey(target.id), delta);
      };
    }
    final episodes = _activeEpisodeList();
    if (episodes.isEmpty) return null;
    return () {
      final wide = _wide;
      final current = _listSelection;
      final index = episodes.indexWhere((episode) => episode.id == current);
      final target = episodes[(index + delta).clamp(0, episodes.length - 1)];
      _focusLists();
      if (target.id != current) {
        if (wide) {
          _openEpisode(target);
        } else {
          setState(() => _episodeCursor = target.id);
        }
      }
      _reveal(EpisodeRowKey(target.id), delta);
    };
  }

  VoidCallback? _queueMoveAction(int delta) {
    final library = widget.services.library;
    final episode = _currentEpisode;
    if (episode == null ||
        !_listInView ||
        _listPodcastId != null ||
        _section != LibrarySection.queue ||
        library.queueSaving) {
      return null;
    }
    final queue = library.projectedQueue;
    final index = queue.indexWhere((item) => item.id == episode.id);
    final target = index + delta;
    if (index < 0 || target < 0 || target >= queue.length) return null;
    return () {
      unawaited(_guarded(() => library.moveInQueue(episode.id, target)));
      _reveal(EpisodeRowKey(episode.id), delta);
    };
  }

  VoidCallback? _enterAction() {
    final top = _pages.lastOrNull;
    if (top?.screen == _Screen.episode) {
      final episode = widget.services.library.episode(top!.id!);
      return episode == null
          ? null
          : () => unawaited(_playback.toggle(episode));
    }
    if (_cursorPodcast case final podcast?) return () => _openPodcast(podcast);
    if (_currentEpisode case final episode?) return () => _openEpisode(episode);
    return null;
  }

  VoidCallback? _episodeAction(Future<void> Function(EpisodeActions) action) {
    final episode = _currentEpisode;
    if (episode == null) return null;
    final actions = EpisodeActions(episode: episode, playback: _playback);
    return () => unawaited(_guarded(() => action(actions)));
  }

  VoidCallback? _rowMenuAction() {
    if (_currentEpisode case final episode?) {
      return () => unawaited(_openEpisodeMenu(episode));
    }
    if (_cursorPodcast case final podcast?) {
      return () => unawaited(_openPodcastMenu(podcast));
    }
    return null;
  }

  KeyEventResult _desktopKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    if (_menu.isOpen) {
      if (event.logicalKey != LogicalKeyboardKey.f10) {
        return KeyEventResult.ignored;
      }
      _menu.close();
      return KeyEventResult.handled;
    }
    final action = _keyAction(event);
    if (action == null) return KeyEventResult.ignored;
    // A held key repeats only moves, so Space or Q cannot flip back and forth.
    const repeating = [
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowRight,
    ];
    if (event is! KeyRepeatEvent || repeating.contains(event.logicalKey)) {
      action();
    }
    return KeyEventResult.handled;
  }

  VoidCallback? _keyAction(KeyEvent event) {
    final keyboard = HardwareKeyboard.instance;
    bool pressed(
      LogicalKeyboardKey key, {
      bool control = false,
      bool shift = false,
      bool alt = false,
    }) => SingleActivator(
      key,
      control: control,
      shift: shift,
      alt: alt,
    ).accepts(event, keyboard);

    if (pressed(LogicalKeyboardKey.escape)) return _atHome ? null : _back;
    if (pressed(LogicalKeyboardKey.keyQ, control: true)) return _quit;
    if (pressed(LogicalKeyboardKey.f1)) return _showShortcuts;
    if (pressed(LogicalKeyboardKey.f5) ||
        pressed(LogicalKeyboardKey.keyR, control: true)) {
      return _refreshAll;
    }
    if (pressed(LogicalKeyboardKey.keyF, control: true)) return _openSearch;
    if (pressed(LogicalKeyboardKey.keyN, control: true)) {
      return () => _openAddPodcast('');
    }
    if (pressed(LogicalKeyboardKey.comma, control: true)) {
      return () => _switchList(LibrarySection.settings);
    }
    if (_wide && pressed(LogicalKeyboardKey.f10)) {
      return () => toggleMenu(_menu, _menuFirstItem);
    }
    final tab = _tabKeys.indexOf(event.physicalKey);
    if (tab >= 0 &&
        keyboard.isAltPressed &&
        !keyboard.isControlPressed &&
        !keyboard.isShiftPressed &&
        !keyboard.isMetaPressed) {
      return () => _switchList(_tabs[tab]);
    }

    final focused = FocusManager.instance.primaryFocus;
    if (focused?.context?.findAncestorStateOfType<EditableTextState>() !=
        null) {
      final search =
          focused == _globalSearch.focus || focused == _podcastSearch.focus;
      return search && pressed(LogicalKeyboardKey.arrowDown)
          ? _moveAction(1)
          : null;
    }
    if (pressed(LogicalKeyboardKey.space)) {
      return () => unawaited(_playback.toggle());
    }
    if (pressed(LogicalKeyboardKey.arrowLeft)) {
      return () => unawaited(_playback.skipBack());
    }
    if (pressed(LogicalKeyboardKey.arrowRight)) {
      return () => unawaited(_playback.skipForward());
    }
    if (pressed(LogicalKeyboardKey.arrowUp)) return _moveAction(-1);
    if (pressed(LogicalKeyboardKey.arrowDown)) return _moveAction(1);
    if (pressed(LogicalKeyboardKey.arrowUp, alt: true)) {
      return _queueMoveAction(-1);
    }
    if (pressed(LogicalKeyboardKey.arrowDown, alt: true)) {
      return _queueMoveAction(1);
    }
    if (pressed(LogicalKeyboardKey.enter) ||
        pressed(LogicalKeyboardKey.numpadEnter)) {
      return focused == _keys ? _enterAction() : null;
    }
    if (pressed(LogicalKeyboardKey.keyQ)) {
      return _episodeAction((actions) => actions.toggleQueue());
    }
    if (pressed(LogicalKeyboardKey.keyM)) {
      return _episodeAction((actions) => actions.togglePlayed());
    }
    if (pressed(LogicalKeyboardKey.delete)) {
      final episode = _currentEpisode;
      if (episode == null ||
          widget.services.library.stateOf(episode.id).isFinished) {
        return null;
      }
      return _episodeAction((actions) => actions.dismiss(context));
    }
    if (pressed(LogicalKeyboardKey.f10, shift: true) ||
        pressed(LogicalKeyboardKey.contextMenu)) {
      return _rowMenuAction();
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final desktop = _wide;
    return ListenableBuilder(
      listenable: _updates,
      builder: (context, _) {
        final content = Scaffold(
          body: SafeArea(
            child: PageStorage(
              bucket: _scrollPositions,
              child: desktop ? _desktopBody(context) : _phoneBody(context),
            ),
          ),
        );
        return PopScope(
          canPop: _atHome,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) _back();
          },
          child: _linux
              ? FocusScope(
                  node: _keys,
                  autofocus: true,
                  onKeyEvent: _desktopKey,
                  child: content,
                )
              : content,
        );
      },
    );
  }

  Widget _phoneBody(BuildContext context) {
    final top = _pages.lastOrNull;
    final player = top?.screen == _Screen.player ? top : null;
    final page = player == null ? top : _pages.reversed.elementAtOrNull(1);
    final switcher = page == null && _section != LibrarySection.search;
    final menu = switcher && _menuOpen;
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: page == null
              ? _sectionBody(context)
              : _pageBody(context, page),
        ),
        MiniPlayer(
          playback: _playback,
          onOpen: _openPlayer,
          // With the keyboard up, an error box would leave the page no room.
          showProblem: MediaQuery.viewInsetsOf(context).bottom == 0,
        ),
      ],
    );
    final screen = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(
          context,
          page,
          onBack: switcher ? null : _back,
          onMenu: switcher
              ? () => setState(() => _menuOpen = !_menuOpen)
              : null,
          expanded: menu,
        ),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              ExcludeFocus(
                excluding: menu,
                child: ExcludeSemantics(excluding: menu, child: content),
              ),
              if (menu) ...[
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _back,
                  excludeFromSemantics: true,
                  child: const SizedBox.expand(),
                ),
                Align(
                  alignment: Alignment.topCenter,
                  child: DecoratedBox(
                    decoration: const BoxDecoration(
                      color: Colors.white,
                      border: Border.fromBorderSide(BorderSide(width: 2)),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: ListView(
                        shrinkWrap: true,
                        padding: EdgeInsets.zero,
                        children: [
                          for (final section in _sections)
                            EinkRow(
                              title: section.label(context),
                              onPressed: () => _switchList(section),
                              selected: section == _section,
                              last: section == _sections.last,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        // Kept whole so its lists keep their size and Back shows it as it was.
        Visibility(visible: player == null, maintainState: true, child: screen),
        if (player != null)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _header(context, player, onBack: _back),
              Expanded(child: _pageBody(context, player)),
            ],
          ),
      ],
    );
  }

  Widget _desktopBody(BuildContext context) {
    final podcast = _podcastPage;
    final settings = _settingsPage;
    final listPage = settings ?? podcast;
    final last = _pages.lastOrNull;
    final detail = last == listPage ? null : last;
    final width = MediaQuery.sizeOf(context).width;
    final em = MediaQuery.textScalerOf(context).scale(einkBodyFontSize);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _desktopHeader(context),
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: (width * 0.45).clamp(22 * em, 36 * em),
                child: DecoratedBox(
                  position: DecorationPosition.foreground,
                  decoration: const BoxDecoration(
                    border: Border(right: BorderSide()),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (listPage != null)
                        _header(
                          context,
                          listPage,
                          onBack: () => setState(() {
                            if (!_closePodcastSearchOn(listPage)) {
                              _pages.removeRange(
                                _pages.indexOf(listPage),
                                _pages.length,
                              );
                            }
                          }),
                        ),
                      Expanded(
                        child: listPage == null
                            ? _sectionBody(context)
                            : _pageBody(context, listPage),
                      ),
                    ],
                  ),
                ),
              ),
              Expanded(child: _detailPane(context, detail, listPage)),
            ],
          ),
        ),
        DesktopPlayer(playback: _playback, onEpisode: _openEpisode),
      ],
    );
  }

  Widget _desktopHeader(BuildContext context) {
    final strings = context.strings;
    final searching =
        _settingsPage == null && _section == LibrarySection.search;
    final progress = _refresh.total > 0 ? _refresh.done / _refresh.total : null;
    final failed = _refresh.failedFor(null);
    final status = failed
        ? strings.refreshFailedShort
        : _refreshSubtitle(context, null);
    return DesktopHeader(
      sections: _tabs,
      current: searching || _settingsPage != null ? null : _section,
      onSection: _switchList,
      actions: [
        if (status != null)
          Text(
            status,
            style: failed
                ? detailStyle.copyWith(fontWeight: FontWeight.w700)
                : detailStyle,
          ),
        HeaderIconButton(
          icon: _refresh.running
              ? ProgressRing(progress ?? 0)
              : const Icon(Icons.refresh),
          tooltip: withKeys(strings.refreshAll, 'F5'),
          onPressed: _refreshAll,
        ),
        HeaderIconButton(
          icon: const Icon(Icons.search),
          tooltip: withKeys(strings.search, 'Ctrl+F'),
          selected: searching,
          onPressed: searching
              ? () => setState(_closeGlobalSearch)
              : _openSearch,
        ),
        DesktopMenu(
          controller: _menu,
          firstItem: _menuFirstItem,
          items: [
            (
              label: strings.addPodcast,
              icon: Icons.add,
              shortcut: const SingleActivator(
                LogicalKeyboardKey.keyN,
                control: true,
              ),
              onPressed: () => _openAddPodcast(''),
            ),
            (
              label: strings.settings,
              icon: Icons.settings_outlined,
              shortcut: const SingleActivator(
                LogicalKeyboardKey.comma,
                control: true,
              ),
              onPressed: () => _switchList(LibrarySection.settings),
            ),
            (
              label: strings.feedStatus,
              icon: Icons.rss_feed,
              shortcut: null,
              onPressed: () => _open(_Screen.feeds),
            ),
            (
              label: strings.opml,
              icon: Icons.import_export,
              shortcut: null,
              onPressed: () => _open(_Screen.opml),
            ),
            (
              label: strings.keyboardShortcuts,
              icon: Icons.keyboard_outlined,
              shortcut: const SingleActivator(LogicalKeyboardKey.f1),
              onPressed: _showShortcuts,
            ),
            (
              label: strings.quit,
              icon: Icons.logout,
              shortcut: const SingleActivator(
                LogicalKeyboardKey.keyQ,
                control: true,
              ),
              onPressed: _quit,
            ),
          ],
        ),
      ],
    );
  }

  Widget _detailPane(BuildContext context, _Page? detail, _Page? listPage) {
    if (detail != null) {
      if (detail.screen == _Screen.episode) {
        return _pageBody(context, detail, panel: true);
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          EinkHeader(_title(context, detail), onBack: _back),
          Expanded(child: _pageBody(context, detail, panel: true)),
        ],
      );
    }
    final services = widget.services;
    final about = listPage?.screen == _Screen.podcast
        ? services.library.podcast(listPage!.id!)
        : _cursorPodcast;
    if (about != null) {
      return AboutPodcastPage(
        key: ValueKey(('about', about.id)),
        services: services,
        podcast: about,
        desktopPanel: true,
      );
    }
    if (_playback.target case final episode?) {
      return EpisodePage(
        key: ValueKey(('player', episode.id)),
        episode: episode,
        playback: _playback,
        desktopPanel: true,
        badge: context.strings.inPlayer,
      );
    }
    return const DesktopHints();
  }

  Widget _header(
    BuildContext context,
    _Page? page, {
    VoidCallback? onBack,
    VoidCallback? onMenu,
    bool expanded = false,
  }) {
    final strings = context.strings;
    final podcast = switch (page) {
      (screen: _Screen.podcast, id: final int id) =>
        widget.services.library.podcast(id),
      _ => null,
    };
    final canRefresh =
        podcast?.subscribed == true ||
        (page == null && _section == LibrarySection.newEpisodes);
    final progress = _refresh.total > 0 ? _refresh.done / _refresh.total : null;
    return EinkHeader(
      page == null ? _section.label(context) : _title(context, page),
      onBack: onBack,
      onMenu: onMenu,
      expanded: expanded,
      subtitle: canRefresh ? _refreshSubtitle(context, podcast) : null,
      progress: canRefresh ? progress : null,
      actions: [
        if (canRefresh)
          IconButton(
            icon: _refresh.running
                ? ProgressRing(progress ?? 0)
                : const Icon(Icons.refresh),
            tooltip: strings.refresh,
            onPressed: () => _refresh.request(podcastId: podcast?.id),
          ),
        if (podcast != null)
          IconButton(
            icon: const Icon(Icons.info_outline),
            tooltip: strings.aboutPodcast,
            onPressed: () => _open(_Screen.about, podcast.id),
          ),
      ],
    );
  }

  String? _refreshSubtitle(BuildContext context, Podcast? podcast) {
    final strings = context.strings;
    if (_refresh.running) {
      return _refresh.total == 0
          ? strings.refreshing
          : strings.refreshProgress(_refresh.done, _refresh.total);
    }
    final last = _refresh.lastLoadedFor(podcast?.id);
    if (last == null) return null;
    return DateUtils.isSameDay(last.toLocal(), DateTime.now())
        ? strings.loadedAt(clockText(strings, last))
        : strings.loadedOn(dateText(strings, last));
  }

  String _title(BuildContext context, _Page page) {
    final library = widget.services.library;
    final strings = context.strings;
    return switch (page.screen) {
      _Screen.episode =>
        _episodePodcastTitle(page.id!) ?? strings.episodeMissing,
      _Screen.podcast =>
        library.podcast(page.id!)?.title ?? strings.podcastMissing,
      _Screen.player => switch (_playback.target) {
        Episode(:final podcastId) =>
          library.podcast(podcastId)?.title ?? strings.player,
        null => strings.player,
      },
      _Screen.about => strings.aboutPodcast,
      _Screen.add => strings.addPodcast,
      _Screen.settings => strings.settings,
      _Screen.server => strings.server,
      _Screen.feeds => strings.feedStatus,
      _Screen.opml => strings.opml,
    };
  }

  String? _episodePodcastTitle(int id) {
    final library = widget.services.library;
    final episode = library.episode(id);
    return episode == null
        ? null
        : library.podcast(episode.podcastId)?.title ?? episode.title;
  }

  int? get _selectedEpisodeId {
    final last = _pages.lastOrNull;
    return last?.screen == _Screen.episode ? last?.id : null;
  }

  Widget _sectionBody(BuildContext context) {
    final kind = switch (_section) {
      LibrarySection.inProgress => EpisodeListKind.inProgress,
      LibrarySection.queue => EpisodeListKind.queue,
      LibrarySection.newEpisodes => EpisodeListKind.newEpisodes,
      _ => null,
    };
    if (kind != null) {
      final canRefresh = kind == EpisodeListKind.newEpisodes;
      return EpisodeList(
        kind: kind,
        episodes: _sectionEpisodes(),
        playback: _playback,
        onOpen: _openEpisode,
        onMenu: _openEpisodeMenu,
        onRefresh: canRefresh ? _refresh.request : null,
        desktop: _linux,
        selectedId: _listSelection,
        actions: [
          if (canRefresh && _refresh.failedFor(null))
            EinkError(context.strings.refreshFailed, inset: true),
        ],
      );
    }
    return switch (_section) {
      LibrarySection.podcasts => PodcastList(
        playback: _playback,
        onOpen: _openPodcast,
        onMenu: _openPodcastMenu,
        onAdd: () => _openAddPodcast(''),
        desktop: _linux,
        selectedId: _linux ? _podcastCursor : null,
      ),
      LibrarySection.search => _searchBody(context),
      LibrarySection.downloads => DownloadsPage(
        playback: _playback,
        onOpen: _openEpisode,
        onMenu: _openEpisodeMenu,
      ),
      _ => const SizedBox.shrink(),
    };
  }

  Widget _settingsBody() => SettingsPage(
    playback: _playback,
    onServer: () => _open(_Screen.server),
    onFeeds: () => _open(_Screen.feeds),
    onOpml: () => _open(_Screen.opml),
  );

  Widget _searchBody(BuildContext context) {
    final strings = context.strings;
    final words = _globalSearch.words;
    final library = widget.services.library;
    final results = _globalEpisodes();
    final podcasts = [
      if (words.isNotEmpty)
        for (final podcast in library.podcasts)
          if (podcastTitleMatches(podcast.title, words)) podcast,
    ];
    final directory = EinkRow(
      title: strings.searchApplePodcasts,
      leading: const Icon(Icons.search),
      underlined: true,
      compact: true,
      onPressed: () => _openAddPodcast(_globalSearch.text.text.trim()),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PodcastSearchField(
          search: _globalSearch,
          hint: strings.searchHint,
          request: widget.services.api.searchAll,
          onClose: () => setState(_closeGlobalSearch),
        ),
        Expanded(
          child: words.isEmpty
              ? PageList(
                  children: [PageMessage(strings.searchScope), directory],
                )
              // Each query and filter keeps its own place: a new one starts at the
              // top, and Back from a result returns to it.
              : EpisodeList(
                  key: PageStorageKey((
                    'search',
                    words.join(' '),
                    _globalSearch.played,
                  )),
                  kind: EpisodeListKind.search,
                  episodes: results.episodes,
                  descriptionMatchesFrom: results.titleMatches,
                  status: _globalSearch.descriptionStatus(strings),
                  footer: [directory],
                  playback: _playback,
                  onOpen: _openEpisode,
                  onMenu: _openEpisodeMenu,
                  desktop: _linux,
                  selectedId: _listSelection,
                  headerSlivers: [
                    if (podcasts.isNotEmpty) ...[
                      SliverToBoxAdapter(child: listHeading(strings.podcasts)),
                      PodcastList.rows(
                        podcasts,
                        onOpen: _openPodcast,
                        onMenu: _openPodcastMenu,
                        desktop: _linux,
                      ),
                    ],
                    SliverToBoxAdapter(child: listHeading(strings.episodes)),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _podcastBody(BuildContext context, int id) {
    final library = widget.services.library;
    final podcast = library.podcast(id);
    final strings = context.strings;
    if (podcast == null) return PageMessage(strings.podcastMissing);
    final searching = _searchPodcastId == id;
    final results = _podcastEpisodes(id);
    return EpisodeList(
      key: PageStorageKey(('podcast', id)),
      kind: EpisodeListKind.podcast,
      episodes: results.episodes,
      descriptionMatchesFrom: results.titleMatches,
      status: searching ? _podcastSearch.descriptionStatus(strings) : null,
      playback: _playback,
      onOpen: _openEpisode,
      onMenu: _openEpisodeMenu,
      onRefresh: podcast.subscribed
          ? () => _refresh.request(podcastId: id)
          : null,
      desktop: _linux,
      selectedId: _listSelection,
      emptyMessage:
          searching &&
              (_podcastSearch.words.isNotEmpty || _podcastSearch.played != null)
          ? strings.noMatchingEpisodes
          : null,
      actions: [
        if (searching)
          PodcastSearchField(
            search: _podcastSearch,
            hint: strings.searchThisPodcastHint,
            request: (query, {played}) =>
                widget.services.api.searchPodcast(id, query, played: played),
            onClose: () => setState(_closePodcastSearch),
          )
        else
          EinkRow(
            title: strings.searchThisPodcast,
            compact: true,
            underlined: true,
            leading: const Icon(Icons.search),
            onPressed: () => _openPodcastSearch(id),
          ),
        if (podcast.subscribed && _refresh.failedFor(id))
          EinkError(strings.refreshFailed, inset: true),
        if (podcast.lastError?.isNotEmpty ?? false)
          Padding(
            padding: const EdgeInsets.all(8),
            child: FeedStatusText(podcast, showLastLoaded: !podcast.subscribed),
          ),
      ],
    );
  }

  Widget _pageBody(BuildContext context, _Page page, {bool panel = false}) {
    final services = widget.services;
    final strings = context.strings;
    final id = page.id;
    switch (page.screen) {
      case _Screen.episode:
        final episode = services.library.episode(id!);
        if (episode == null) return PageMessage(strings.episodeMissing);
        return EpisodePage(
          key: ValueKey(episode.id),
          episode: episode,
          playback: _playback,
          desktopPanel: panel,
        );
      case _Screen.podcast:
        return _podcastBody(context, id!);
      case _Screen.about:
        final podcast = services.library.podcast(id!);
        return podcast == null
            ? PageMessage(strings.podcastMissing)
            : AboutPodcastPage(
                key: ValueKey(id),
                services: services,
                podcast: podcast,
                desktopPanel: panel,
              );
      case _Screen.player:
        return PlayerPage(
          playback: _playback,
          onEpisode: _openEpisode,
          sleepAvailable: !_linux,
        );
      case _Screen.add:
        return AddPodcastPage(
          key: ValueKey(_directoryQuery),
          services: services,
          onAdded: _openPodcast,
          query: _directoryQuery,
        );
      case _Screen.settings:
        return _settingsBody();
      case _Screen.server:
        return ServerPage(services: services);
      case _Screen.feeds:
        return FeedStatusPage(
          services: services,
          onOpen: (podcast) => _open(_Screen.about, podcast.id),
        );
      case _Screen.opml:
        return OpmlPage(services: services);
    }
  }
}
