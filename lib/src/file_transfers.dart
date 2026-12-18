import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter_downloader/flutter_downloader.dart';

///
const _portName = 'media_downloads/files';

/// The worker runs outside the application isolate, including in release builds.
@pragma('vm:entry-point')
void _receive(String id, int status, int progress) =>
    IsolateNameServer.lookupPortByName(_portName)?.send([id, status, progress]);

/// Serializes receipts and callbacks so even a very small file can finish
/// before enqueue returns without losing its completion event.
final class FileTransfers {
  ///
  FileTransfers(this._event, this._error);

  ///
  final Future<void> Function(
    String,
    int?, {
    required bool complete,
    required bool failed,
  })
  _event;

  ///
  final void Function(String) _error;

  ///
  ReceivePort? _port;

  ///
  Future<void> _tail = Future.value();

  ///
  Future<T> ordered<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>(
      (_) {},
      onError: (Object error) {
        _error('File transfer failed: ${error.runtimeType}');
      },
    );
    return result;
  }

  ///
  Future<void> prepare(Set<String> pending) async {
    if (_port != null) return;
    if (!FlutterDownloader.initialized) await FlutterDownloader.initialize();
    final port = ReceivePort();
    if (!IsolateNameServer.registerPortWithName(port.sendPort, _portName)) {
      port.close();
      throw StateError('Only one active download manager is supported');
    }
    _port = port;
    port.listen((message) {
      if (message case [final String id, final int status, final int percent]) {
        if (status < 0 || status >= DownloadTaskStatus.values.length) return;
        unawaited(
          ordered(
            () => _handle(id, DownloadTaskStatus.fromInt(status), percent),
          ),
        );
      }
    });
    await FlutterDownloader.registerCallback(_receive, step: 1);
    if (pending.isEmpty) return;
    await ordered(() async {
      final tasks = await FlutterDownloader.loadTasks();
      if (tasks == null) return;
      for (final task in tasks) {
        if (pending.remove(task.taskId))
          await _handle(task.taskId, task.status, task.progress);
      }
      for (final missing in pending) {
        await _handle(missing, DownloadTaskStatus.undefined, 0);
      }
    });
  }

  ///
  Future<void> _handle(
    String id,
    DownloadTaskStatus status,
    int percent,
  ) async {
    if (status == DownloadTaskStatus.enqueued ||
        status == DownloadTaskStatus.paused)
      return;
    await _event(
      id,
      status == DownloadTaskStatus.running ? percent : null,
      complete: status == DownloadTaskStatus.complete,
      failed:
          status == DownloadTaskStatus.failed ||
          status == DownloadTaskStatus.undefined,
    );
  }

  ///
  bool _valid(String name) =>
      name.isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !name.contains('/') &&
      !name.contains('\\') &&
      !name.contains('\x00');

  ///
  String? path(Directory directory, String name) {
    if (!_valid(name)) return null;
    final file = File('${directory.path}/$name');
    return file.existsSync() ? file.path : null;
  }

  ///
  Future<String> enqueue(
    Directory directory,
    String url,
    String name,
    Map<String, String> headers,
  ) async {
    if (!_valid(name) || Uri.tryParse(url)?.host.isNotEmpty != true)
      throw ArgumentError('file');
    await directory.create(recursive: true);
    final id = await FlutterDownloader.enqueue(
      url: url,
      headers: headers,
      savedDir: directory.path,
      fileName: name,
      showNotification: false,
      openFileFromNotification: false,
    );
    if (id == null || id.isEmpty) throw StateError('enqueue');
    return id;
  }

  ///
  Future<void> remove(String id, {required bool delete}) async {
    try {
      if (delete) await FlutterDownloader.cancel(taskId: id);
    } catch (error) {
      _error('File cancellation failed: ${error.runtimeType}');
    }
    try {
      await FlutterDownloader.remove(taskId: id, shouldDeleteContent: delete);
    } catch (error) {
      _error('File removal failed: ${error.runtimeType}');
    }
  }

  ///
  Future<void> deleteDirectory(Directory directory) async {
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
    } catch (error) {
      _error('Directory removal failed: ${error.runtimeType}');
    }
  }

  ///
  void dispose() {
    if (_port == null) return;
    IsolateNameServer.removePortNameMapping(_portName);
    _port?.close();
    _port = null;
  }
}
