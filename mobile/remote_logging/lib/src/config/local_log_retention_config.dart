import 'package:meta/meta.dart';

/// Configuration for local log database retention and write batching.
///
/// Retention limits ([maxLogCount] and [maxLogAge]) are enforced at startup
/// before unsent logs are loaded from `LocalLogRepository`.
///
/// **Convention:** set [maxLogCount] to `0` or [maxLogAge] to [Duration.zero]
/// to disable that limit (unlimited). Set [writeFlushInterval] to
/// [Duration.zero] to persist every log immediately without batching.
@immutable
class LocalLogRetentionConfig {
  /// Creates a [LocalLogRetentionConfig] with optional retention and write
  /// batching limits.
  const LocalLogRetentionConfig({
    this.maxLogCount = 5000,
    this.maxLogAge = const Duration(days: 30),
    this.writeFlushInterval = const Duration(seconds: 1),
  });

  /// Maximum number of unsent logs retained in local storage (newest kept).
  ///
  /// When stored logs exceed this count, the oldest entries are deleted first.
  /// Set to `0` for unlimited.
  ///
  /// Default: `5000`.
  final int maxLogCount;

  /// Maximum age of unsent logs retained in local storage.
  ///
  /// Logs older than this duration are deleted at startup.
  /// Set to [Duration.zero] for unlimited.
  ///
  /// Default: 30 days (1 month).
  final Duration maxLogAge;

  /// Debounce window for batching local database writes into a single
  /// transaction.
  ///
  /// Logs at `Level.SEVERE` or higher bypass this window and flush to local
  /// storage immediately. Set to [Duration.zero] to persist every log
  /// immediately.
  ///
  /// Default: 1 second.
  final Duration writeFlushInterval;

  /// Creates a copy of this config with the given fields replaced.
  LocalLogRetentionConfig copyWith({
    int? maxLogCount,
    Duration? maxLogAge,
    Duration? writeFlushInterval,
  }) {
    return LocalLogRetentionConfig(
      maxLogCount: maxLogCount ?? this.maxLogCount,
      maxLogAge: maxLogAge ?? this.maxLogAge,
      writeFlushInterval: writeFlushInterval ?? this.writeFlushInterval,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is LocalLogRetentionConfig &&
        other.maxLogCount == maxLogCount &&
        other.maxLogAge == maxLogAge &&
        other.writeFlushInterval == writeFlushInterval;
  }

  @override
  int get hashCode => Object.hash(maxLogCount, maxLogAge, writeFlushInterval);

  @override
  String toString() {
    return 'LocalLogRetentionConfig('
        'maxLogCount: $maxLogCount, '
        'maxLogAge: $maxLogAge, '
        'writeFlushInterval: $writeFlushInterval'
        ')';
  }
}
