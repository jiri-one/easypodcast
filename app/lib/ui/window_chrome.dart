import 'dart:ui' show AppExitResponse, AppExitType;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

import 'eink_widgets.dart';

Future<void> useWindowChrome() async {
  if (!linuxDesktop) return;
  await windowManager.setTitleBarStyle(TitleBarStyle.hidden);
  // window_manager drops Flutter's close handler, which let the player pause
  // and send its position.
  await windowManager.setPreventClose(true);
}

Future<AppExitResponse>? _quitting;

// The engine refuses a second request while the player still sends its
// position.
void quitApp() => _quitting ??= ServicesBinding.instance
    .exitApplication(AppExitType.cancelable)
    .whenComplete(() => _quitting = null);

class WindowChrome extends StatefulWidget {
  const WindowChrome({super.key, required this.child});

  final Widget child;

  @override
  State<WindowChrome> createState() => _WindowChromeState();
}

class _WindowChromeState extends State<WindowChrome> with WindowListener {
  var _maximized = false;
  var _fullScreen = false;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowClose() => quitApp();

  @override
  void onWindowMaximize() => setState(() => _maximized = true);

  @override
  void onWindowUnmaximize() => setState(() => _maximized = false);

  @override
  void onWindowEnterFullScreen() => setState(() => _fullScreen = true);

  @override
  void onWindowLeaveFullScreen() => setState(() => _fullScreen = false);

  @override
  Widget build(BuildContext context) => _WindowState(
    maximized: _maximized,
    // Above the navigator, so it quits from sign-in and dialogs too.
    child: CallbackShortcuts(
      bindings: const {
        SingleActivator(LogicalKeyboardKey.keyQ, control: true): quitApp,
      },
      child: DragToResizeArea(
        resizeEdgeSize: 4,
        enableResizeEdges: _maximized || _fullScreen ? const [] : null,
        child: widget.child,
      ),
    ),
  );
}

class _WindowState extends InheritedWidget {
  const _WindowState({required this.maximized, required super.child});

  final bool maximized;

  @override
  bool updateShouldNotify(_WindowState oldWidget) =>
      maximized != oldWidget.maximized;
}

// Behind the content: around it, the double click would delay every button.
Widget titleBarSurface(Widget child) => Stack(
  children: [
    const Positioned.fill(child: DragToMoveArea(child: SizedBox.expand())),
    child,
  ],
);

class WindowControls extends StatelessWidget {
  const WindowControls({super.key});

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final maximized = context
        .dependOnInheritedWidgetOfExactType<_WindowState>()!
        .maximized;
    // A step below the header's own icons, as in a title bar.
    final size = MediaQuery.textScalerOf(context).scale(18);
    Widget button(IconData icon, String tooltip, VoidCallback onPressed) =>
        IconButton(
          onPressed: onPressed,
          tooltip: tooltip,
          // Narrow, so the wide header's tabs still fit on the Dasung.
          style: const ButtonStyle(
            minimumSize: WidgetStatePropertyAll(Size(36, 48)),
            padding: WidgetStatePropertyAll(
              EdgeInsets.symmetric(horizontal: 2, vertical: 8),
            ),
          ),
          icon: Icon(icon, size: size),
        );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        button(Icons.remove, strings.minimizeWindow, windowManager.minimize),
        maximized
            ? button(
                Icons.filter_none,
                strings.restoreWindow,
                windowManager.unmaximize,
              )
            : button(
                Icons.crop_square,
                strings.maximizeWindow,
                windowManager.maximize,
              ),
        button(Icons.close, withKeys(strings.closeWindow, 'Ctrl+Q'), quitApp),
      ],
    );
  }
}
