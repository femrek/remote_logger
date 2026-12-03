import 'package:remote_logging/remote_logging.dart';
import 'package:test/test.dart';

void main() {
  group('LocalLogRetentionConfig', () {
    test('defaults to 5000 logs, 30 days, and 1 second flush interval', () {
      const config = LocalLogRetentionConfig();

      expect(config.maxLogCount, equals(5000));
      expect(config.maxLogAge, equals(const Duration(days: 30)));
      expect(config.writeFlushInterval, equals(const Duration(seconds: 1)));
    });

    test('copyWith replaces specified fields and preserves others', () {
      const config = LocalLogRetentionConfig();
      final updated = config.copyWith(
        maxLogCount: 1000,
        maxLogAge: const Duration(days: 7),
      );

      expect(updated.maxLogCount, equals(1000));
      expect(updated.maxLogAge, equals(const Duration(days: 7)));
      expect(updated.writeFlushInterval, equals(const Duration(seconds: 1)));
    });

    test('equality and hashCode compare all fields', () {
      const a = LocalLogRetentionConfig(
        maxLogCount: 200,
        maxLogAge: Duration(days: 14),
        writeFlushInterval: Duration(milliseconds: 500),
      );
      const b = LocalLogRetentionConfig(
        maxLogCount: 200,
        maxLogAge: Duration(days: 14),
        writeFlushInterval: Duration(milliseconds: 500),
      );
      const c = LocalLogRetentionConfig(maxLogCount: 300);

      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(c)));
    });

    test('toString includes field values', () {
      const config = LocalLogRetentionConfig(
        maxLogCount: 123,
        maxLogAge: Duration(days: 10),
        writeFlushInterval: Duration(seconds: 2),
      );

      final str = config.toString();
      expect(str, contains('123'));
      expect(str, contains(const Duration(days: 10).toString()));
      expect(str, contains(const Duration(seconds: 2).toString()));
    });
  });
}
