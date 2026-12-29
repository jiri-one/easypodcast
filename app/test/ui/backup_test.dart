import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:easypodcast/ui/settings_pages.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test_support.dart';

final class _File extends PlatformFile {
  _File(this.size);
  final int size;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  @override
  Future<int?> length() async => size;
  @override
  Future<Uint8List> readAsBytes() async => Uint8List(0);
}

class _Picker extends FilePickerPlatform {
  bool fail = false;
  int size = 0;
  String? saved;

  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    Function(FilePickerStatus)? onFileSaving,
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    if (fail) throw StateError('unavailable');
    saved = fileName;
    return Uri.file('/fixture');
  }

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    if (fail) throw StateError('unavailable');
    expect(type, FileType.any);
    return _File(size);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTestFonts);
  for (final locale in const [Locale('cs'), Locale('en')]) {
    testWidgets('backup actions and replacement on a narrow $locale screen', (
      tester,
    ) async {
      final original = FilePickerPlatform.instance;
      final picker = _Picker();
      FilePickerPlatform.instance = picker;
      addTearDown(() => FilePickerPlatform.instance = original);
      final app = await UiHarness.open(
        tester,
        loggedIn: false,
        locale: locale,
        size: const Size(250, 560),
        textScale: 1.8,
      );
      final l = app.strings;
      try {
        await app.tapText(l.withoutServer);
        await app.section(LibrarySection.settings);
        await app.scrollToRow(
          l.backup,
          find.byKey(const PageStorageKey('settings-list')),
        );
        final page = find.byType(BackupPage);
        expect(find.text(l.backupHelp), findsOneWidget);
        picker.fail = true;
        await app.tapText(l.backupSave, within: page);
        await app.scrollTo(find.text(l.backupSaveFailed), page);
        await app.tapText(l.backupRestore, within: page);
        await app.scrollTo(find.text(l.actionFailed), page);
        picker.fail = false;
        await app.tapText(l.backupSave, within: page);
        expect(
          picker.saved,
          matches(RegExp(r'^EasyPodcast-\d{4}-\d{2}-\d{2}\.json\.gz$')),
        );
        await app.scrollTo(find.text(l.backupSaved), page);
        picker.size = 1 << 30;
        await app.tapText(l.backupRestore, within: page);
        await app.scrollTo(find.text(l.backupInvalid), page);
        picker.size = 0;
        await app.tapText(l.backupRestore, within: page);
        expect(find.text(l.backupRestoreTitle), findsOneWidget);
        await app.dialog(l.cancel);
        expect(find.text(l.backupRestored), findsNothing);
        await app.tapText(l.backupRestore, within: page);
        await app.dialog(l.backupRestore);
        await app.scrollTo(find.text(l.backupRestored), page);
        await app.back();
        expect(find.byType(BackupPage), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await app.finish();
      }
    });
  }
  testWidgets('a server library has no backup row', (tester) async {
    final app = await UiHarness.open(tester);
    try {
      await app.section(LibrarySection.settings);
      await app.scrollTo(
        find.text(app.strings.opml),
        find.byKey(const PageStorageKey('settings-list')),
      );
      expect(find.widgetWithText(EinkRow, app.strings.backup), findsNothing);
    } finally {
      await app.finish();
    }
  });
}
