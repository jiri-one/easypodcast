import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ui_test_support.dart';

const _out = String.fromEnvironment('PREVIEW_OUT');
const _palmaDetails = {
  '03-episode',
  '35-add-podcast-keyboard',
  '39-directory-preview',
  '40-directory-episodes',
};
const _desktopDetails = {
  'pc-home',
  '15-pc',
  'pc-directory-preview',
  'pc-directory-episodes',
};

void main() {
  if (_out.isEmpty) {
    testWidgets(
      'write previews when PREVIEW_OUT is set',
      (_) async {},
      skip: true,
    );
    return;
  }

  TestWidgetsFlutterBinding.ensureInitialized();
  late String family;
  setUpAll(() async {
    family = await loadTestFonts();
    await Directory(_out).create(recursive: true);
  });

  Future<void> write(UiHarness app, String name) async {
    await app.tester.pumpAndSettle();
    final surface =
        app.surface.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
    await app.tester.runAsync(() async {
      final image = await surface.toImage();
      try {
        final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
        await File('$_out/$name.png').writeAsBytes(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        );
      } finally {
        image.dispose();
      }
    });
    expect(app.tester.takeException(), isNull, reason: name);
  }

  testWidgets('phone PNGs at 392 × 785 with 180% text', (tester) async {
    final app = await UiHarness.open(
      tester,
      size: const Size(392, 785),
      loggedIn: false,
      playerCover: true,
    );
    try {
      await app.tapText(app.strings.connectServer);
      await write(app, '16-login');
      await app.login();
      await app.services.player.setSpeed(1.2);
      await tester.pumpAndSettle();
      await tourPhone(app, (name) async {
        if (name != '16-login') await write(app, name);
      });
    } finally {
      await app.finish();
    }
  });

  testWidgets('Palma PNGs at 440 × 879 with 130% text', (tester) async {
    final app = await UiHarness.open(
      tester,
      size: palmaSize,
      textScale: palmaTextScale,
      playerCover: true,
    );
    try {
      await write(app, '28-palma-in-progress');
      await app.services.player.setSpeed(1.2);
      await app.mini(app.strings.play);
      await app.mini(app.episode(101));
      await write(app, '29-palma-player');
      await app.back();
      await app.mini(app.strings.pause);
      await tourPhone(app, (name) async {
        if (_palmaDetails.contains(name)) await write(app, 'palma-$name');
      });
    } finally {
      await app.finish();
    }
  });

  testWidgets('Linux PNGs at 1252 × 868 with 18 point GTK font', (
    tester,
  ) async {
    final app = await UiHarness.open(
      tester,
      size: dasungSize,
      desktopFont: family,
      playerCover: true,
    );
    try {
      await app.services.player.setSpeed(1.2);
      await tester.pumpAndSettle();
      await tourDesktop(app, (name) async {
        if (_desktopDetails.contains(name)) await write(app, name);
      });
    } finally {
      await app.finish();
    }
  });
}
