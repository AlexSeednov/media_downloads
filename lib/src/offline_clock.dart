import 'dart:async';
import 'dart:math';

import 'package:flutter/services.dart';

/// UTC and elapsed milliseconds, plus a boot counter where available.
typedef ClockReading = ({int wall, int? elapsed, int? boot});

/// Persist one checkpoint per file. Only an online approval sets [checkedAt].
final class OfflineCheckpoint {
  ///
  const OfflineCheckpoint({
    required this.checkedAt,
    this.utc,
    this.wall,
    this.elapsed,
    this.boot,
    this.blocked = false,
  });

  ///
  final int? checkedAt;

  ///
  final int? utc;

  ///
  final int? wall;

  ///
  final int? elapsed;

  ///
  final int? boot;

  ///
  final bool blocked;
}

/// Duration.zero disables only the local deadline. The native license and
/// application entitlement remain independent.
final class OfflineAccessPolicy {
  ///
  OfflineAccessPolicy({required this.lifetime, required this.tolerance}) {
    if (lifetime.isNegative || lifetime.inMicroseconds % 1000 != 0) {
      throw ArgumentError.value(lifetime, 'lifetime');
    }
    if (tolerance.isNegative) throw ArgumentError.value(tolerance, 'tolerance');
  }

  ///
  final Duration lifetime;

  ///
  final Duration tolerance;

  ///
  DateTime? deadline(int? checkedAt) =>
      checkedAt == null || lifetime == Duration.zero
      ? null
      : DateTime.fromMillisecondsSinceEpoch(
          checkedAt,
          isUtc: true,
        ).add(lifetime);

  /// Null means unlimited. An unverified item never grants access.
  Duration? remaining(OfflineCheckpoint item) {
    final checked = item.checkedAt;
    if (checked == null || item.blocked) return Duration.zero;
    if (lifetime == Duration.zero) return null;
    final spent = max(0, (item.utc ?? checked) - checked);
    return Duration(milliseconds: max(0, lifetime.inMilliseconds - spent));
  }

  /// The wall-clock reference advances by monotonic ticks to prevent
  /// accumulating small clock changes between offline opens.
  OfflineCheckpoint advance(OfflineCheckpoint item, ClockReading sample) {
    if (lifetime == Duration.zero) return item;
    final toleranceMs = tolerance.inMilliseconds;
    final last = item.utc ?? item.checkedAt;
    final wall = item.wall ?? item.checkedAt;
    final before = item.elapsed;
    final elapsed = sample.elapsed;
    final wallDelta = sample.wall - (wall ?? sample.wall);
    final reboot =
        before != null &&
        elapsed != null &&
        (elapsed < before ||
            (sample.boot != null &&
                item.boot != null &&
                sample.boot != item.boot));
    final sameBoot = before != null && elapsed != null && !reboot;
    final tickDelta = sameBoot ? elapsed - before : 0;
    final suspicious =
        item.blocked ||
        last == null ||
        item.checkedAt == null ||
        elapsed == null ||
        wall == null ||
        wallDelta < -toleranceMs ||
        (sameBoot && (wallDelta - tickDelta).abs() > toleranceMs) ||
        (reboot && wallDelta + toleranceMs < elapsed);
    final delta = sameBoot ? tickDelta : max(0, wallDelta);
    final utc = (last ?? sample.wall) + delta;
    return OfflineCheckpoint(
      checkedAt: item.checkedAt,
      utc: utc,
      wall: sameBoot && wall != null ? wall + tickDelta : sample.wall,
      elapsed: elapsed,
      boot: sample.boot ?? (sameBoot ? item.boot : null),
      blocked:
          suspicious ||
          utc - (item.checkedAt ?? utc) >= lifetime.inMilliseconds,
    );
  }
}

/// One per engine. Synchronization alone never renews any file.
final class OfflineClock {
  ///
  OfflineClock({this.onError});

  ///
  final void Function(String)? onError;

  ///
  static const _channel = MethodChannel('media_downloads/clock');

  ///
  ({int utc, int elapsed})? _server;

  ///
  Future<ClockReading> read() async {
    Map<String, int?>? data;
    // При холодном запуске платформа может ещё создавать видеослой.
    // Единичная задержка канала не доказывает перевод часов.
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        data = await _channel
            .invokeMapMethod<String, int?>('clock')
            .timeout(const Duration(seconds: 2));
        if (data?['elapsed'] != null) break;
      } on TimeoutException {
        if (attempt == 1) onError?.call('Offline clock timeout');
      } catch (error) {
        onError?.call('Offline clock unavailable: ${error.runtimeType}');
        break;
      }
    }
    return (
      wall: DateTime.timestamp().millisecondsSinceEpoch,
      elapsed: data?['elapsed'],
      boot: data?['boot'],
    );
  }

  /// Приходит только от HTTPS API приложения. Сама синхронизация
  /// не продлевает доступ и не отменяет запрет конкретного урока.
  Future<void> synchronize(DateTime serverUtc) async {
    final sample = await read();
    final elapsed = sample.elapsed;
    if (elapsed != null) {
      _server = (utc: serverUtc.millisecondsSinceEpoch, elapsed: elapsed);
    }
  }

  /// Call after a successful download or online entitlement check.
  Future<OfflineCheckpoint> confirm() async {
    final sample = await read();
    final anchor = _server;
    final delta = (sample.elapsed ?? -1) - (anchor?.elapsed ?? 0);
    final utc = anchor != null && delta >= 0 ? anchor.utc + delta : sample.wall;
    return OfflineCheckpoint(
      checkedAt: utc,
      utc: utc,
      wall: sample.wall,
      elapsed: sample.elapsed,
      boot: sample.boot,
    );
  }
}
