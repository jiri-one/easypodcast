import 'dart:async';
import 'dart:io';

import 'package:easypodcast/mcp/linux.dart';
import 'package:easypodcast/mcp/server.dart';

Future<void> main() async {
  restrictFileCreation();
  await runZoned(
    () => EasyPodcastMcp().done,
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, line) => stderr.writeln(line),
    ),
  );
}
