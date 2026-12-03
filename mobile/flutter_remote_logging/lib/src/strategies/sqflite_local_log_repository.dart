import 'dart:convert';
import 'package:flutter_remote_logging/flutter_remote_logging.dart';
import 'package:flutter_remote_logging/src/util/internal_logger.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

/// An SQLite implementation of [LocalLogRepository] to store unsent logs.
class SqfliteLocalLogRepository implements LocalLogRepository {
  /// Creates a [SqfliteLocalLogRepository].
  ///
  /// An optional [now] clock function may be provided for deterministic
  /// testing.
  SqfliteLocalLogRepository({DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  Database? _db;

  /// Initializes the SQLite database, migrating from v1 if necessary and
  /// enabling WAL mode for faster non-blocking writes.
  Future<void> init() async {
    final docsDir = await getApplicationDocumentsDirectory();
    final dbPath = join(docsDir.path, 'remote_logs.db');

    _db = await openDatabase(
      dbPath,
      version: 2,
      onConfigure: (db) async {
        try {
          await db.rawQuery('PRAGMA journal_mode = WAL');
          await db.execute('PRAGMA synchronous = NORMAL');
        } on Object catch (e, s) {
          internalLog.fine('Unable to enable SQLite WAL mode', e, s);
        }
      },
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE logs (
            id TEXT PRIMARY KEY,
            timestamp_ms INTEGER NOT NULL,
            payload TEXT
          )
        ''');
        await db.execute(
          'CREATE INDEX idx_logs_timestamp_ms ON logs(timestamp_ms)',
        );
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await db.execute(
            'ALTER TABLE logs ADD COLUMN timestamp_ms INTEGER NOT NULL '
            'DEFAULT 0',
          );
          final rows = await db.query('logs', columns: ['id', 'payload']);
          if (rows.isNotEmpty) {
            final fallbackMs = _now().toUtc().millisecondsSinceEpoch;
            final batch = db.batch();
            for (final row in rows) {
              final id = row['id'] as String?;
              final payload = row['payload'] as String?;
              if (id == null) continue;
              var tsMs = fallbackMs;
              if (payload != null) {
                try {
                  final json = jsonDecode(payload) as Map<String, dynamic>;
                  final ts = json['timestamp'] as String?;
                  if (ts != null) {
                    tsMs = DateTime.parse(ts).toUtc().millisecondsSinceEpoch;
                  }
                } on Object catch (_) {
                  // Retain fallbackMs if payload cannot be parsed.
                }
              }
              batch.update(
                'logs',
                {'timestamp_ms': tsMs},
                where: 'id = ?',
                whereArgs: [id],
              );
            }
            await batch.commit(noResult: true);
          }
          await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_logs_timestamp_ms '
            'ON logs(timestamp_ms)',
          );
        }
      },
    );
  }

  /// Closes the underlying SQLite database connection.
  Future<void> close() async {
    await _db?.close();
    _db = null;
  }

  @override
  Future<void> saveLogs(List<ServerLog> logs) async {
    if (_db == null || logs.isEmpty) return;

    final batch = _db!.batch();
    for (final log in logs) {
      batch.insert(
        'logs',
        {
          'id': log.id,
          'timestamp_ms': log.timestamp.toUtc().millisecondsSinceEpoch,
          'payload': jsonEncode(log.toMap()),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  @override
  Future<List<ServerLog>> getUnsentLogs() async {
    if (_db == null) return [];

    final maps = await _db!.query('logs', orderBy: 'timestamp_ms ASC');
    final logs = <ServerLog>[];

    for (final map in maps) {
      final payload = map['payload'] as String?;
      if (payload != null) {
        try {
          final json = jsonDecode(payload) as Map<String, dynamic>;
          logs.add(ServerLog.fromJson(json));
        } on Object catch (e, s) {
          internalLog.warning('Failed to parse saved log payload', e, s);
        }
      }
    }

    return logs;
  }

  @override
  Future<void> removeLogs(List<String> logIds) async {
    if (_db == null || logIds.isEmpty) return;

    // SQFlite doesn't easily support arbitrary length IN clauses due to
    // variable binding limits (e.g., 999 max on Android SQLite). Since
    // batches are small (e.g. 50), it is usually fine, but to be safe, we
    // can use a batch delete.
    final batch = _db!.batch();
    for (final id in logIds) {
      batch.delete(
        'logs',
        where: 'id = ?',
        whereArgs: [id],
      );
    }
    await batch.commit(noResult: true);
  }

  @override
  Future<int> trimLogs({int? maxCount, Duration? maxAge}) async {
    final db = _db;
    if (db == null) return 0;

    var deleted = 0;

    if (maxAge != null && maxAge > Duration.zero) {
      final cutoffMs = _now().toUtc().subtract(maxAge).millisecondsSinceEpoch;
      deleted += await db.delete(
        'logs',
        where: 'timestamp_ms < ?',
        whereArgs: [cutoffMs],
      );
    }

    if (maxCount != null && maxCount > 0) {
      deleted += await db.rawDelete(
        '''
        DELETE FROM logs
        WHERE id NOT IN (
          SELECT id FROM logs
          ORDER BY timestamp_ms DESC, rowid DESC
          LIMIT ?
        )
        ''',
        [maxCount],
      );
    }

    if (deleted > 0) {
      try {
        await db.execute('VACUUM');
      } on Object catch (e, s) {
        internalLog.warning('Failed to VACUUM local log database', e, s);
      }
    }

    return deleted;
  }
}
