import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_remote_logging/src/strategies/sqflite_local_log_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_logging/remote_logging.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SqfliteLocalLogRepository repository;

  setUpAll(() {
    // Initialize FFI for testing
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (methodCall) async {
            if (methodCall.method == 'getApplicationDocumentsDirectory') {
              return '.';
            }
            return null;
          },
        );
  });

  setUp(() async {
    const dbPath = '.';
    const path = '$dbPath/remote_logs.db';
    await deleteDatabase(path);

    repository = SqfliteLocalLogRepository();
    await repository.init();
  });

  test('init creates database and table', () async {
    const dbPath = '.';
    const path = '$dbPath/remote_logs.db';

    // Check if we can open and query it (would throw if table doesn't exist)
    final db = await openDatabase(path);
    final result = await db.query('logs');
    expect(result, isEmpty);
    await db.close();
  });

  test('saveLogs inserts multiple logs successfully', () async {
    final logs = [
      ServerLog(
        id: '1',
        level: 'INFO',
        message: 'Test message 1',
        timestamp: DateTime.now(),
        loggerName: 'test',
        zone: 'root',
      ),
      ServerLog(
        id: '2',
        level: 'ERROR',
        message: 'Test message 2',
        timestamp: DateTime.now(),
        loggerName: 'test',
        zone: 'root',
      ),
    ];

    await repository.saveLogs(logs);

    final unsentLogs = await repository.getUnsentLogs();
    expect(unsentLogs.length, 2);
    expect(unsentLogs.map((e) => e.id).toSet(), {'1', '2'});
  });

  test('saveLogs replaces existing logs with the same id', () async {
    final log1 = ServerLog(
      id: '1',
      level: 'INFO',
      message: 'Original message',
      timestamp: DateTime.now(),
      loggerName: 'test',
      zone: 'root',
    );

    await repository.saveLogs([log1]);

    final log1Updated = ServerLog(
      id: '1',
      level: 'ERROR',
      // changed
      message: 'Updated message',
      // changed
      timestamp: DateTime.now(),
      loggerName: 'test',
      zone: 'root',
    );

    await repository.saveLogs([log1Updated]);

    final unsentLogs = await repository.getUnsentLogs();
    expect(unsentLogs.length, 1);
    expect(unsentLogs.first.id, '1');
    expect(unsentLogs.first.level, 'ERROR');
    expect(unsentLogs.first.message, 'Updated message');
  });

  test('getUnsentLogs retrieves and correctly deserializes logs', () async {
    final log = ServerLog(
      id: 'test_id',
      level: 'WARNING',
      message: 'Warning msg',
      timestamp: DateTime.utc(2023),
      loggerName: 'test',
      zone: 'root',
    );

    await repository.saveLogs([log]);

    final unsentLogs = await repository.getUnsentLogs();
    expect(unsentLogs.length, 1);

    final retrieved = unsentLogs.first;
    expect(retrieved.id, 'test_id');
    expect(retrieved.level, 'WARNING');
    expect(retrieved.message, 'Warning msg');
    expect(retrieved.timestamp, DateTime.utc(2023));
  });

  test('getUnsentLogs returns empty list if no logs exist', () async {
    final unsentLogs = await repository.getUnsentLogs();
    expect(unsentLogs, isEmpty);
  });

  test('removeLogs deletes specified logs', () async {
    final logs = [
      ServerLog(
        id: '1',
        level: 'INFO',
        message: 'm1',
        timestamp: DateTime.now(),
        loggerName: 't',
        zone: 'z',
      ),
      ServerLog(
        id: '2',
        level: 'INFO',
        message: 'm2',
        timestamp: DateTime.now(),
        loggerName: 't',
        zone: 'z',
      ),
      ServerLog(
        id: '3',
        level: 'INFO',
        message: 'm3',
        timestamp: DateTime.now(),
        loggerName: 't',
        zone: 'z',
      ),
    ];

    await repository.saveLogs(logs);

    await repository.removeLogs(['1', '3']);

    final unsentLogs = await repository.getUnsentLogs();
    expect(unsentLogs.length, 1);
    expect(unsentLogs.first.id, '2');
  });

  test('getUnsentLogs returns logs in chronological order', () async {
    final t1 = DateTime.utc(2026);
    final t2 = DateTime.utc(2026, 1, 2);
    final t3 = DateTime.utc(2026, 1, 3);

    await repository.saveLogs([
      ServerLog(
        id: '3',
        level: 'INFO',
        message: 'third',
        timestamp: t3,
        loggerName: 't',
        zone: 'z',
      ),
      ServerLog(
        id: '1',
        level: 'INFO',
        message: 'first',
        timestamp: t1,
        loggerName: 't',
        zone: 'z',
      ),
      ServerLog(
        id: '2',
        level: 'INFO',
        message: 'second',
        timestamp: t2,
        loggerName: 't',
        zone: 'z',
      ),
    ]);

    final unsent = await repository.getUnsentLogs();
    expect(unsent.map((e) => e.id).toList(), equals(['1', '2', '3']));
  });

  group('trimLogs', () {
    test('deletes logs older than maxAge (30 days)', () async {
      final fixedNow = DateTime.utc(2026, 6, 15, 12);
      await repository.close();
      await deleteDatabase('./remote_logs.db');

      repository = SqfliteLocalLogRepository(now: () => fixedNow);
      await repository.init();

      await repository.saveLogs([
        ServerLog(
          id: 'old-45d',
          level: 'INFO',
          message: 'old',
          timestamp: fixedNow.subtract(const Duration(days: 45)),
          loggerName: 't',
          zone: 'z',
        ),
        ServerLog(
          id: 'old-31d',
          level: 'INFO',
          message: 'just expired',
          timestamp: fixedNow.subtract(const Duration(days: 31)),
          loggerName: 't',
          zone: 'z',
        ),
        ServerLog(
          id: 'recent-10d',
          level: 'INFO',
          message: 'recent',
          timestamp: fixedNow.subtract(const Duration(days: 10)),
          loggerName: 't',
          zone: 'z',
        ),
        ServerLog(
          id: 'recent-1h',
          level: 'INFO',
          message: 'fresh',
          timestamp: fixedNow.subtract(const Duration(hours: 1)),
          loggerName: 't',
          zone: 'z',
        ),
      ]);

      final deleted = await repository.trimLogs(
        maxAge: const Duration(days: 30),
      );
      expect(deleted, equals(2));

      final remaining = await repository.getUnsentLogs();
      expect(
        remaining.map((e) => e.id).toList(),
        equals(['recent-10d', 'recent-1h']),
      );
    });

    test('deletes oldest logs when count exceeds maxCount', () async {
      final base = DateTime.utc(2026, 6);
      await repository.saveLogs([
        for (var i = 1; i <= 5; i++)
          ServerLog(
            id: 'log-$i',
            level: 'INFO',
            message: 'm$i',
            timestamp: base.add(Duration(minutes: i)),
            loggerName: 't',
            zone: 'z',
          ),
      ]);

      final deleted = await repository.trimLogs(maxCount: 2);
      expect(deleted, equals(3));

      final remaining = await repository.getUnsentLogs();
      expect(remaining.map((e) => e.id).toList(), equals(['log-4', 'log-5']));
    });

    test('applies both maxAge and maxCount together', () async {
      final fixedNow = DateTime.utc(2026, 6, 15);
      await repository.close();
      await deleteDatabase('./remote_logs.db');

      repository = SqfliteLocalLogRepository(now: () => fixedNow);
      await repository.init();

      await repository.saveLogs([
        ServerLog(
          id: 'expired',
          level: 'INFO',
          message: 'expired',
          timestamp: fixedNow.subtract(const Duration(days: 40)),
          loggerName: 't',
          zone: 'z',
        ),
        for (var i = 1; i <= 4; i++)
          ServerLog(
            id: 'recent-$i',
            level: 'INFO',
            message: 'm$i',
            timestamp: fixedNow.subtract(Duration(days: 5 - i)),
            loggerName: 't',
            zone: 'z',
          ),
      ]);

      // 1 expired + 2 excess recent logs = 3 deleted; 2 newest kept.
      final deleted = await repository.trimLogs(
        maxCount: 2,
        maxAge: const Duration(days: 30),
      );
      expect(deleted, equals(3));

      final remaining = await repository.getUnsentLogs();
      expect(
        remaining.map((e) => e.id).toList(),
        equals(['recent-3', 'recent-4']),
      );
    });

    test(
      'does nothing when maxCount is 0 and maxAge is Duration.zero',
      () async {
        await repository.saveLogs([
          ServerLog(
            id: 'old',
            level: 'INFO',
            message: 'old',
            timestamp: DateTime.utc(2020),
            loggerName: 't',
            zone: 'z',
          ),
        ]);

        final deleted = await repository.trimLogs(
          maxCount: 0,
          maxAge: Duration.zero,
        );
        expect(deleted, equals(0));
        expect((await repository.getUnsentLogs()).length, equals(1));
      },
    );

    test(
      'migrates v1 database to v2, backfills timestamp_ms, and trims',
      () async {
        await repository.close();
        const dbPath = './remote_logs.db';
        await deleteDatabase(dbPath);

        final fixedNow = DateTime.utc(2026, 6, 15);
        final oldLog = ServerLog(
          id: 'v1-old',
          level: 'INFO',
          message: 'from v1 old',
          timestamp: fixedNow.subtract(const Duration(days: 60)),
          loggerName: 't',
          zone: 'z',
        );
        final freshLog = ServerLog(
          id: 'v1-fresh',
          level: 'INFO',
          message: 'from v1 fresh',
          timestamp: fixedNow.subtract(const Duration(days: 2)),
          loggerName: 't',
          zone: 'z',
        );

        // Seed a v1 database (id + payload only).
        final v1Db = await openDatabase(
          dbPath,
          version: 1,
          onCreate: (db, version) async {
            await db.execute('''
            CREATE TABLE logs (
              id TEXT PRIMARY KEY,
              payload TEXT
            )
          ''');
          },
        );
        await v1Db.insert('logs', {
          'id': oldLog.id,
          'payload': jsonEncode(oldLog.toMap()),
        });
        await v1Db.insert('logs', {
          'id': freshLog.id,
          'payload': jsonEncode(freshLog.toMap()),
        });
        await v1Db.close();

        // Re-open via SqfliteLocalLogRepository (triggers v1 -> v2 upgrade).
        repository = SqfliteLocalLogRepository(now: () => fixedNow);
        await repository.init();

        final deleted = await repository.trimLogs(
          maxAge: const Duration(days: 30),
        );
        expect(deleted, equals(1));

        final remaining = await repository.getUnsentLogs();
        expect(remaining.map((e) => e.id).toList(), equals(['v1-fresh']));
      },
    );
  });
}
