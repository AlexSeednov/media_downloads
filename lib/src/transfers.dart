import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'enum/package_status_enum.dart';
import 'file_transfers.dart';

/// URLs are used for one request and never included in a stored entry.
final class OfflineLicense {
  ///
  const OfflineLicense({
    required this.manifest,
    required this.license,
    required this.deadline,
    this.certificate,
  });

  ///
  final Uri manifest;

  ///
  final Uri license;

  ///
  final Uri? certificate;

  /// Expiry expressed in the device clock.
  final DateTime deadline;

  ///
  bool get usable =>
      deadline.isAfter(DateTime.now()) &&
      [
        manifest,
        license,
        ?certificate,
      ].every((uri) => uri.isScheme('https') && uri.host.isNotEmpty);
}

/// One transfer per stable key. A protected source never falls back to a file.
sealed class DownloadSource {
  ///
  const DownloadSource();
}

/// The host must provide a dedicated directory for each key.
final class FileDownload extends DownloadSource {
  ///
  const FileDownload(this.url, this.name, {this.headers = const {}});

  ///
  final String url;

  ///
  final String name;

  ///
  final Map<String, String> headers;
}

/// The configuration is requested when this job reaches the front of the queue.
final class ProtectedDownload extends DownloadSource {
  ///
  const ProtectedDownload(this.packageId, this.resolve, {this.displayTitle});

  ///
  final String packageId;

  /// User-visible title for iOS downloads. Missing or blank titles use the app
  /// name. The title is independent of the storage key and license.
  final String? displayTitle;

  ///
  final Future<OfflineLicense?> Function() resolve;
}

/// The host owns the storage schema and supplies immutable metadata.
final class DownloadEntry<K extends Object, M> {
  ///
  const DownloadEntry({
    required this.key,
    required this.metadata,
    required this.taskId,
    this.name = '',
    this.packageId,
    this.bytes,
  });

  ///
  final K key;

  ///
  final M metadata;

  ///
  final String taskId;

  ///
  final String name;

  ///
  final String? packageId;

  ///
  final int? bytes;
}

/// A single coordinator for both transports. A host can keep its existing
/// database and reattach background jobs by passing pending entries to prepare.
final class MediaDownloads<K extends Object, M> {
  ///
  MediaDownloads({
    required this.directory,
    required this.accepts,
    required this.save,
    required this.savePending,
    required this.clearPending,
    required this.onProgress,
    required this.onComplete,
    required this.onCanceled,
    required this.onFileError,
    required this.onError,
    this.onInfo,
    this.streamingLicense,
  });

  ///
  final Directory Function(K) directory;

  /// Rechecked after asynchronous work, including a change of account.
  final bool Function(M) accepts;

  /// Check [isCurrent] immediately before writing to the host database.
  final Future<void> Function(DownloadEntry<K, M>, bool Function() isCurrent)
  save;

  ///
  final Future<void> Function(DownloadEntry<K, M>) savePending;

  ///
  final Future<void> Function(K) clearPending;

  ///
  final void Function(K, double) onProgress;

  ///
  final void Function(K) onComplete;

  ///
  final void Function(K) onCanceled;

  /// Background file failures can arrive long after the enqueue call returns.
  final void Function(K) onFileError;

  ///
  final void Function(String) onError;

  ///
  final void Function(String)? onInfo;

  /// The host verifies ownership before returning fresh FairPlay credentials.
  final Future<OfflineLicense?> Function(String)? streamingLicense;

  ///
  static const _channel = MethodChannel('media_downloads/drm');

  ///
  final _jobs = <K, _Job<K, M>>{};

  ///
  late final _files = FileTransfers(_fileEvent, onError);

  ///
  Future<void> _queue = Future.value();

  ///
  int _revision = 0;

  ///
  int _generation = 0;

  ///
  bool _prepared = false;

  ///
  Iterable<K> get pending => _jobs.keys;

  ///
  double? progress(K key) => _jobs[key]?.progress;

  ///
  Future<void> prepare({
    Iterable<DownloadEntry<K, M>> pending = const [],
  }) async {
    if (_prepared) return;
    _channel.setMethodCallHandler(_handle);
    for (final item in pending) {
      if (item.packageId != null) continue;
      _jobs[item.key] = _Job(item.key, item.metadata, ++_revision)..file = item;
    }
    try {
      if (_jobs.isNotEmpty) {
        await _files.prepare(
          _jobs.values.map((job) => job.file!.taskId).toSet(),
        );
      }
      _prepared = true;
    } catch (_) {
      _channel.setMethodCallHandler(null);
      _files.dispose();
      _jobs.clear();
      rethrow;
    }
  }

  /// Zero means confirmed absence. Never discard a download on a null result.
  Future<int?> packageSize(String id) async {
    try {
      return await _channel.invokeMethod<int>('status', id);
    } catch (error) {
      _failure('status', error);
      return null;
    }
  }

  /// Check local media before playback without starting a network request.
  Future<PackageStatusEnum> inspectPackage(String id) async {
    try {
      final status = await _channel.invokeMethod<String>('inspect', id);
      return PackageStatusEnum.values.asNameMap()[status] ??
          PackageStatusEnum.unavailable;
    } catch (error) {
      _failure('inspect', error);
      return PackageStatusEnum.unavailable;
    }
  }

  ///
  Future<Object?> _handle(MethodCall call) async {
    final data = call.arguments;
    if (call.method == 'streamingFairPlay' && data is String) {
      final before = _generation;
      try {
        final config = await streamingLicense
            ?.call(data)
            .timeout(const Duration(seconds: 8));
        if (before != _generation ||
            config == null ||
            !config.usable ||
            config.certificate == null)
          return null;
        return {
          'license': config.license.toString(),
          'certificate': config.certificate.toString(),
        };
      } catch (error) {
        _failure('streaming', error);
      }
    } else if (call.method == 'progress' && data is Map) {
      final job = _jobs.values
          .where((j) => j.id == data['id'] && j.packageId != null)
          .firstOrNull;
      final value = data['progress'];
      if (job != null && value is num) _progress(job, value.toDouble());
    }
    return null;
  }

  ///
  void _progress(_Job<K, M> job, double value) {
    if (!value.isFinite || value <= job.progress || _jobs[job.key] != job)
      return;
    job.progress = value.clamp(0.0, 1.0);
    onProgress(job.key, job.progress);
  }

  /// Returns after enqueue for background files and after commit for protected
  /// packages. Cancellation is reported separately and never as a failed license.
  Future<bool> start({
    required K key,
    required M metadata,
    required DownloadSource source,
  }) async {
    if (!_prepared || !accepts(metadata)) return false;
    if (_jobs.containsKey(key)) return true;
    final job = _Job<K, M>(key, metadata, ++_revision);
    _jobs[key] = job;
    onProgress(key, 0);
    switch (source) {
      case FileDownload():
        return _files.ordered(() async {
          if (_jobs[key] != job) return true;
          try {
            await _files.prepare(<String>{});
            if (_jobs[key] != job) return true;
            final id = await _files.enqueue(
              directory(key),
              source.url,
              source.name,
              source.headers,
            );
            if (_jobs[key] != job) {
              await _files.remove(id, delete: true);
              return true;
            }
            final entry = DownloadEntry(
              key: key,
              metadata: metadata,
              taskId: id,
              name: source.name,
            );
            job.file = entry;
            if (!accepts(metadata)) throw StateError('session');
            await savePending(entry);
            return true;
          } catch (error) {
            _failure('enqueue', error);
            await _finishFile(job, failed: true);
            return false;
          }
        });
      case ProtectedDownload():
        job.packageId = source.packageId;
        final previous = _queue;
        final done = Completer<void>();
        _queue = done.future;
        try {
          await previous;
          if (_jobs[key] != job) return true;
          return await _protected(job, source);
        } finally {
          done.complete();
        }
    }
  }

  ///
  Future<bool> _protected(_Job<K, M> job, ProtectedDownload source) async {
    final key = job.key;
    final id = source.packageId;
    var stage = 'device';
    var started = false;
    try {
      if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
        throw ArgumentError('packageId');
      }
      final supported = await _channel.invokeMethod<bool>('check');
      if (_jobs[key] != job) return true;
      if (supported != true) throw PlatformException(code: 'unsupported');
      onInfo?.call('DRM download device check passed');
      stage = 'configuration';
      if (!accepts(job.metadata)) throw StateError('session');
      final config = await source.resolve();
      if (_jobs[key] != job) return true;
      if (config == null || !config.usable || !accepts(job.metadata)) {
        throw PlatformException(code: 'unavailable');
      }
      stage = 'license and download';
      final title = source.displayTitle?.trim();
      started = true;
      final int? bytes;
      try {
        bytes = await _channel.invokeMethod<int>('download', {
          'id': job.id,
          'video': id,
          if (title != null && title.isNotEmpty) 'title': title,
          'manifest': config.manifest.toString(),
          'license': config.license.toString(),
          'certificate': ?config.certificate?.toString(),
        });
      } on PlatformException catch (error) {
        if (error.code != 'user_cancelled') rethrow;
        // iOS already removed the partial asset and its key. A canceled
        // transfer was accepted, but only onComplete signals a saved file.
        if (_jobs[key] == job) {
          _jobs.remove(key);
          onCanceled(key);
        }
        return true;
      }
      if (_jobs[key] != job) return true;
      if (bytes == null || bytes <= 0) throw StateError('incomplete');
      stage = 'save';
      await _commit(
        job,
        DownloadEntry(
          key: key,
          metadata: job.metadata,
          taskId: id,
          packageId: id,
          bytes: bytes,
        ),
      );
      return true;
    } catch (error) {
      if (_jobs[key] != job) return true;
      _failure(stage, error);
      if (started) await _erase(id);
      if (_jobs[key] == job) {
        _jobs.remove(key);
        onCanceled(key);
      }
      return false;
    }
  }

  ///
  Future<void> _commit(_Job<K, M> job, DownloadEntry<K, M> entry) async {
    bool current() => _jobs[job.key] == job && accepts(entry.metadata);
    if (!current()) throw StateError('session');
    await save(entry, current);
    if (_jobs[job.key] != job) return;
    if (!current()) throw StateError('session');
    _jobs.remove(job.key);
    onComplete(job.key);
  }

  ///
  Future<void> _fileEvent(
    String id,
    int? percent, {
    required bool complete,
    required bool failed,
  }) async {
    final job = _jobs.values.where((job) => job.file?.taskId == id).firstOrNull;
    if (job == null) return;
    if (percent != null) {
      _progress(job, percent / 100);
      return;
    }
    if (!complete) return _finishFile(job, failed: failed);
    try {
      final file = job.file!;
      if (path(job.key, file.name) == null) throw StateError('missing');
      await _commit(job, file);
      await _files.remove(id, delete: false);
      await clearPending(job.key);
    } catch (error) {
      _failure('file commit', error);
      await _finishFile(job, failed: true);
    }
  }

  ///
  Future<void> _finishFile(_Job<K, M> job, {required bool failed}) async {
    if (_jobs[job.key] != job) return;
    _jobs.remove(job.key);
    try {
      if (job.file case final entry?)
        await _files.remove(entry.taskId, delete: true);
      await clearPending(job.key);
    } finally {
      onCanceled(job.key);
      if (failed) onFileError(job.key);
    }
  }

  ///
  String? path(K key, String name) => _files.path(directory(key), name);

  ///
  Future<void> cancel(K key) async {
    final job = _jobs.remove(key);
    if (job == null) return;
    try {
      if (job.packageId case final id?) {
        await _erase(id);
      } else {
        await _files.ordered(() async {
          if (job.file case final entry?)
            await _files.remove(entry.taskId, delete: true);
          await clearPending(key);
        });
      }
    } finally {
      onCanceled(key);
    }
  }

  /// Each file must have its own directory. Protected packages are addressed by ID.
  Future<void> remove(K key, {String? packageId}) async {
    final active = _jobs[key]?.packageId;
    await cancel(key);
    if (packageId != null) {
      if (active != packageId) await _erase(packageId);
    } else if (active == null) {
      await _files.deleteDirectory(directory(key));
    }
  }

  ///
  Future<void> _erase(String id) async {
    _generation++;
    try {
      await _channel.invokeMethod<void>('remove', id);
    } catch (error) {
      _failure('remove', error);
    }
  }

  /// Includes orphaned protected packages whose metadata was never committed.
  Future<void> removeAll({required Directory fileRoot}) async {
    _generation++;
    final jobs = _jobs.values.toList();
    _jobs.clear();
    for (final job in jobs) {
      onCanceled(job.key);
    }
    try {
      await _channel.invokeMethod<void>('removeAll');
    } catch (error) {
      _failure('removeAll', error);
    }
    await _files.ordered(() async {
      for (final job in jobs) {
        if (job.file case final entry?)
          await _files.remove(entry.taskId, delete: true);
      }
      await _files.deleteDirectory(fileRoot);
    });
  }

  ///
  Future<void> dispose() async {
    if (!_prepared) return;
    _prepared = false;
    _generation++;
    _channel.setMethodCallHandler(null);
    await Future.wait(_jobs.keys.toList().map(cancel));
    _files.dispose();
  }

  ///
  void _failure(String stage, Object error) {
    final reason =
        error is PlatformException &&
            error.code.length <= 120 &&
            RegExp(
              r'^[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+){0,3}$',
            ).hasMatch(error.code)
        ? error.code
        : error.runtimeType;
    onError('Download failed, stage=$stage, reason=$reason');
  }
}

/// No signed URL is retained by the job registry.
final class _Job<K extends Object, M> {
  ///
  _Job(this.key, this.metadata, this.id);

  ///
  final K key;

  ///
  final M metadata;

  ///
  final int id;

  ///
  DownloadEntry<K, M>? file;

  ///
  String? packageId;

  ///
  double progress = 0;
}
