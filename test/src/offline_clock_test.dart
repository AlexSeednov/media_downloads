import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_downloads/media_downloads.dart';

///
void main() {
  const item = OfflineCheckpoint(
    checkedAt: 100,
    utc: 100,
    wall: 100,
    elapsed: 50,
    boot: 1,
  );

  test('Zero disables only the time limit of a confirmed item', () {
    final policy = OfflineAccessPolicy(
      lifetime: Duration.zero,
      tolerance: Duration.zero,
    );
    final next = policy.advance(item, (wall: 0, elapsed: null, boot: null));
    check(policy.deadline(item.checkedAt)).isNull();
    check(policy.remaining(next)).isNull();
    check(
      policy.remaining(const OfflineCheckpoint(checkedAt: null)),
    ).equals(Duration.zero);
    check(
      policy.remaining(const OfflineCheckpoint(checkedAt: 100, blocked: true)),
    ).equals(Duration.zero);
  });

  test('Independent expiries are exact down to a millisecond', () {
    final policy = OfflineAccessPolicy(
      lifetime: const Duration(seconds: 1),
      tolerance: Duration.zero,
    );
    final next = policy.advance(item, (wall: 1099, elapsed: 1049, boot: 1));
    check(policy.remaining(next)).equals(const Duration(milliseconds: 1));
    final last = policy.advance(next, (wall: 1100, elapsed: 1050, boot: 1));
    check(last.blocked).isTrue();
    check(policy.remaining(last)).equals(Duration.zero);
    check(policy.remaining(item)).equals(const Duration(seconds: 1));
  });

  test('A negative or unrepresentable duration is never unlimited', () {
    for (final duration in [
      const Duration(milliseconds: -1),
      const Duration(microseconds: 1),
    ]) {
      expect(
        () => OfflineAccessPolicy(lifetime: duration, tolerance: Duration.zero),
        throwsArgumentError,
      );
    }
  });
}
