import 'dart:async';

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:remote_logging/src/config/base_logging_config.dart';

@internal
final Logger internalLog = _InternalLogger()._logger;

StreamSubscription<LogRecord>? _internalLogSubscription;

@internal
void initInternalLogger(BaseLoggingConfig config) {
  unawaited(_internalLogSubscription?.cancel());
  internalLog.level = config.remoteLoggingLibraryLogPrintLevel;
  _internalLogSubscription = internalLog.onRecord.listen(config.logPrinter);
}

@internal
Future<void> disposeInternalLogger() async {
  await _internalLogSubscription?.cancel();
  _internalLogSubscription = null;
}

class _InternalLogger {
  factory _InternalLogger() => _instance ??= _InternalLogger._internal();

  _InternalLogger._internal()
    : _logger = Logger.detached('dev.femrek.remote_logging');

  static _InternalLogger? _instance;
  final Logger _logger;
}
