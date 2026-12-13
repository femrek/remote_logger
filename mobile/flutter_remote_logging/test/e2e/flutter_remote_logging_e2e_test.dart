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
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../mock_device_info_platform.dart';

Future<List<ServerLog>> _waitForUnsentCount(
  int expectedCount, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  var latest = const <ServerLog>[];

  while (DateTime.now().isBefore(deadline)) {
    final repo = SqfliteLocalLogRepository();
    await repo.init();
    latest = await repo.getUnsentLogs();
    await repo.close();
    if (latest.length == expectedCount) {
      return latest;
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }

  return latest;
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
    'delivers logs end-to-end without duplicates across batching, '
    'double-flush, and cold-start offline replay',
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

      final config = RemoteLoggingConfig(
        gatewayUrl: gatewayUrl,
        channelId: channelId,
        maxBatchSize: 3,
        localLogRetention: const LocalLogRetentionConfig(
          writeFlushInterval: Duration(milliseconds: 50),
        ),
      );

      final expectedLogs = <Map<String, String>>[
        {
          'message': '$markerPrefix-prestart-1',
          'level': 'INFO',
          'logger_name': loggerName,
        },
        {
          'message': '$markerPrefix-prestart-2',
          'level': 'SEVERE',
          'logger_name': loggerName,
        },
        {
          'message': '$markerPrefix-batch-1',
          'level': 'INFO',
          'logger_name': loggerName,
        },
        {
          'message': '$markerPrefix-batch-2',
          'level': 'WARNING',
          'logger_name': loggerName,
        },
        {
          'message': '$markerPrefix-batch-3',
          'level': 'SEVERE',
          'logger_name': loggerName,
        },
        {
          'message': '$markerPrefix-batch-4',
          'level': 'INFO',
          'logger_name': loggerName,
        },
        {
          'message': '$markerPrefix-offline-1',
          'level': 'SEVERE',
          'logger_name': loggerName,
        },
      ];

      // ── Scenario 1: Pre-start queue + SQLite overlap ──────────────────────
      // Logs emitted before start() exist in both _queue and SQLite; start()
      // must deduplicate them by log.id and deliver each exactly once.
      var remoteLogger = await FlutterRemoteLogging.initRemote(
        remoteLoggingConfig: config,
        onError: (error, stackTrace) {
          caughtErrors.add(error);
          print('Flutter E2E caught error: $error\n$stackTrace');
        },
      );

      final prefs = await SharedPreferences.getInstance();
      final deviceId = prefs.getString('flutter_remote_logging_device_id');
      expect(deviceId, isNotNull);
      expect(deviceId, isNotEmpty);

      log
        ..info('$markerPrefix-prestart-1')
        ..severe('$markerPrefix-prestart-2');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await remoteLogger.flushLocalStorage();

      await remoteLogger.start(invoker);

      // ── Scenario 2: Multi-batch chunking (4 logs with maxBatchSize=3) ─────
      log
        ..info('$markerPrefix-batch-1')
        ..warning('$markerPrefix-batch-2')
        ..severe('$markerPrefix-batch-3')
        ..info('$markerPrefix-batch-4');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      await remoteLogger.flush();

      // ── Scenario 3: Double-flush idempotency ──────────────────────────────
      await remoteLogger.flush();

      // ── Scenario 4: Local DB cleanup & cold-start offline replay ──────────
      await remoteLogger.stop();

      final unsentAfterStop = await _waitForUnsentCount(0);
      expect(
        unsentAfterStop,
        isEmpty,
        reason: 'All sent logs should be removed from SQLite after stop()',
      );

      // Instance 2: persist 1 offline log while stopped without sending.
      remoteLogger = await FlutterRemoteLogging.initRemote(
        remoteLoggingConfig: config,
        onError: (error, stackTrace) {
          caughtErrors.add(error);
          print('Flutter E2E (instance 2) caught error: $error\n$stackTrace');
        },
      );

      log.severe('$markerPrefix-offline-1');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await remoteLogger.flushLocalStorage();
      await remoteLogger.stop(flush: false);

      final unsentBeforeReplay = await _waitForUnsentCount(1);
      expect(
        unsentBeforeReplay.length,
        equals(1),
        reason: 'Offline log should be persisted in SQLite before restart',
      );
      expect(unsentBeforeReplay.first.message, '$markerPrefix-offline-1');

      // Instance 3: cold-start replays the 1 offline log from SQLite.
      remoteLogger = await FlutterRemoteLogging.initRemote(
        remoteLoggingConfig: config,
        onError: (error, stackTrace) {
          caughtErrors.add(error);
          print('Flutter E2E (instance 3) caught error: $error\n$stackTrace');
        },
      );

      await remoteLogger.start(invoker);
      await remoteLogger.flush();
      await remoteLogger.stop();

      final unsentAfterReplay = await _waitForUnsentCount(0);
      expect(
        unsentAfterReplay,
        isEmpty,
        reason: 'Replayed offline log should be removed from SQLite after send',
      );

      expect(
        caughtErrors,
        isEmpty,
        reason: 'Expected zero errors during Flutter E2E run: $caughtErrors',
      );

      final report = <String, dynamic>{
        'device_id': deviceId,
        'expected_logs': expectedLogs,
      };
      print('E2E_REPORT_JSON=${jsonEncode(report)}');
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
