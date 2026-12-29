import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

Future<void> main(List<String> args) => build(args, (input, output) async {
  if (!input.config.buildCodeAssets) return;

  final config = input.config.code;
  final os = config.targetOS;
  final arch = config.targetArchitecture;
  final triple = switch ((os, arch)) {
    (OS.android, Architecture.arm) => 'armv7a-linux-androideabi',
    (OS.android, Architecture.arm64) => 'aarch64-linux-android',
    (OS.android, Architecture.x64) => 'x86_64-linux-android',
    (OS.linux, Architecture.x64 || Architecture.arm64)
        when Platform.isLinux && arch == Architecture.current =>
      null,
    _ => throw UnsupportedError(
      'EasyPodcast cannot build for $os/$arch. Use Android arm, arm64 or x64, '
      'or build on Linux x64 or arm64 for the host.',
    ),
  };
  final compiler = config.cCompiler?.compiler.toFilePath();
  final environment = {
    'CGO_ENABLED': '1',
    'GOOS': os.name,
    'GOARCH': arch == Architecture.x64 ? 'amd64' : arch.name,
    if (arch == Architecture.arm) 'GOARM': '7',
    if (compiler != null) 'CC': '"$compiler"',
  };
  if (triple != null) {
    if (compiler == null) {
      throw StateError('Install the Android NDK to build the feed library.');
    }
    environment['CC'] =
        '"$compiler" --target=$triple${config.android.targetNdkApi}';
  }

  final server = input.packageRoot.resolve('../server/');
  final exports = server.resolve('applib/exports.map');
  output.dependencies.addAll([
    server.resolve('go.mod'),
    server.resolve('go.sum'),
    exports,
  ]);
  for (final name in ['feed/', 'applib/']) {
    final directory = Directory.fromUri(server.resolve(name));
    // File dependencies alone miss added sources.
    output.dependencies.add(directory.uri);
    await for (final source in directory.list()) {
      if (source.path.endsWith('.go') && !source.path.endsWith('_test.go')) {
        output.dependencies.add(source.uri);
      }
    }
  }

  final library = input.outputDirectory.resolve('libeasypodcast.so');
  final linker =
      '-Wl,--version-script=${exports.toFilePath()},-z,max-page-size=16384';
  final ProcessResult result;
  try {
    result = await Process.run(
      'go',
      [
        'build',
        '-buildmode=c-shared',
        '-trimpath',
        '-ldflags',
        // By default Android keeps counting memory that Go has freed as the app's.
        '-s -w -X=runtime.godebugDefault=madvdontneed=1 -extldflags \'"$linker"\'',
        '-o',
        library.toFilePath(),
        './applib',
      ],
      workingDirectory: server.toFilePath(),
      environment: environment,
    );
  } on ProcessException catch (error) {
    throw StateError('Install Go 1.27 and put go on PATH. $error');
  }
  if (result.exitCode != 0) {
    throw StateError(
      'Go feed library build failed.\n${result.stdout}${result.stderr}',
    );
  }
  output.assets.code.add(
    CodeAsset(
      package: input.packageName,
      name: 'data/feed_library.dart',
      linkMode: DynamicLoadingBundled(),
      file: library,
    ),
  );
});
