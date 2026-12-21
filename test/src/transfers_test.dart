import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:checks/checks.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_downloads/media_downloads.dart';

///
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const files = MethodChannel('vn.hunghd/downloader');
  const protected = MethodChannel('media_downloads/drm');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root;
  late MediaDownloads<String, int> manager;
  late List<String> history;
  late List<DownloadEntry<String, int>> saved;
  late List<Map<String, Object>> outstanding;
  late Completer<void> committed;
  late Completer<void> cleared;
  late Completer<int> downloaded;
  late Completer<void> started;
  late Map<Object?, Object?> downloadArguments;
  late int owner;

  ///
  Directory folder(String key) => Directory('${root.path}/$key');

  ///
  Future<OfflineLicense> resolve() async => OfflineLicense(
    manifest: Uri.https('media.invalid', '/index.mpd'),
    license: Uri.https('media.invalid', '/license'),
    deadline: DateTime.now().add(const Duration(minutes: 10)),
  );

  setUp(() async {
    owner = 1;
    root = await Directory.systemTemp.createTemp('media_downloads_test');
    committed = Completer<void>();
    cleared = Completer<void>();
    started = Completer<void>();
    downloaded = Completer<int>();
    saved = [];
    outstanding = [];
    history = [];
    messenger.setMockMethodCallHandler(files, (call) async {
      history.add(call.method);
      if (call.method == 'loadTasks') return outstanding;
      if (call.method == 'enqueue') {
        final args = call.arguments as Map;
        final file = File("${args['saved_dir']}/${args['file_name']}");
        await file.writeAsBytes([1, 2, 3]);
        final port = IsolateNameServer.lookupPortByName(
          'media_downloads/files',
        )!;
        port.send(['task', 2, 60]);
        port.send(['task', 2, 40]);
        port.send(['task', 3, 100]);
        await pumpEventQueue();
        return 'task';
      }
      return null;
    });
    messenger.setMockMethodCallHandler(protected, (call) async {
      history.add(call.method);
      if (call.method == 'check') return true;
      if (call.method == 'download') {
        downloadArguments = call.arguments as Map<Object?, Object?>;
        started.complete();
        return downloaded.future;
      }
      return null;
    });
    manager = MediaDownloads<String, int>(
      directory: folder,
      accepts: (user) => user == owner,
      save: (entry, current) async {
        if (current()) saved.add(entry);
      },
      savePending: (entry) async => history.add('pending'),
      clearPending: (key) async {
        history.add('clear');
        if (!cleared.isCompleted) cleared.complete();
      },
      onProgress: (key, value) => history.add('progress:$value'),
      onComplete: (key) {
        history.add('complete');
        committed.complete();
      },
      onCanceled: (key) => history.add('canceled'),
      onFileError: (key) => history.add('fileError'),
      onError: (reason) => history.add('error'),
    );
  });

  tearDown(() async {
    await manager.dispose();
    messenger.setMockMethodCallHandler(files, null);
    messenger.setMockMethodCallHandler(protected, null);
    if (root.existsSync()) await root.delete(recursive: true);
  });

  test(
    'Early file callbacks commit once and progress never goes back',
    () async {
      await manager.prepare();
      final accepted = await manager.start(
        key: 'a',
        metadata: 1,
        source: const FileDownload('https://media.invalid/file', 'audio.mp4'),
      );
      check(accepted).isTrue();
      await cleared.future.timeout(const Duration(seconds: 3));
      check(saved.single.taskId).equals('task');
      check(saved.single.packageId).isNull();
      check(history.indexOf('pending') < history.indexOf('complete')).isTrue();
      check(
        history.where((e) => e.startsWith('progress:')),
      ).deepEquals(['progress:0.0', 'progress:0.6']);
      check(manager.path('a', 'audio.mp4')).isNotNull();
      await manager.remove('a');
      check(manager.path('a', 'audio.mp4')).isNull();
    },
  );

  test(
    'Inspection never converts unknown results into missing media',
    () async {
      for (final state in PackageStatusEnum.values) {
        messenger.setMockMethodCallHandler(protected, (call) async {
          check(call.method).equals('inspect');
          check(call.arguments).equals('lesson');
          return state.name;
        });
        check(await manager.inspectPackage('lesson')).equals(state);
      }
      for (final result in ['unknown', null]) {
        messenger.setMockMethodCallHandler(protected, (_) async => result);
        check(
          await manager.inspectPackage('lesson'),
        ).equals(PackageStatusEnum.unavailable);
      }
      messenger.setMockMethodCallHandler(
        protected,
        (_) async => throw PlatformException(code: 'io'),
      );
      check(
        await manager.inspectPackage('lesson'),
      ).equals(PackageStatusEnum.unavailable);
      check(await manager.packageSize('lesson')).isNull();
    },
  );

  test(
    'A completed background file is restored without a new request',
    () async {
      await folder('a').create();
      await File('${folder('a').path}/one.mp4').writeAsBytes([2]);
      outstanding.add({
        'task_id': 'recovered',
        'status': 3,
        'progress': 100,
        'url': 'https://media.invalid/one',
        'file_name': 'one.mp4',
        'saved_dir': folder('a').path,
        'time_created': 1,
      });
      await manager.prepare(
        pending: const [
          DownloadEntry(
            key: 'a',
            metadata: 1,
            taskId: 'recovered',
            name: 'one.mp4',
          ),
        ],
      );
      check(saved.single.taskId).equals('recovered');
      check(history.contains('enqueue')).isFalse();
      check(manager.pending).isEmpty();
    },
  );

  test('A missing background task cannot leave an endless spinner', () async {
    await manager.prepare(
      pending: const [
        DownloadEntry(
          key: 'a',
          metadata: 1,
          taskId: 'missing',
          name: 'one.mp4',
        ),
      ],
    );
    check(manager.pending).isEmpty();
    check(history.contains('fileError')).isTrue();
    check(saved).isEmpty();
  });

  test('A relative file escape never reaches the worker', () async {
    await manager.prepare();
    check(
      await manager.start(
        key: 'a',
        metadata: 1,
        source: const FileDownload('https://media.invalid/file', '../one.mp4'),
      ),
    ).isFalse();
    check(history.contains('enqueue')).isFalse();
    check(manager.pending).isEmpty();
  });

  for (final title in ['  Chapter 2 — Evening  ', '   ', null]) {
    test('Protected title is separate from the package ID ($title)', () async {
      await manager.prepare();
      downloaded.complete(100);
      final ok = await manager.start(
        key: 'a',
        metadata: 1,
        source: ProtectedDownload('stable_id', resolve, displayTitle: title),
      );
      check(ok).isTrue();
      check(downloadArguments['video']).equals('stable_id');
      if (title == null || title.trim().isEmpty) {
        check(downloadArguments.containsKey('title')).isFalse();
      } else {
        check(downloadArguments['title']).equals('Chapter 2 — Evening');
      }
      check(saved.single.packageId).equals('stable_id');
      check(saved.single.taskId).equals('stable_id');
    });
  }

  test('Live Activity cancellation clears progress and allows retry', () async {
    await manager.prepare();

    ///
    Future<bool> start() => manager.start(
      key: 'a',
      metadata: 1,
      source: ProtectedDownload('aa', resolve),
    );

    final first = start();
    await started.future;
    downloaded.completeError(PlatformException(code: 'user_cancelled'));
    check(await first).isTrue();
    check(manager.progress('a')).isNull();
    check(manager.pending).isEmpty();
    check(saved).isEmpty();
    check(history.where((event) => event == 'canceled')).length.equals(1);
    check(history.contains('complete')).isFalse();
    check(history.contains('error')).isFalse();
    check(history.contains('fileError')).isFalse();

    started = Completer<void>();
    downloaded = Completer<int>()..complete(80);
    check(await start()).isTrue();
    check(saved.single.packageId).equals('aa');
    check(history.last).equals('complete');
  });

  test(
    'A transfer error still reports failure and removes the package',
    () async {
      await manager.prepare();
      final result = manager.start(
        key: 'a',
        metadata: 1,
        source: ProtectedDownload('aa', resolve),
      );
      await started.future;
      downloaded.completeError(PlatformException(code: 'transfer_-1009'));
      check(await result).isFalse();
      check(history.contains('error')).isTrue();
      check(history.contains('remove')).isTrue();
      check(manager.pending).isEmpty();
      check(saved).isEmpty();
    },
  );

  test(
    'Protected queue skips a canceled item and ignores another account',
    () async {
      await manager.prepare();
      final first = manager.start(
        key: 'a',
        metadata: 1,
        source: ProtectedDownload('aa', resolve),
      );
      await started.future;
      final second = manager.start(
        key: 'b',
        metadata: 1,
        source: ProtectedDownload('bb', resolve),
      );
      await manager.cancel('b');
      owner = 2;
      downloaded.complete(100);
      check(await first).isFalse();
      await second;
      check(saved).isEmpty();
      check(history.where((e) => e == 'download')).length.equals(1);
      check(history.contains('enqueue')).isFalse();
      check(manager.pending).isEmpty();
    },
  );

  test('Logout cancels late completion and clears both transports', () async {
    await manager.prepare();
    final result = manager.start(
      key: 'a',
      metadata: 1,
      source: ProtectedDownload('aa', resolve),
    );
    await started.future;
    await manager.removeAll(fileRoot: root);
    downloaded.complete(100);
    await result;
    check(history.contains('removeAll')).isTrue();
    check(root.existsSync()).isFalse();
    check(saved).isEmpty();
    check(committed.isCompleted).isFalse();
  });
}
