import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/init.dart';

void main() {
  test('warns once per reason, demotes repeats, and re-warns after reset', () {
    final log = RealtimeUnavailableLog();
    const denied = 'Mercury HTTP request failed (403)';

    final first = log.describe(denied, statusCode: 403);
    expect(first.warn, isTrue);
    expect(first.message, contains('Real-time connection unavailable: $denied'));
    expect(first.message, contains('spark:all'));

    final repeat = log.describe(denied, statusCode: 403);
    expect(repeat.warn, isFalse);
    expect(repeat.message, first.message);

    final other = log.describe('TimeoutException');
    expect(other.warn, isTrue);
    expect(other.message, isNot(contains('spark:all')));

    log.reset();
    expect(log.describe(denied).warn, isTrue);
  });
}
