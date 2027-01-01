import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show BoxHeightStyle;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RenderParagraph, RenderProxyBox;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart' show DragToMoveArea;

import '../core/downloads.dart';
import '../core/library.dart';
import '../core/services.dart';
import '../l10n/app_localizations.dart';
import 'theme.dart';
import 'window_chrome.dart';

extension UiLocalizations on BuildContext {
  AppLocalizations get strings => AppLocalizations.of(this);
}

bool get linuxDesktop =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.linux;

bool get downloadsAvailable => !linuxDesktop;

String actionError(BuildContext context, Object error) =>
    error is BulkDismissNeedsConnection
    ? context.strings.dismissOlderOffline
    : context.strings.actionFailed;

// Long enough to swallow the second tap of an e-ink double tap.
const doubleTapGuard = Duration(milliseconds: 600);

mixin ActionTapGuard<T extends StatefulWidget> on State<T> {
  bool _runningAction = false;
  Timer? _tapGuard;

  Future<void> guardAction(Future<void> Function() action) async {
    if (_runningAction || _tapGuard?.isActive == true) return;
    _runningAction = true;
    try {
      await action();
    } finally {
      _runningAction = false;
      if (mounted) {
        _tapGuard = Timer(doubleTapGuard, () {});
      }
    }
  }

  @override
  void dispose() {
    _tapGuard?.cancel();
    super.dispose();
  }
}

String withKeys(String label, String keys) => '$label ($keys)';

const headingStyle = TextStyle(
  fontSize: 22,
  height: 1.2,
  fontWeight: FontWeight.w700,
);
const rowTitleStyle = TextStyle(
  fontSize: 18,
  height: 1.2,
  fontWeight: FontWeight.w400,
);
const detailStyle = TextStyle(
  fontSize: einkBodyFontSize,
  height: 1.25,
  fontWeight: FontWeight.w400,
);
const metadataStyle = TextStyle(
  fontSize: einkBodyFontSize,
  height: 1.25,
  fontWeight: FontWeight.w400,
  fontStyle: FontStyle.italic,
);
const buttonLabelStyle = TextStyle(
  fontSize: einkButtonFontSize,
  height: 1.2,
  fontWeight: FontWeight.w400,
);

class UnderlinedSpan extends TextSpan {
  const UnderlinedSpan({required String super.text, super.recognizer});
}

/// Underlines its [UnderlinedSpan]s at the descender line; the font's own
/// underline cuts through the letters.
class UnderlinedText extends SingleChildRenderObjectWidget {
  UnderlinedText(
    String text, {
    super.key,
    TextStyle? style,
    int? maxLines,
    TextOverflow? overflow,
  }) : super(
         child: Text.rich(
           UnderlinedSpan(text: text),
           style: style,
           maxLines: maxLines,
           overflow: overflow,
         ),
       );

  UnderlinedText.rich(InlineSpan span, {super.key, TextStyle? style})
    : super(child: Text.rich(span, style: style));

  @override
  RenderProxyBox createRenderObject(BuildContext context) =>
      _RenderUnderlines();
}

class _RenderUnderlines extends RenderProxyBox {
  static final _word = RegExp(r'\S+');

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    final paragraph = child! as RenderParagraph;
    final style = paragraph.text.style!;
    final thickness = paragraph.textScaler.scale(style.fontSize!) / 16;
    final paint = Paint()..color = style.color!;
    var start = 0;
    paragraph.text.visitChildren((span) {
      if (span is UnderlinedSpan) {
        final text = span.text!;
        List<Rect> boxes(
          int from,
          int to, [
          BoxHeightStyle height = BoxHeightStyle.tight,
        ]) => [
          for (final box in paragraph.getBoxesForSelection(
            TextSelection(baseOffset: start + from, extentOffset: start + to),
            boxHeightStyle: height,
          ))
            box.toRect(),
        ];
        // Whole lines, since a fallback font's glyphs can reach into the next
        // one; bidi text can split a span around other words, so only
        // touching pieces join.
        final runs = <Rect>[];
        for (final piece in boxes(0, text.length, BoxHeightStyle.max)) {
          if (runs.lastOrNull case final run?
              when run.top == piece.top && piece.left - run.right < 0.5) {
            runs.last = run.expandToInclude(piece);
          } else {
            runs.add(piece);
          }
        }
        final glyphs = [
          // Word by word, so the space where a line wraps stays bare.
          for (final word in _word.allMatches(text))
            ...boxes(word.start, word.end),
          // An ellipsis after a space belongs to no word.
          if (paragraph.didExceedMaxLines) ?boxes(0, text.length).lastOrNull,
        ];
        for (final run in runs) {
          final ink = glyphs.where((box) => run.contains(box.center));
          if (ink.isEmpty) continue;
          final line = ink.reduce((a, b) => a.expandToInclude(b));
          final bottom = math.min(line.bottom, run.bottom);
          // Spaces before a hard line break hang past the text.
          final stroke = Rect.fromLTRB(
            line.left,
            bottom - thickness,
            line.right,
            bottom,
          ).intersect(Offset.zero & size);
          if (!stroke.isEmpty) {
            context.canvas.drawRect(stroke.shift(offset), paint);
          }
        }
      }
      start += span is TextSpan ? span.text!.length : 1;
      return true;
    });
  }
}

class EinkHeader extends StatelessWidget {
  const EinkHeader(
    this.title, {
    super.key,
    this.subtitle,
    this.progress,
    this.onBack,
    this.onMenu,
    this.expanded = false,
    this.actions = const [],
    this.titleBar = false,
  });

  final String title;
  final String? subtitle;
  final double? progress;
  final VoidCallback? onBack;
  final VoidCallback? onMenu;
  final bool expanded;
  final List<Widget> actions;
  final bool titleBar;

  @override
  Widget build(BuildContext context) {
    final chrome = titleBar && linuxDesktop;
    final label = Text(
      title,
      style: headingStyle,
      maxLines: 4,
      overflow: TextOverflow.ellipsis,
    );
    final menu = onMenu;
    final titleLine = menu == null
        ? Semantics(header: true, child: label)
        : Row(
            // Leaves the space after the chevron to move the window.
            mainAxisSize: chrome ? MainAxisSize.min : MainAxisSize.max,
            children: [
              Flexible(child: label),
              const SizedBox(width: 4),
              Icon(expanded ? Icons.expand_less : Icons.expand_more),
            ],
          );
    final detail = subtitle;
    final content = detail == null
        ? titleLine
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              titleLine,
              Text(
                detail,
                style: detailStyle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          );
    final heading = Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: content,
    );
    final bar = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 52),
      // Header icons grow with the title; the menu's chevron keeps its button's own size.
      child: IconTheme.merge(
        data: IconThemeData(size: MediaQuery.textScalerOf(context).scale(24)),
        child: Row(
          children: [
            if (onBack != null)
              IconButton(
                onPressed: onBack,
                tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                icon: const Icon(Icons.arrow_back),
              )
            else if (menu == null)
              const SizedBox(width: 12),
            Expanded(
              child: menu == null
                  ? (chrome ? DragToMoveArea(child: heading) : heading)
                  : Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: Semantics(
                        expanded: expanded,
                        label: context.strings.changeList,
                        child: TextButton(
                          onPressed: menu,
                          style: const ButtonStyle(
                            minimumSize: WidgetStatePropertyAll(Size(0, 52)),
                            padding: WidgetStatePropertyAll(
                              EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                            ),
                          ),
                          child: content,
                        ),
                      ),
                    ),
            ),
            if (actions.isNotEmpty)
              Column(mainAxisSize: MainAxisSize.min, children: actions)
            else if (menu == null)
              const SizedBox(width: 12),
            if (chrome) const WindowControls(),
          ],
        ),
      ),
    );
    final header = DecoratedBox(
      decoration: const BoxDecoration(border: Border(bottom: BorderSide())),
      child: chrome ? titleBarSurface(bar) : bar,
    );
    // One tree with or without the bar, so the buttons keep their focus.
    return Stack(
      children: [
        header,
        if (progress case final fraction?)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: 4,
            child: IgnorePointer(
              child: FractionallySizedBox(
                alignment: Alignment.centerLeft,
                widthFactor: fraction,
                child: const ColoredBox(color: Colors.black),
              ),
            ),
          ),
      ],
    );
  }
}

class ProgressRing extends StatelessWidget {
  const ProgressRing(this.progress, {super.key});

  final double progress;

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: Size.square(IconTheme.of(context).size ?? 24),
    painter: _ProgressRingPainter(progress),
  );
}

class _ProgressRingPainter extends CustomPainter {
  const _ProgressRingPainter(this.progress);

  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    // The circle and stroke of Material's outlined icons, so the empty ring matches ⓘ.
    final ring = Rect.fromCircle(
      center: size.center(Offset.zero),
      radius: size.width * 9 / 24,
    );
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = size.width / 12;
    canvas.drawOval(ring, stroke);
    stroke.strokeWidth = size.width / 6;
    canvas.drawArc(ring, -math.pi / 2, 2 * math.pi * progress, false, stroke);
  }

  @override
  bool shouldRepaint(_ProgressRingPainter old) => old.progress != progress;
}

class EinkToggleRow extends StatelessWidget {
  const EinkToggleRow({
    super.key,
    required this.title,
    this.description,
    required this.value,
    required this.onPressed,
    this.last = false,
  });

  final String title;
  final String? description;
  final bool value;
  final VoidCallback onPressed;
  final bool last;

  @override
  Widget build(BuildContext context) => EinkRow(
    title: title,
    details: [
      if (description case final String text) Text(text, style: detailStyle),
    ],
    toggled: value,
    onPressed: onPressed,
    last: last,
    trailing: ExcludeSemantics(
      child: Container(
        width: 52,
        height: 32,
        padding: const EdgeInsets.all(4),
        alignment: value
            ? AlignmentDirectional.centerEnd
            : AlignmentDirectional.centerStart,
        decoration: BoxDecoration(
          color: value ? Colors.black : Colors.white,
          border: Border.all(width: 2),
          borderRadius: BorderRadius.circular(16),
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: value ? Colors.white : Colors.black,
            shape: BoxShape.circle,
          ),
          child: const SizedBox.square(dimension: 20),
        ),
      ),
    ),
  );
}

class EinkRow extends StatelessWidget {
  const EinkRow({
    super.key,
    required this.title,
    this.details = const [],
    this.leading,
    this.topAligned = false,
    this.trailing,
    this.onPressed,
    this.selected,
    this.lifted = false,
    this.toggled,
    this.underlined = false,
    this.overline,
    this.compact = false,
    this.last = false,
    this.desktop = false,
  });

  final String title;
  final List<Widget> details;
  final Widget? leading;
  final bool topAligned;
  final Widget? trailing;
  final VoidCallback? onPressed;
  final bool? selected;
  final bool lifted;
  final bool? toggled;
  final bool underlined;
  final Widget? overline;
  final bool compact;
  final bool last;
  final bool desktop;

  @override
  Widget build(BuildContext context) {
    final inverted = lifted || selected == true;
    final padding = EdgeInsets.symmetric(
      horizontal: desktop ? 16 : 12,
      vertical: compact ? 6 : 10,
    );
    final content = Row(
      crossAxisAlignment: topAligned
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      children: [
        if (leading case final Widget start) ...[
          start,
          const SizedBox(width: 6),
        ],
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ?overline,
              underlined
                  ? UnderlinedText(title, style: rowTitleStyle)
                  : Text(title, style: rowTitleStyle),
              ...details,
            ],
          ),
        ),
        if (trailing case final Widget end) ...[const SizedBox(width: 8), end],
      ],
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: inverted ? Colors.black : Colors.white,
        border: last ? null : const Border(bottom: BorderSide()),
      ),
      child: onPressed == null
          ? Padding(padding: padding, child: content)
          : Semantics(
              selected: selected,
              toggled: toggled,
              child: TextButton(
                onPressed: onPressed,
                style: ButtonStyle(
                  minimumSize: WidgetStatePropertyAll(
                    Size(double.infinity, compact ? 52 : 56),
                  ),
                  padding: WidgetStatePropertyAll(padding),
                  foregroundColor: WidgetStatePropertyAll(
                    inverted ? Colors.white : Colors.black,
                  ),
                  side: WidgetStateProperty.resolveWith(
                    (states) => states.contains(WidgetState.focused)
                        ? BorderSide(
                            color: inverted ? Colors.white : Colors.black,
                            width: 3,
                          )
                        : BorderSide.none,
                  ),
                  shape: const WidgetStatePropertyAll(RoundedRectangleBorder()),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  textStyle: WidgetStatePropertyAll(
                    Theme.of(context).textTheme.labelLarge!
                        .merge(rowTitleStyle),
                  ),
                  alignment: AlignmentDirectional.centerStart,
                ),
                child: content,
              ),
            ),
    );
  }
}

class EinkButton extends StatelessWidget {
  const EinkButton(
    this.label, {
    super.key,
    required this.onPressed,
    this.primary = false,
    this.selected,
    this.icon,
    this.minHeight = 48,
    this.alternatives = const [],
    this.progress,
    this.error = false,
    this.reserveSpaceOnly = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool primary;
  final bool? selected;
  final IconData? icon;
  final double minHeight;
  final List<String> alternatives;
  final int? progress;
  final bool error;
  final bool reserveSpaceOnly;

  @override
  Widget build(BuildContext context) {
    final labelStyle = error
        ? buttonLabelStyle.copyWith(fontWeight: FontWeight.w700)
        : buttonLabelStyle;
    const padding = EdgeInsets.symmetric(horizontal: 8, vertical: 6);
    var style =
        (selected == null
                ? const ButtonStyle()
                : choiceButtonStyle(selected: selected!))
            .copyWith(
              minimumSize: WidgetStatePropertyAll(Size(48, minHeight)),
              padding: const WidgetStatePropertyAll(padding),
              textStyle: WidgetStatePropertyAll(
                Theme.of(context).textTheme.labelLarge!.merge(labelStyle),
              ),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            );
    if (error) {
      style = style.copyWith(
        side: WidgetStateProperty.resolveWith(
          (states) =>
              BorderSide(width: states.contains(WidgetState.focused) ? 3 : 2),
        ),
      );
    }
    Widget line(String text) {
      final label = Text(text, textAlign: TextAlign.center);
      if (icon == null) return label;
      return Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 20),
          const SizedBox(width: 6),
          Flexible(child: label),
        ],
      );
    }

    final text = alternatives.isEmpty
        ? line(label)
        : IndexedStack(
            alignment: Alignment.center,
            children: [
              for (final text in {label, ...alternatives}) line(text),
            ],
          );
    final Widget content;
    if (progress case final int percent) {
      final fill = percent / 100;
      style = style.copyWith(
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
      );
      content = Stack(
        alignment: Alignment.center,
        children: [
          Positioned.fill(
            child: FractionallySizedBox(
              widthFactor: fill,
              alignment: Alignment.centerLeft,
              child: const ColoredBox(color: Colors.black),
            ),
          ),
          ShaderMask(
            blendMode: BlendMode.srcIn,
            shaderCallback: (bounds) => LinearGradient(
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
              colors: const [Colors.white, Colors.black],
              stops: [fill, fill],
            ).createShader(bounds),
            child: Container(
              width: double.infinity,
              constraints: BoxConstraints(minHeight: minHeight),
              padding: padding,
              alignment: Alignment.center,
              child: text,
            ),
          ),
        ],
      );
    } else {
      content = text;
    }
    final button = primary
        ? FilledButton(onPressed: onPressed, style: style, child: content)
        : Semantics(
            selected: selected,
            child: OutlinedButton(
              onPressed: onPressed,
              style: style,
              clipBehavior: progress == null ? Clip.none : Clip.antiAlias,
              child: content,
            ),
          );
    return reserveSpaceOnly
        ? IndexedStack(index: null, children: [button])
        : button;
  }
}

class PageList extends StatelessWidget {
  const PageList({super.key, required this.children, this.inset = false});

  final List<Widget> children;
  final bool inset;

  @override
  Widget build(BuildContext context) => ListView(
    padding: inset ? const EdgeInsets.all(12) : EdgeInsets.zero,
    children: children,
  );
}

class PageMessage extends StatelessWidget {
  const PageMessage(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(12),
    child: Text(message, style: detailStyle),
  );
}

class EinkDialogPanel extends StatelessWidget {
  const EinkDialogPanel({
    super.key,
    required this.title,
    this.message,
    this.children = const [],
    this.actions,
    this.constraints,
  });

  final String title;
  final String? message;
  final List<Widget> children;
  final List<Widget>? actions;
  final BoxConstraints? constraints;

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.escape): () =>
          Navigator.maybePop(context),
    },
    child: Focus(
      autofocus: true,
      child: Dialog(
        alignment: MediaQuery.sizeOf(context).width < 760
            ? const Alignment(0, -0.6)
            : Alignment.center,
        insetAnimationDuration: Duration.zero,
        constraints: constraints,
        child: Semantics(
          scopesRoute: true,
          namesRoute: true,
          explicitChildNodes: true,
          label: title,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Semantics(
                  header: true,
                  child: Text(title, style: headingStyle),
                ),
                if (message case final String message) ...[
                  const SizedBox(height: 8),
                  Text(message, style: buttonLabelStyle),
                ],
                if (children.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  ...children,
                ],
                const SizedBox(height: 14),
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 6,
                  runSpacing: 6,
                  children:
                      actions ??
                      [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: Text(
                            context.strings.close,
                            style: buttonLabelStyle,
                          ),
                        ),
                      ],
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

Future<T?> showChoices<T>(
  BuildContext context, {
  required String title,
  required String message,
  required List<({T value, String label, bool selected})> choices,
}) => showEinkDialog<T>(
  context: context,
  barrierDismissible: false,
  builder: (context) => EinkDialogPanel(
    title: title,
    message: message,
    children: [
      Column(
        spacing: 8,
        children: [
          for (var index = 0; index < choices.length; index += 2)
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8,
                children: [
                  for (final choice in choices.skip(index).take(2))
                    Expanded(
                      child: EinkButton(
                        choice.label,
                        selected: choice.selected,
                        onPressed: () => Navigator.pop(context, choice.value),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    ],
  ),
);

Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  String? message,
  required String action,
}) async {
  final cancel = context.strings.cancel;
  // The second tap of an e-ink double tap would otherwise confirm at once.
  final arming = Timer(doubleTapGuard, () {});
  try {
    return await showEinkDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (dialogContext) => EinkDialogPanel(
            title: title,
            message: message,
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: Text(cancel, style: buttonLabelStyle),
              ),
              EinkButton(
                action,
                primary: true,
                onPressed: () {
                  if (!arming.isActive) Navigator.pop(dialogContext, true);
                },
              ),
            ],
          ),
        ) ??
        false;
  } finally {
    arming.cancel();
  }
}

class LabeledField extends StatelessWidget {
  const LabeledField({
    super.key,
    required this.label,
    required this.controller,
    this.keyboardType,
    this.obscure = false,
    this.suffixIcon,
    this.enabled = true,
    this.lines = 1,
    this.onSubmitted,
    this.onChanged,
    this.textInputAction,
    this.hint,
  });

  final String label;
  final TextEditingController controller;
  final TextInputType? keyboardType;
  final bool obscure;
  final Widget? suffixIcon;
  final bool enabled;
  final int lines;
  final ValueChanged<String>? onSubmitted;
  final ValueChanged<String>? onChanged;
  final TextInputAction? textInputAction;
  final String? hint;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ExcludeSemantics(child: Text(label, style: buttonLabelStyle)),
        const SizedBox(height: 4),
        Semantics(
          label: label,
          child: TextField(
            controller: controller,
            keyboardType: keyboardType,
            onSubmitted: onSubmitted,
            onChanged: onChanged,
            textInputAction:
                textInputAction ??
                (onSubmitted == null || lines > 1
                    ? null
                    : TextInputAction.done),
            obscureText: obscure,
            autocorrect: false,
            enableSuggestions: false,
            enabled: enabled,
            minLines: lines,
            maxLines: lines,
            style: const TextStyle(color: Colors.black),
            decoration: InputDecoration(
              isDense: true,
              hintText: hint,
              suffixIcon: suffixIcon,
              hintStyle: const TextStyle(color: Colors.black),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 7,
              ),
              constraints: const BoxConstraints(minHeight: 48),
            ),
          ),
        ),
      ],
    ),
  );
}

typedef DownloadDisplay = ({
  DownloadStatus status,
  int percent,
  bool waitingForWifi,
});

const DownloadDisplay noDownload = (
  status: DownloadStatus.none,
  percent: 0,
  waitingForWifi: false,
);

class DownloadStatusView extends StatefulWidget {
  const DownloadStatusView({
    super.key,
    required this.services,
    required this.episodeId,
    required this.builder,
  });

  final AppServices services;
  final int episodeId;
  final Widget Function(BuildContext context, DownloadDisplay download) builder;

  @override
  State<DownloadStatusView> createState() => _DownloadStatusViewState();
}

class _DownloadStatusViewState extends State<DownloadStatusView> {
  late DownloadDisplay _download;

  DownloadDisplay get _current {
    final info = widget.services.downloads.statusOf(widget.episodeId);
    return (
      status: info.status,
      percent: info.status == DownloadStatus.running
          ? (info.progress.clamp(0.0, 1.0) * 10).floor() * 10
          : 0,
      waitingForWifi: info.waitingForWifi,
    );
  }

  @override
  void initState() {
    super.initState();
    _download = _current;
    widget.services.downloads.addListener(_changed);
  }

  void _changed() {
    final next = _current;
    if (_download != next) setState(() => _download = next);
  }

  @override
  void dispose() {
    widget.services.downloads.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _download);
}
