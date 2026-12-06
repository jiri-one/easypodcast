import 'dart:async';

import 'package:flutter/foundation.dart';

class CommandQueue {
  Future<void> _tail = Future.value();
  int _pending = 0;
  bool _closed = false;

  bool get isClosed => _closed;
  bool get hasWaiting => _pending > 1;

  Future<void> run(Future<void> Function() command) {
    _pending++;
    final result = _tail.then((_) async {
      try {
        if (!_closed) await command();
      } finally {
        _pending--;
      }
    });
    _tail = result.catchError((Object _, StackTrace _) {});
    return result;
  }

  Future<void> close() {
    _closed = true;
    return _tail;
  }
}

void background(Future<void> work) => unawaited(
  work.catchError(
    (Object error, StackTrace stack) => FlutterError.reportError(
      FlutterErrorDetails(exception: error, stack: stack),
    ),
  ),
);
