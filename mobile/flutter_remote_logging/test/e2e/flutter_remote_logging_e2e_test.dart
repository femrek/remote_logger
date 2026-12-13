@Tags(['e2e'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dart_network_layer_dio/dart_network_layer_dio.dart';
import 'package:device_info_plus_platform_interface/device_info_plus_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_remote_logging/flutter_remote_logging.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../mock_device_info_platform.dart';

Future<List<ServerLog>> _waitForUnsentCount(
  Directory docsDir,
  int expectedCount, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final dbPath = p.join(docsDir.path, 'remote_logs.db');
  final deadline = DateTime.now().add(timeout);
  var latest = const <ServerLog>[];

  while (DateTime.now().isBefore(deadline)) {
    if (File(dbPath).existsSync()) {
      final db = await openDatabase(
        dbPath,
        singleInstance: false,
        readOnly: true,
      );
      try {
        final maps = await db.query('logs', orderBy: 'timestamp_ms ASC');
        latest = [
          for (final map in maps)
            if (map['payload'] case final String payloadStr)
              ServerLog.fromJson(
                jsonDecode(payloadStr) as Map<String, dynamic>,
              ),
        ];
      } on Object {
        // Table may not exist yet during concurrent init; retry.
      } finally {
        await db.close();
      }
      if (latest.length == expectedCount) {
        return latest;
      }
    } else if (expectedCount == 0) {
      return const [];
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }

  return latest;
}

/// Delegates to a real [SqfliteLocalLogRepository] while allowing a test hook
/// to run right after reading unsent logs and before returning them to
/// `LogSenderService.start()`.
class _ControlledLocalLogRepository implements LocalLogRepository {
  _ControlledLocalLogRepository(
    this._delegate, {
    this.onBeforeReturnUnsent,
  });

  final SqfliteLocalLogRepository _delegate;
  final Future<void> Function()? onBeforeReturnUnsent;
  bool _hookTriggered = false;

  @override
  Future<void> saveLogs(List<ServerLog> logs) => _delegate.saveLogs(logs);

  @override
  Future<List<ServerLog>> getUnsentLogs() async {
    final rows = await _delegate.getUnsentLogs();
    if (!_hookTriggered && onBeforeReturnUnsent != null) {
      _hookTriggered = true;
      await onBeforeReturnUnsent!();
    }
    return rows;
  }

  @override
  Future<void> removeLogs(List<String> logIds) => _delegate.removeLogs(logIds);

  @override
  Future<int> trimLogs({int? maxCount, Duration? maxAge}) =>
      _delegate.trimLogs(maxCount: maxCount, maxAge: maxAge);
}

/// Delegates to a real [DioNetworkInvoker] while allowing a test to:
/// 1. Inject a single transient failure on the first `/auth/exchange` call
///    (so `RemoteLogging.start()` leaves the token uncached and `_sendAll()`
///    performs a live `/auth/exchange`).
/// 2. Run a callback while the live `/auth/exchange` inside `_sendAll()` is in
///    flight (reproducing the post-send `_pendingLocalWrites` write-back race).
class _AuthInterceptingInvoker implements INetworkInvoker {
  _AuthInterceptingInvoker(
    this._delegate, {
    this.failFirstAuthExchange = false,
    this.onLiveAuthExchangeInFlight,
  });

  final INetworkInvoker _delegate;
  final bool failFirstAuthExchange;
  final void Function()? onLiveAuthExchangeInFlight;

  int _authExchangeCount = 0;

  @override
  Future<NetworkResult<T>> send<T extends Schema>(
    RequestCommand<T> request,
  ) async {
    if (request.path.contains('/auth/exchange')) {
      _authExchangeCount++;
      if (failFirstAuthExchange && _authExchangeCount == 1) {
        return NetworkErrorResult<T>(
          error: const NetworkError(
            message: 'Simulated transient startup auth failure',
            stackTrace: StackTrace.empty,
          ),
        );
      }

      final result = await _delegate.send(request);
      if (failFirstAuthExchange && _authExchangeCount == 2) {
        onLiveAuthExchangeInFlight?.call();
      }
      return result;
    }

    return _delegate.send(request);
  }
}

class _ExpectedLog {
  const _ExpectedLog({
    required this.scenario,
    required this.message,
    required this.level,
    required this.loggerName,
  });

  final String scenario;
  final String message;
  final String level;
  final String loggerName;

  Map<String, String> toJson() => {
    'scenario': scenario,
    'message': message,
    'level': level,
    'logger_name': loggerName,
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() {
    // Allow real HTTP requests to the live gateway inside flutter_test.
    HttpOverrides.global = null;

    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;

    tempDir = Directory.systemTemp.createTempSync(
      'flutter_remote_logging_e2e_',
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (methodCall) async {
            if (methodCall.method == 'getApplicationDocumentsDirectory') {
              return tempDir.path;
            }
            return null;
          },
        );

    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'ExampleAppDev',
      packageName: 'dev.femrek.exampleapp.dev',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: 'e2e',
    );
    DeviceInfoPlatform.instance = MockDeviceInfoPlatform();
  });

  tearDownAll(() {
    try {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    } on Object {
      // Best-effort cleanup of temp directory.
    }
  });

  test(
    'delivers logs end-to-end with zero duplicates across all startup, '
    'race, batching, and offline-replay scenarios',
    () async {
      final gatewayUrl =
          Platform.environment['E2E_GATEWAY_URL'] ?? 'http://localhost:8080';
      final channelId =
          Platform.environment['E2E_CHANNEL_ID'] ?? 'example-app-dev';
      final markerPrefix =
          Platform.environment['E2E_MARKER_PREFIX'] ??
          'flutter-e2e-${DateTime.now().millisecondsSinceEpoch}';

      const loggerName = 'FlutterE2ELogger';
      final log = logger(loggerName);
      final invoker = DioNetworkInvoker.fromBaseUrl(gatewayUrl);
      final caughtErrors = <Object>[];
      final expectedLogs = <_ExpectedLog>[];

      void expectLog(String scenario, String message, String level) {
        expectedLogs.add(
          _ExpectedLog(
            scenario: scenario,
            message: message,
            level: level,
            loggerName: loggerName,
          ),
        );
      }

      RemoteLoggingConfig makeConfig({
        int maxBatchSize = 50,
        Duration writeFlushInterval = const Duration(seconds: 1),
      }) => RemoteLoggingConfig(
        gatewayUrl: gatewayUrl,
        channelId: channelId,
        maxBatchSize: maxBatchSize,
        localLogRetention: LocalLogRetentionConfig(
          writeFlushInterval: writeFlushInterval,
        ),
      );

      void recordError(Object error, StackTrace stackTrace) {
        caughtErrors.add(error);
        print('Flutter E2E caught error: $error\n$stackTrace');
      }

      // ── Scenario 1: Immediate persistence (Duration.zero) before start() ──
      // Bug 1a: logs persisted immediately to SQLite before start() exist in
      // both _queue and SQLite; start() must deduplicate them by id.
      {
        const scenario = 'startup_immediate_write_overlap';
        final msg1 = '$markerPrefix-s1-immediate-1';
        final msg2 = '$markerPrefix-s1-immediate-2';
        expectLog(scenario, msg1, 'INFO');
        expectLog(scenario, msg2, 'INFO');

        final remoteLogger = await FlutterRemoteLogging.initRemote(
          remoteLoggingConfig: makeConfig(writeFlushInterval: Duration.zero),
          onError: recordError,
        );

        log
          ..info(msg1)
          ..info(msg2);

        final unsentBeforeStart = await _waitForUnsentCount(tempDir, 2);
        expect(
          unsentBeforeStart.length,
          equals(2),
          reason: '$scenario: Duration.zero should persist 2 logs before start',
        );

        await remoteLogger.start(invoker);
        await remoteLogger.stop();

        expect(
          await _waitForUnsentCount(tempDir, 0),
          isEmpty,
          reason: '$scenario: SQLite should be empty after stop()',
        );
      }

      final prefs = await SharedPreferences.getInstance();
      final deviceId = prefs.getString('flutter_remote_logging_device_id');
      expect(deviceId, isNotNull);
      expect(deviceId, isNotEmpty);

      // ── Scenario 2: SEVERE auto-flush under default 1s debounce ───────────
      // Bug 1b: emitting SEVERE before start() flushes buffered INFO + SEVERE
      // logs to SQLite immediately without any manual flushLocalStorage().
      {
        const scenario = 'startup_severe_auto_flush_overlap';
        final msg1 = '$markerPrefix-s2-info-1';
        final msg2 = '$markerPrefix-s2-severe-2';
        expectLog(scenario, msg1, 'INFO');
        expectLog(scenario, msg2, 'SEVERE');

        final remoteLogger = await FlutterRemoteLogging.initRemote(
          remoteLoggingConfig: makeConfig(),
          onError: recordError,
        );

        log
          ..info(msg1)
          ..severe(msg2);

        final unsentBeforeStart = await _waitForUnsentCount(tempDir, 2);
        expect(
          unsentBeforeStart.length,
          equals(2),
          reason: '$scenario: SEVERE should auto-flush both logs to SQLite',
        );

        await remoteLogger.start(invoker);
        await remoteLogger.stop();

        expect(
          await _waitForUnsentCount(tempDir, 0),
          isEmpty,
          reason: '$scenario: SQLite should be empty after stop()',
        );
      }

      // ── Scenario 3: Pre-existing offline log + debounce startup overlap ───
      // Bug 1c: SQLite has an unsent log from a prior session, and the new
      // session's debounce timer persists startup logs before start().
      {
        const scenario = 'offline_plus_prestart_debounce_overlap';
        final offlineMsg = '$markerPrefix-s3-offline-prev';
        final startupMsg1 = '$markerPrefix-s3-coldstart-1';
        final startupMsg2 = '$markerPrefix-s3-coldstart-2';
        expectLog(scenario, offlineMsg, 'SEVERE');
        expectLog(scenario, startupMsg1, 'INFO');
        expectLog(scenario, startupMsg2, 'INFO');

        // Prior session: persist 1 offline log without sending.
        final offlineLogger = await FlutterRemoteLogging.initRemote(
          remoteLoggingConfig: makeConfig(
            writeFlushInterval: const Duration(milliseconds: 50),
          ),
          onError: recordError,
        );
        log.severe(offlineMsg);
        await _waitForUnsentCount(tempDir, 1);
        await offlineLogger.stop(flush: false);

        final unsentOffline = await _waitForUnsentCount(tempDir, 1);
        expect(
          unsentOffline.length,
          equals(1),
          reason: '$scenario: offline log should remain in SQLite',
        );

        // Cold start: emit 2 INFO logs and let the 50ms debounce timer persist
        // them naturally before start().
        final coldStartLogger = await FlutterRemoteLogging.initRemote(
          remoteLoggingConfig: makeConfig(
            writeFlushInterval: const Duration(milliseconds: 50),
          ),
          onError: recordError,
        );
        log
          ..info(startupMsg1)
          ..info(startupMsg2);

        final unsentBeforeStart = await _waitForUnsentCount(tempDir, 3);
        expect(
          unsentBeforeStart.length,
          equals(3),
          reason:
              '$scenario: debounce timer should persist 2 startup logs '
              'alongside 1 offline log',
        );

        await coldStartLogger.start(invoker);
        await coldStartLogger.stop();

        expect(
          await _waitForUnsentCount(tempDir, 0),
          isEmpty,
          reason: '$scenario: SQLite should be empty after replay + startup',
        );
      }

      // ── Scenario 4: Concurrent flush() while start() awaits SQLite ────────
      // Bug 2: calling flush() while start() is awaiting getUnsentLogs() must
      // not drain _queue before start() finishes merging unsent rows.
      {
        const scenario = 'concurrent_flush_during_start';
        final msg = '$markerPrefix-s4-concurrent-flush';
        expectLog(scenario, msg, 'SEVERE');

        final rawRepo = SqfliteLocalLogRepository();
        await rawRepo.init();

        late RemoteLogging remoteLogger;
        final controlledRepo = _ControlledLocalLogRepository(
          rawRepo,
          onBeforeReturnUnsent: () async {
            await remoteLogger.flush();
          },
        );

        remoteLogger = await FlutterRemoteLogging.initRemote(
          remoteLoggingConfig: makeConfig(),
          localLogRepository: controlledRepo,
          onError: recordError,
        );

        log.severe(msg);
        final unsentBeforeStart = await _waitForUnsentCount(tempDir, 1);
        expect(
          unsentBeforeStart.length,
          equals(1),
          reason: '$scenario: SEVERE log should be in SQLite before start()',
        );

        await remoteLogger.start(invoker);
        await remoteLogger.stop();
        await rawRepo.close();

        expect(
          await _waitForUnsentCount(tempDir, 0),
          isEmpty,
          reason: '$scenario: SQLite should be empty after stop()',
        );
      }

      // ── Scenario 5: Enqueue during /auth/exchange write-back race ─────────
      // Bug 3: a log enqueued while _sendAll() awaits getValidAccessToken()
      // gets sent immediately; _removeLocalLogs() must purge it from
      // _pendingLocalWrites so stop() does not write it back to SQLite for
      // duplicate replay on the next cold start.
      {
        const scenario = 'enqueue_during_auth_writeback';
        final triggerMsg = '$markerPrefix-s5-auth-trigger';
        final duringAuthMsg = '$markerPrefix-s5-during-auth';
        expectLog(scenario, triggerMsg, 'INFO');
        expectLog(scenario, duringAuthMsg, 'INFO');

        final authInvoker = _AuthInterceptingInvoker(
          invoker,
          failFirstAuthExchange: true,
          onLiveAuthExchangeInFlight: () {
            log.info(duringAuthMsg);
          },
        );

        final remoteLogger = await FlutterRemoteLogging.initRemote(
          remoteLoggingConfig: makeConfig(),
          onError: (error, stackTrace) {
            // Ignore the single injected transient auth failure for Scenario 5.
            if (error.toString().contains(
              'Simulated transient startup auth failure',
            )) {
              return;
            }
            recordError(error, stackTrace);
          },
        );

        log.info(triggerMsg);
        await remoteLogger.start(authInvoker);
        await remoteLogger.stop();

        // Cold-start a fresh instance: if duringAuthMsg was erroneously written
        // back to SQLite on stop(), this instance will replay it and produce a
        // duplicate in OpenSearch.
        final replayCheckLogger = await FlutterRemoteLogging.initRemote(
          remoteLoggingConfig: makeConfig(),
          onError: recordError,
        );
        await replayCheckLogger.start(invoker);
        await replayCheckLogger.flush();
        await replayCheckLogger.stop();

        expect(
          await _waitForUnsentCount(tempDir, 0),
          isEmpty,
          reason: '$scenario: SQLite should be empty after replay check',
        );
      }

      // ── Scenario 6: Multi-batch chunking (4 logs, maxBatchSize=3) + ───────
      // double-flush idempotency.
      {
        const scenario = 'batch_chunking_and_double_flush';
        final msg1 = '$markerPrefix-s6-batch-1';
        final msg2 = '$markerPrefix-s6-batch-2';
        final msg3 = '$markerPrefix-s6-batch-3';
        final msg4 = '$markerPrefix-s6-batch-4';
        expectLog(scenario, msg1, 'INFO');
        expectLog(scenario, msg2, 'WARNING');
        expectLog(scenario, msg3, 'SEVERE');
        expectLog(scenario, msg4, 'INFO');

        final remoteLogger = await FlutterRemoteLogging.initRemote(
          remoteLoggingConfig: makeConfig(
            maxBatchSize: 3,
            writeFlushInterval: const Duration(milliseconds: 50),
          ),
          onError: recordError,
        );

        await remoteLogger.start(invoker);

        log
          ..info(msg1)
          ..warning(msg2)
          ..severe(msg3)
          ..info(msg4);
        await Future<void>.delayed(const Duration(milliseconds: 50));

        await remoteLogger.flush();
        // Double-flush must be a no-op with zero duplicates.
        await remoteLogger.flush();
        await remoteLogger.stop();

        expect(
          await _waitForUnsentCount(tempDir, 0),
          isEmpty,
          reason: '$scenario: SQLite should be empty after double flush + stop',
        );
      }

      expect(
        caughtErrors,
        isEmpty,
        reason: 'Expected zero errors during Flutter E2E run: $caughtErrors',
      );

      final report = <String, dynamic>{
        'device_id': deviceId,
        'expected_logs': expectedLogs.map((e) => e.toJson()).toList(),
      };
      print('E2E_REPORT_JSON=${jsonEncode(report)}');
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
