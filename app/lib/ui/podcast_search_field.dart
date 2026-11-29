import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../l10n/app_localizations.dart';
import 'eink_widgets.dart';
import 'podcast_search.dart';
import 'theme.dart';

typedef EpisodeSearchRequest = Future<List<int>> Function(
  String query, {
  bool? played,
});

class EpisodeSearch extends ChangeNotifier {
  final text = TextEditingController();
  final focus = FocusNode();
  Timer? _timer;
  List<String> _words = const [];
  bool? _played;
  Set<int>? _matches = const {};
  bool _failed = false;

  List<String> get words => _words;
  bool? get played => _played;
  Set<int> get matches => _matches ?? const {};

  Widget? descriptionStatus(AppLocalizations strings) => _matches == null
      ? PageMessage(strings.searchingDescriptions)
      : _failed
      ? EinkError(strings.descriptionSearchFailed, inset: true)
      : null;

  bool keeps(EpisodeState state) =>
      _played == null || state.isPlayed == _played;

  void change(EpisodeSearchRequest request) => _search(_played, request);

  void filter(bool? played, EpisodeSearchRequest request) =>
      _search(played, request);

  void _search(bool? played, EpisodeSearchRequest request) {
    final input = text.text;
    final words = podcastSearchWords(input);
    if (listEquals(words, _words) && played == _played) return;
    final askServer =
        words.length > 1 || (words.isNotEmpty && words.single.runes.length > 1);
    _timer?.cancel();
    _words = words;
    _played = played;
    _matches = askServer ? null : const {};
    _failed = false;
    notifyListeners();
    if (!askServer) return;
    _timer = Timer(const Duration(milliseconds: 400), () async {
      var matches = const <int>{};
      var failed = false;
      try {
        matches = (await request(input.trim(), played: played)).toSet();
      } on Object {
        failed = true;
      }
      if (identical(_words, words)) {
        _matches = matches;
        _failed = failed;
        notifyListeners();
      }
    });
  }

  void reset() {
    _timer?.cancel();
    _words = const [];
    _played = null;
    _matches = const {};
    _failed = false;
    focus.unfocus();
    text.clear();
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _words = const [];
    focus.dispose();
    text.dispose();
    super.dispose();
  }
}

class PodcastSearchField extends StatelessWidget {
  const PodcastSearchField({
    super.key,
    required this.search,
    required this.hint,
    required this.request,
    required this.onClose,
  });

  final EpisodeSearch search;
  final String hint;
  final EpisodeSearchRequest request;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): onClose},
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6,
          children: [
            ValueListenableBuilder(
              valueListenable: search.text,
              // Screen readers already hear the hint while it is shown.
              builder: (context, value, field) => Semantics(
                label: value.text.isEmpty ? null : hint,
                child: field,
              ),
              child: TextField(
                controller: search.text,
                focusNode: search.focus,
                onChanged: (_) => search.change(request),
                textInputAction: TextInputAction.search,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  hintText: hint,
                  suffixIcon: IconButton(
                    icon: const Icon(Icons.clear),
                    tooltip: strings.clearSearch,
                    onPressed: onClose,
                  ),
                ),
              ),
            ),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (played, label) in [
                  (null, strings.searchFilterAll),
                  (true, strings.searchFilterPlayed),
                  (false, strings.searchFilterUnplayed),
                ])
                  EinkButton(
                    label,
                    selected: search.played == played,
                    onPressed: () => search.filter(played, request),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
