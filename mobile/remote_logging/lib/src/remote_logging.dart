import 'dart:async';

import 'package:dart_network_layer_core/dart_network_layer_core.dart';
import 'package:remote_logging/remote_logging.dart';
import 'package:remote_logging/src/remote/auth_service.dart';
import 'package:remote_logging/src/remote/log_sender_service.dart';
import 'package:remote_logging/src/util/helpers.dart';
import 'package:remote_logging/src/util/internal_logger.dart';

/// Initializer for [RemoteLogging] and [LocalLogging].
///
/// Use [initRemote] to set up remote log transmission, or [initLocal] for
/// console-only logging without any network transport. Only one may be
/// initialized at a time.
abstract final class RemoteLoggingInit {
  static bool _isInitialized = false;

  /// Whether remote or local logging is currently initialized.
  static bool get isInitialized => _isInitialized;

  /// Resets the initialization flag.
  static void reset() => _reset();

  /// Initializes remote logging with the specified configuration and device
  /// data generator.
  ///
  /// Throws a [StateError] if called more than once without calling
  /// [RemoteLogging.stop] first.
  static Future<RemoteLogging> initRemote({
    required RemoteLoggingConfig config,
    required DeviceDataGenerator deviceDataGenerator,
    LocalLogRepository localLogRepository = const NoSaveLocalLogRepository(),
    AttestationProvider attestationProvider = const NoAttestationProvider(),
    GetAttestationTokenCallback? getAttestationTokenCallback,
    OnLog? onLog,
    OnError? onError,
    void Function()? onStop,
  }) async {
    if (_isInitialized) {
      throw StateError('RemoteLogging is already initialized');
    }
    _isInitialized = true;

    try {
      return await RemoteLogging._init(
        remoteLoggingConfig: config,
        deviceDataGenerator: deviceDataGenerator,
        localLogRepository: localLogRepository,
        attestationProvider: attestationProvider,
        getAttestationTokenCallback: getAttestationTokenCallback,
        onLog: onLog,
        onError: onError,
        onStop: onStop,
      );
    } catch (_) {
      _isInitialized = false;
      rethrow;
    }
  }

  /// Initializes local-only logging with the specified configuration.
  ///
  /// Throws a [StateError] if called more than once without calling
  /// [LocalLogging.stop] first.
  static LocalLogging initLocal({
    required LocalLoggingConfig config,
    OnLog? onLog,
  }) {
    if (_isInitialized) {
      throw StateError('LocalLogging is already initialized');
    }
    _isInitialized = true;

    try {
      return LocalLogging._internal(
        config: config,
        onLog: onLog,
      );
    } catch (_) {
      _isInitialized = false;
      rethrow;
    }
  }

  /// Resets the initialization flag. Called internally by [RemoteLogging.stop]
  /// and [LocalLogging.stop].
  static void _reset() => _isInitialized = false;
}

// Level.OFF
// Level.SHOUT
// Level.SEVERE
// Level.WARNING
// Level.INFO
// Level.CONFIG
// Level.FINE
// Level.FINER
// Level.FINEST
/// Manages remote logging: collects [LogRecord]s and transmits them to the
/// remote gateway in batches.
///
/// Obtain an instance via [RemoteLoggingInit.initRemote].
final class RemoteLogging {
  RemoteLogging._internal({
    required LogSenderService logSenderService,
    required RemoteLoggingConfig config,
    required DeviceDataGenerator deviceDataGenerator,
    this.attestationProvider = const NoAttestationProvider(),
    OnLog? onLog,
    GetAttestationTokenCallback? getAttestationTokenCallback,
    OnError? onError,
    void Function()? onStop,
  }) : _logSenderService = logSenderService,
       _deviceDataGenerator = deviceDataGenerator,
       _config = config,
       _getAttestationTokenCallback = getAttestationTokenCallback,
       _onError = onError,
       _onStop = onStop {
    Logger.root.level = getBiggerScopeLevel(
      _config.logSendLevel,
      _config.logPrintLevel,
    );
    _recordSubscription = Logger.root.onRecord.listen((record) {
      if (onLog != null) onLog(record);
      _onLog(record);
    });
  }

  StreamSubscription<LogRecord>? _recordSubscription;
  final LogSenderService _logSenderService;
  final DeviceDataGenerator _deviceDataGenerator;
  final OnError? _onError;
  final void Function()? _onStop;
  final GetAttestationTokenCallback? _getAttestationTokenCallback;

  /// The hardware attestation provider configured for this instance.
  final AttestationProvider attestationProvider;
  RemoteLoggingConfig _config;

  /// Gets the current configuration.
  RemoteLoggingConfig get config => _config;

  /// Sets the configuration dynamically, updating the root logger level.
  set config(RemoteLoggingConfig newConfig) {
    if (_config != newConfig) {
      _config = newConfig;
      Logger.root.level = getBiggerScopeLevel(
        _config.logSendLevel,
        _config.logPrintLevel,
      );
      internalLog.config('RemoteLogging config updated to: $_config');
    } else {
      internalLog.config(
        'RemoteLogging config set to the same value: $_config',
      );
    }
  }

  static Future<RemoteLogging> _init({
    required RemoteLoggingConfig remoteLoggingConfig,
    required DeviceDataGenerator deviceDataGenerator,
    required LocalLogRepository localLogRepository,
    AttestationProvider attestationProvider = const NoAttestationProvider(),
    GetAttestationTokenCallback? getAttestationTokenCallback,
    OnLog? onLog,
    OnError? onError,
    void Function()? onStop,
  }) async {
    final logSenderService = LogSenderService(
      config: remoteLoggingConfig,
      deviceDataGenerator: deviceDataGenerator,
      localRepository: localLogRepository,
      onError: onError,
    );

    final instance = RemoteLogging._internal(
      logSenderService: logSenderService,
      config: remoteLoggingConfig,
      deviceDataGenerator: deviceDataGenerator,
      attestationProvider: attestationProvider,
      getAttestationTokenCallback: getAttestationTokenCallback,
      onLog: onLog,
      onError: onError,
      onStop: onStop,
    );

    initInternalLogger(remoteLoggingConfig);

    await deviceDataGenerator.init();

    return instance;
  }

  /// Starts the log sender service to send logs to the remote server.
  ///
  /// DO NOT AWAIT THIS FUNCTION. It is designed to run until [stop] is called.
  Future<void> start(INetworkInvoker invoker) async {
    internalLog.config('Starting RemoteLogging with config: $config');

    if (!config.enableRemoteLogging) {
      internalLog.warning(
        'Remote logging is disabled. '
        'Logs will not be sent to remote endpoints.',
      );
      return;
    }

    final metadata = _deviceDataGenerator.deviceMetadata;
    final authService = AuthService(
      config: config,
      deviceMetadata: metadata,
      invoker: invoker,
      attestationProvider: attestationProvider,
      getAttestationToken: _getAttestationTokenCallback,
      onError: _onError,
    );

    // Eagerly initiate token exchange and transmit device metadata at session
    // start. If a connection or server error occurs, it is logged and reported
    // without blocking app startup.
    try {
      await authService.exchangeAuthToken();
    } on Object catch (e, s) {
      internalLog.warning(
        'Initial auth exchange / device metadata send failed at startup. Will retry in background.',
        e,
        s,
      );
    }

    await _logSenderService.start(
      invoker: invoker,
      authService: authService,
    );
  }

  /// Stops the periodic log-sending loop.
  ///
  /// Stops the log sender service and resets the initialization state so
  /// [RemoteLoggingInit.initRemote] can be called again if needed.
  ///
  /// If [flush] is `true` (the default), any pending logs in the queue are
  /// sent before the service stops.
  Future<void> stop({bool flush = true}) async {
    await _recordSubscription?.cancel();
    _recordSubscription = null;
    _onStop?.call();
    await _logSenderService.stop(flush: flush);
    await disposeInternalLogger();
    RemoteLoggingInit._reset();
  }

  void _onLog(LogRecord record) {
    if (isLoggable(record, _config.logSendLevel)) {
      _logSenderService.enqueue(record);
    }

    if (isLoggable(record, _config.logPrintLevel)) {
      _config.logPrinter(record);
    }
  }

  /// Flushes any pending logs immediately. Useful for testing or when shutting
  /// down.
  Future<void> flush() async {
    await _logSenderService.flush();
  }

  /// Flushes any buffered local database writes to `LocalLogRepository`
  /// immediately without triggering a network send.
  ///
  /// Useful when the host application transitions to the background or is
  /// about to terminate.
  Future<void> flushLocalStorage() async {
    await _logSenderService.flushLocalStorage();
  }
}

/// Manages local-only logging: prints [LogRecord]s to the console without any
/// network transport.
///
/// Use this instead of [RemoteLogging] when you don't need remote transmission.
/// Do not use [LocalLogging] and [RemoteLogging] together — they will conflict
/// by both registering listeners on [Logger.root].
///
/// Obtain an instance via [RemoteLoggingInit.initLocal].
class LocalLogging {
  LocalLogging._internal({
    required LocalLoggingConfig config,
    OnLog? onLog,
  }) : _config = config {
    Logger.root.level = _config.logPrintLevel;

    _recordSubscription = Logger.root.onRecord.listen((record) {
      if (onLog != null) onLog(record);
      _onLog(record);
    });

    initInternalLogger(config);
  }

  StreamSubscription<LogRecord>? _recordSubscription;
  LocalLoggingConfig _config;

  /// Gets the current configuration.
  LocalLoggingConfig get config => _config;

  /// Sets the configuration dynamically, updating the root logger level.
  set config(LocalLoggingConfig newConfig) {
    if (_config != newConfig) {
      _config = newConfig;
      Logger.root.level = _config.logPrintLevel;
      internalLog.config('LocalLogging config updated to: $_config');
    } else {
      internalLog.config(
        'LocalLogging config set to the same value: $_config',
      );
    }
  }

  /// Stops local logging and resets the initialization state so
  /// [RemoteLoggingInit.initLocal] can be called again if needed.
  void stop() {
    unawaited(_recordSubscription?.cancel());
    _recordSubscription = null;
    unawaited(disposeInternalLogger());
    RemoteLoggingInit._reset();
  }

  void _onLog(LogRecord record) {
    if (isLoggable(record, _config.logPrintLevel)) {
      _config.logPrinter(record);
    }
  }
}
