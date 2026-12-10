import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:sqlite3/sqlite3.dart';

import '../core/api.dart';

typedef Json = Map<String, Object?>;

class ToolFailure implements Exception {
  const ToolFailure(this.code, this.message, [this.details = const {}]);

  final String code;
  final String message;
  final Json details;

  Json toJson() => {'code': code, 'message': message, ...details};
}

const noAccount = ToolFailure(
  'account',
  'Sign in to EasyPodcast on this computer first.',
);
const serverChanged = ToolFailure(
  'server_changed',
  'The server identity changed. Read the library again before writing.',
);
const clockError = ToolFailure(
  'clock',
  'The server rejected a timestamp more than 24 hours ahead. Check this computer’s clock.',
);

ToolFailure invalidInput(String message) =>
    ToolFailure('invalid_input', message);

ToolFailure describeError(Object error) => switch (error) {
  ToolFailure() => error,
  ApiException(statusCode: 401) => const ToolFailure(
    'authentication',
    'EasyPodcast sign-in expired or was revoked. Sign in again in the desktop app.',
  ),
  ApiException(statusCode: 409) => serverChanged,
  ApiException(statusCode: 404) => const ToolFailure(
    'not_found',
    'The requested item was not found.',
  ),
  ApiException(statusCode: 400) => const ToolFailure(
    'invalid_input',
    'The EasyPodcast server rejected the arguments.',
  ),
  ApiException() => const ToolFailure(
    'server',
    'The EasyPodcast server could not complete the request.',
  ),
  OfflineException() ||
  TimeoutException() ||
  SocketException() ||
  http.ClientException() => const ToolFailure(
    'network',
    'Could not reach the EasyPodcast server in time.',
  ),
  FileSystemException() || SqliteException() => const ToolFailure(
    'storage',
    'Could not access EasyPodcast’s local sign-in or change journal.',
  ),
  _ => const ToolFailure('internal', 'The EasyPodcast tool failed.'),
};
