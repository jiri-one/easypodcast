import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart' show DragToMoveArea;

import '../l10n/app_localizations.dart';
import 'eink_widgets.dart';
import 'library_views.dart';
import 'theme.dart';
import 'window_chrome.dart';

typedef DesktopMenuItem = ({
  String label,
  IconData icon,
  MenuSerializableShortcut? shortcut,
  VoidCallback onPressed,
});

class DesktopHeader extends StatelessWidget {
  const DesktopHeader({
    super.key,
    required this.sections,
    required this.current,
    required this.onSection,
    required this.status,
    required this.actions,
  });

  final List<LibrarySection> sections;
  final LibrarySection? current;
  final ValueChanged<LibrarySection> onSection;
  final Widget? status;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final bar = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: IconTheme.merge(
        data: IconThemeData(size: MediaQuery.textScalerOf(context).scale(24)),
        child: Row(
          spacing: 8,
          children: [
            Expanded(
              // In a narrower window the status shortens before the tabs do.
              child: LayoutBuilder(
                builder: (context, constraints) => Row(
                  children: [
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: constraints.maxWidth,
                      ),
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: _tabs(context),
                      ),
                    ),
                    if (status case final status?)
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsetsDirectional.only(start: 8),
                          child: Align(
                            alignment: AlignmentDirectional.centerEnd,
                            child: DragToMoveArea(
                              child: DefaultTextStyle.merge(
                                overflow: TextOverflow.ellipsis,
                                child: status,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            ...actions,
            const WindowControls(),
          ],
        ),
      ),
    );
    return DecoratedBox(
      decoration: const BoxDecoration(border: Border(bottom: BorderSide())),
      child: titleBarSurface(bar),
    );
  }

  Widget _tabs(BuildContext context) => DecoratedBox(
    position: DecorationPosition.foreground,
    decoration: const BoxDecoration(
      border: Border.fromBorderSide(BorderSide(width: 1.5)),
      borderRadius: BorderRadius.all(Radius.circular(8)),
    ),
    child: ClipRRect(
      borderRadius: const BorderRadius.all(Radius.circular(8)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (index, section) in sections.indexed)
            _tab(context, section, 'Alt+${index + 1}'),
        ],
      ),
    ),
  );

  Widget _tab(BuildContext context, LibrarySection section, String keys) {
    final selected = section == current;
    final label = section.label(context);
    return Tooltip(
      message: withKeys(label, keys),
      child: Semantics(
        selected: selected,
        child: TextButton(
          onPressed: () => onSection(section),
          style: choiceButtonStyle(selected: selected, outlined: false)
              .copyWith(
                shape: const WidgetStatePropertyAll(RoundedRectangleBorder()),
                padding: const WidgetStatePropertyAll(
                  EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                ),
              ),
          child: Text(
            label,
            style: detailStyle.copyWith(fontWeight: FontWeight.w700),
          ),
        ),
      ),
    );
  }
}

class HeaderIconButton extends StatelessWidget {
  const HeaderIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.selected = false,
  });

  final Widget icon;
  final String tooltip;
  final VoidCallback onPressed;
  final bool selected;

  @override
  Widget build(BuildContext context) => Semantics(
    selected: selected,
    child: IconButton(
      onPressed: onPressed,
      tooltip: tooltip,
      icon: icon,
      style: selected
          ? choiceButtonStyle(
              selected: true,
            ).copyWith(padding: const WidgetStatePropertyAll(EdgeInsets.all(8)))
          : null,
    ),
  );
}

class DesktopMenu extends StatelessWidget {
  const DesktopMenu({
    super.key,
    required this.controller,
    required this.firstItem,
    required this.items,
  });

  final MenuController controller;
  final FocusNode firstItem;
  final List<DesktopMenuItem> items;

  static const _style = MenuStyle(
    backgroundColor: WidgetStatePropertyAll(Colors.white),
    surfaceTintColor: WidgetStatePropertyAll(Colors.transparent),
    shadowColor: WidgetStatePropertyAll(Colors.transparent),
    elevation: WidgetStatePropertyAll(0),
    side: WidgetStatePropertyAll(BorderSide(width: 2)),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(8)),
      ),
    ),
    padding: WidgetStatePropertyAll(EdgeInsets.all(2)),
  );

  @override
  Widget build(BuildContext context) {
    // Hover focuses a menu item, so focus alone marks the current item.
    Color ink(Set<WidgetState> states) =>
        states.contains(WidgetState.focused) ? Colors.white : Colors.black;
    final itemStyle = ButtonStyle(
      animationDuration: Duration.zero,
      backgroundColor: WidgetStateProperty.resolveWith(
        (states) =>
            states.contains(WidgetState.focused) ? Colors.black : Colors.white,
      ),
      foregroundColor: WidgetStateProperty.resolveWith(ink),
      iconColor: WidgetStateProperty.resolveWith(ink),
      overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      textStyle: const WidgetStatePropertyAll(buttonLabelStyle),
      iconSize: WidgetStatePropertyAll(
        MediaQuery.textScalerOf(context).scale(24),
      ),
      minimumSize: const WidgetStatePropertyAll(Size(48, 48)),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      ),
    );
    final strings = context.strings;
    return MenuAnchor(
      controller: controller,
      style: _style,
      alignmentOffset: const Offset(0, 4),
      menuChildren: [
        for (final (index, item) in items.indexed)
          MenuItemButton(
            focusNode: index == 0 ? firstItem : null,
            style: itemStyle,
            shortcut: item.shortcut,
            leadingIcon: Icon(item.icon),
            onPressed: item.onPressed,
            child: Text(item.label),
          ),
      ],
      builder: (context, controller, _) => HeaderIconButton(
        icon: const Icon(Icons.menu),
        tooltip: withKeys(strings.menu, 'F10'),
        selected: controller.isOpen,
        onPressed: () => toggleMenu(controller, firstItem),
      ),
    );
  }
}

void toggleMenu(MenuController controller, FocusNode firstItem) {
  if (controller.isOpen) {
    controller.close();
    return;
  }
  controller.open();
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (controller.isOpen) firstItem.requestFocus();
  });
}

List<(String, String)> shortcutEntries(
  AppLocalizations strings, {
  required bool wide,
}) => [
  (strings.shortcutPlayPause, strings.keySpace),
  (strings.shortcutSkip, '← →'),
  (strings.shortcutMove, '↑ ↓'),
  (strings.shortcutOpen, 'Enter'),
  (strings.shortcutBack, 'Esc'),
  (strings.previousList, 'Ctrl+Page Up'),
  (strings.nextList, 'Ctrl+Page Down'),
  (
    [
      strings.inProgress,
      strings.queue,
      strings.newEpisodes,
      strings.podcasts,
    ].join(' / '),
    'Alt+1 – Alt+4',
  ),
  (strings.shortcutQueue, 'Q'),
  (strings.shortcutPlayed, 'M'),
  (strings.dismiss, 'Delete'),
  (strings.shortcutQueueMove, 'Alt+↑ ↓'),
  (strings.episodeActions, 'Shift+F10'),
  (strings.search, 'Ctrl+F'),
  (strings.refreshAll, 'F5 / Ctrl+R'),
  (strings.addPodcast, 'Ctrl+N'),
  (strings.settings, 'Ctrl+,'),
  if (wide) (strings.menu, 'F10'),
  (strings.keyboardShortcuts, 'F1 / Ctrl+?'),
  (strings.quit, 'Ctrl+Q'),
];

// A list needs 22 em and a page 20 em beside it.
bool wideWindow(BuildContext context) =>
    MediaQuery.sizeOf(context).width >=
    42 * MediaQuery.textScalerOf(context).scale(einkBodyFontSize);

Future<void> showShortcutHelp(BuildContext context) => showEinkDialog<void>(
  context: context,
  builder: (context) {
    final strings = context.strings;
    final wide = wideWindow(context);
    final entries = shortcutEntries(strings, wide: wide);
    final half = (entries.length + 1) ~/ 2;
    final em = MediaQuery.textScalerOf(context).scale(einkBodyFontSize);
    return EinkDialogPanel(
      title: strings.keyboardShortcuts,
      // Wider than other dialogs: fewer labels wrap, and a wide window shows
      // every key at once.
      constraints: BoxConstraints(maxWidth: wide ? 56 * em : double.infinity),
      children: [
        if (wide)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 32,
            children: [
              Expanded(child: ShortcutTable(entries.sublist(0, half))),
              Expanded(child: ShortcutTable(entries.sublist(half))),
            ],
          )
        else
          ShortcutTable(entries),
      ],
    );
  },
);

class ShortcutTable extends StatelessWidget {
  const ShortcutTable(this.entries, {super.key});

  final List<(String, String)> entries;

  @override
  Widget build(BuildContext context) => Table(
    columnWidths: const {0: FlexColumnWidth(), 1: IntrinsicColumnWidth()},
    defaultVerticalAlignment: TableCellVerticalAlignment.baseline,
    textBaseline: TextBaseline.alphabetic,
    children: [
      for (final (label, keys) in entries)
        TableRow(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(0, 4, 16, 4),
              child: Text(label, style: detailStyle),
            ),
            Text(
              keys,
              style: detailStyle.copyWith(fontWeight: FontWeight.w700),
            ),
          ],
        ),
    ],
  );
}

class DesktopHints extends StatelessWidget {
  const DesktopHints({super.key});

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final entries = shortcutEntries(strings, wide: true);
    return PageList(
      inset: true,
      children: [
        Text(strings.selectEpisode, style: buttonLabelStyle),
        const SizedBox(height: 12),
        ShortcutTable([...entries.take(5), (strings.keyboardShortcuts, 'F1')]),
      ],
    );
  }
}
