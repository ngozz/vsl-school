import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vsl_school/services/download_service.dart';

/// Records what is enqueued and cancelled; the tests play the native side.
class _FakeDownloader extends Fake implements FileDownloader {
  final StreamController<TaskUpdate> _updates = StreamController();
  final Completer<void> startGate = Completer<void>();
  final List<Task> enqueued = [];
  final List<String> cancelled = [];
  final List<Task> native = [];

  @override
  final _FakeDatabase database = _FakeDatabase();

  @override
  Stream<TaskUpdate> get updates => _updates.stream;

  @override
  Future<List<(String, String)>> configure({
    dynamic globalConfig,
    dynamic androidConfig,
    dynamic iOSConfig,
    dynamic desktopConfig,
  }) async =>
      const [];

  @override
  Future<void> start({
    bool doTrackTasks = true,
    bool markDownloadedComplete = true,
    bool doRescheduleKilledTasks = true,
    bool autoCleanDatabase = false,
  }) =>
      startGate.future;

  @override
  Future<(List<Task>, List<Task>)> rescheduleKilledTasks() async =>
      (<Task>[], <Task>[]);

  @override
  Future<bool> enqueue(Task task) async {
    enqueued.add(task);
    native.add(task);
    return true;
  }

  @override
  Future<List<bool>> enqueueAll(Iterable<Task> tasks) async =>
      [for (final t in tasks) await enqueue(t)];

  @override
  Future<List<Task>> allTasks({
    String group = 'default',
    bool includeTasksWaitingToRetry = true,
    bool allGroups = false,
  }) async =>
      List.of(native);

  @override
  Future<bool> cancelTasksWithIds(Iterable<String> taskIds) async {
    for (final id in taskIds) {
      cancelled.add(id);
      for (final t in native.where((t) => t.taskId == id).toList()) {
        native.remove(t);
        _updates.add(TaskStatusUpdate(t, TaskStatus.canceled));
      }
    }
    return true;
  }

  void status(Task t, TaskStatus s) {
    if (s.isFinalState) native.remove(t);
    _updates.add(TaskStatusUpdate(t, s));
  }

  /// The last task enqueued for [name].
  Task last(String name) =>
      enqueued.lastWhere((t) => t.filename == '$name.mp4');
  int count(String name) =>
      enqueued.where((t) => t.filename == '$name.mp4').length;
}

class _FakeDatabase extends Fake implements Database {
  @override
  void cleanUp({int? maxRecordCount, Duration? maxAge, bool autoClean = true}) {
  }

  @override
  Future<List<TaskRecord>> allRecords({String? group}) async => const [];

  @override
  Future<void> deleteRecordsWithIds(Iterable<String> taskIds) async {}
}

Map<String, dynamic> _entry(String name, String content) => {
      'n': name, // manifest
      'name': name, // sidecar
      'size': content.length,
      'sha256': sha256.convert(utf8.encode(content)).toString(),
    };

String _manifest(String version, Map<String, String> videos) => jsonEncode({
      'version': version,
      'lessons': {
        'L': [for (final e in videos.entries) _entry(e.key, e.value)],
      },
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late _FakeDownloader native;
  late DownloadService dl;
  var refreshes = 0;
  Future<void> Function()? onRefresh;

  String root() => '${dir.path}/videos';
  File main(String name) => File('${root()}/$name.mp4');
  File staged(String name) => File('${root()}/.staging/$name.mp4');

  void local(String name, String content) {
    main(name)
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
    File('${root()}/$name.meta')
        .writeAsStringSync(jsonEncode(_entry(name, content)));
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('vsl_dl_');
    native = _FakeDownloader();
    refreshes = 0;
    onRefresh = null;
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> open(Map<String, String> catalog,
      {String version = '2026-01-01T00:00:00Z', bool started = true}) async {
    dl = DownloadService(
      downloader: native,
      supportDirectory: () async => dir,
      bundledManifest: () async => _manifest(version, catalog),
      supported: true,
      refreshManifest: () async {
        refreshes++;
        await onRefresh?.call();
      },
    );
    if (started) native.startGate.complete();
    await dl.initialize();
    if (started) await dl.started;
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 400 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue, reason: 'timed out');
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 50));

  /// The native side delivers [content] for the latest task of [name].
  void deliver(String name, String content) {
    final t = native.last(name);
    File('${dir.path}/${t.directory}/${t.filename}').writeAsStringSync(content);
    native.status(t, TaskStatus.complete);
  }

  List<VideoEntry> entries(Iterable<String> names) =>
      [for (final n in names) dl.entryFor(n)!];

  group('content update', () {
    test('the old copy stays until the new one is verified', () async {
      local('A', 'old');
      await open({'A': 'newer'});
      expect(dl.enqueueAll(entries(['A']), replace: true), 1);
      await settle();
      expect(native.last('A').directory, 'videos/.staging');
      expect(dl.hasPlayableLocal('A'), isTrue);
      expect(main('A').readAsStringSync(), 'old');
      expect(dl.busyBatchCount, 1);

      deliver('A', 'newer');
      await until(() => !dl.isBusy('A'));
      expect(main('A').readAsStringSync(), 'newer');
      expect(dl.hasPlayableLocal('A'), isTrue);
      expect(dl.downloadedEntry('A')!.sha256, dl.entryFor('A')!.sha256);
      expect(staged('A').existsSync(), isFalse);
      expect(dl.batchTotal, 0);
    });

    test('a failed or cancelled one leaves the old copy', () async {
      local('A', 'old');
      await open({'A': 'newer'});
      dl.enqueueAll(entries(['A']), replace: true);
      await settle();
      native.status(native.last('A'), TaskStatus.failed);
      await until(() => !dl.isBusy('A'));
      expect(main('A').readAsStringSync(), 'old');

      // Trying again still replaces.
      expect(dl.enqueueAll(entries(['A']), replace: true), 1);
      await settle();
      await dl.cancelBatch();
      await settle();
      expect(main('A').readAsStringSync(), 'old');
      expect(dl.hasPlayableLocal('A'), isTrue);
    });

    test('delete-all while one runs leaves nothing behind', () async {
      local('A', 'old');
      await open({'A': 'newer'});
      dl.enqueueAll(entries(['A']), replace: true);
      await settle();
      final task = native.last('A');
      expect(await dl.deleteAll(), 1);
      staged('A').writeAsStringSync('newer'); // it finished all the same
      native.status(task, TaskStatus.complete);
      await settle();
      expect(dl.downloadedCount, 0);
      expect(main('A').existsSync(), isFalse);
      expect(staged('A').existsSync(), isFalse);
    });
  });

  group('mismatch', () {
    test('refreshes the manifest once per batch, retries each file once',
        () async {
      await open({'A': 'aaa', 'B': 'bbb'});
      dl.enqueueAll(entries(['A', 'B']));
      await settle();
      deliver('A', 'zzz');
      deliver('B', 'yyy');
      await until(() => native.count('A') == 2 && native.count('B') == 2);
      expect(refreshes, 1);
      expect(dl.batchTotal, 2);
      deliver('A', 'aaa');
      deliver('B', 'yyy');
      await until(() => !dl.isBusy('A') && !dl.isBusy('B'));
      expect(refreshes, 1);
      expect(native.count('B'), 2);
      expect(dl.downloadedNames, {'A'});
      expect(staged('B').existsSync(), isFalse);
    });

    test('a cancel during the refresh frees the name at once', () async {
      await open({'A': 'aaa'});
      final gate = Completer<void>();
      onRefresh = () => gate.future;
      dl.enqueueAll(entries(['A']));
      await settle();
      deliver('A', 'zzz');
      await until(() => refreshes == 1);
      await dl.cancelBatch();
      expect(dl.isBusy('A'), isFalse);
      expect(dl.enqueueAll(entries(['A'])), 1);
      await settle();
      deliver('A', 'aaa');
      gate.complete();
      await until(() => dl.hasPlayableLocal('A'));
      expect(native.count('A'), 2);
      expect(dl.batchTotal, 0);
    });

    test('a file newer than the manifest passes after the refresh', () async {
      await open({'A': 'aaa'});
      onRefresh = () async {
        final raw = _manifest('2026-02-01T00:00:00Z', {'A': 'fresh'});
        await dl.adoptRemoteManifest(raw,
            Manifest.fromJson(jsonDecode(raw) as Map<String, dynamic>));
      };
      dl.enqueueAll(entries(['A']));
      await settle();
      deliver('A', 'fresh');
      await until(() => !dl.isBusy('A'));
      expect(native.count('A'), 1);
      expect(main('A').readAsStringSync(), 'fresh');
    });
  });

  group('requested lessons', () {
    final catalog = {for (var i = 0; i < 9; i++) 'V$i': 'video $i'};

    test('jump the app-side and the native queue', () async {
      await open(catalog);
      dl.enqueueAll(entries(catalog.keys));
      await settle();
      expect(native.enqueued, hasLength(3));
      dl.prioritize(['V7']); // beyond the three slots
      await settle();
      expect(native.enqueued, hasLength(4));
      final batch = native.last('V0').priority;
      expect(native.last('V7').priority, lessThan(batch));

      dl.didChangeAppLifecycleState(AppLifecycleState.paused);
      await settle();
      expect(dl.pendingBatchCount, 0);
      final old = native.last('V8');
      native.status(native.last('V0'), TaskStatus.running);
      await settle();
      dl.prioritize(['V0', 'V8']);
      await settle();
      expect(native.cancelled, [old.taskId]);
      expect(native.last('V8').priority, lessThan(batch));
      expect(native.count('V0'), 1); // running: left alone
      expect(dl.batchTotal, 9);
      expect(dl.busyBatchCount, 9);
      dl.didChangeAppLifecycleState(AppLifecycleState.resumed);
    });

    test('giving up returns batch videos and cancels the rest', () async {
      await open(catalog);
      dl.enqueueAll(entries(['V0', 'V1', 'V2', 'V3', 'V4', 'V5']));
      await settle();
      final lesson = ['V4', 'V5', 'V8'];
      final keep = dl.inFlight(lesson);
      expect(keep, {'V4', 'V5'});
      expect(dl.enqueueAll(entries(lesson), urgent: true), 1);
      await settle();
      expect(native.native, hasLength(6));
      expect(dl.batchTotal, 7);

      await dl.releaseLesson(lesson, keep: keep);
      await settle();
      expect(dl.batchTotal, 6);
      expect(dl.inFlight(catalog.keys), {'V0', 'V1', 'V2', 'V3', 'V4', 'V5'});
      expect(dl.isPending('V4') && dl.isPending('V5'), isTrue);
      expect({for (final t in native.native) t.filename},
          {'V0.mp4', 'V1.mp4', 'V2.mp4'});
    });
  });

  group('start-up', () {
    test('is usable before the plugin has started', () async {
      local('A', 'aaa');
      await open({'A': 'aaa', 'B': 'bbb', 'C': 'ccc'}, started: false);
      expect(dl.hasPlayableLocal('A'), isTrue);
      expect(dl.enqueueAll(entries(['B', 'C'])), 2);
      dl.prioritize(['B']);
      unawaited(dl.cancelTasks(['C']));
      await settle();
      expect(native.enqueued, isEmpty);
      native.startGate.complete();
      await dl.started;
      await settle();
      expect([for (final t in native.enqueued) t.filename], ['B.mp4']);
      deliver('B', 'bbb');
      await until(() => dl.hasPlayableLocal('B'));
    });

    test('keeps a finished download that was never verified', () async {
      final catalog = {'A': 'aaa', 'B': 'bbb'};
      for (final (name, content) in [('A', 'aaa'), ('B', 'bb')]) {
        staged(name)
          ..createSync(recursive: true)
          ..writeAsStringSync(content)
          ..setLastModifiedSync(DateTime(2026));
      }
      await open(catalog);
      expect(dl.downloadedNames, {'A'});
      expect(main('A').readAsStringSync(), 'aaa');
      expect(staged('B').existsSync(), isFalse); // incomplete
    });

    test('stops a leftover task that a new download replaced', () async {
      await open({'A': 'aaa'}, started: false);
      final leftover = DownloadTask(
          taskId: 'A.mp4#1',
          url: 'https://example.invalid/A.mp4',
          filename: 'A.mp4',
          directory: 'videos/.staging',
          group: 'vsl_downloads');
      native.native.add(leftover);
      dl.enqueueAll(entries(['A']));
      native.startGate.complete();
      await dl.started;
      expect(native.cancelled, ['A.mp4#1']);
      expect(dl.isBusy('A'), isTrue);
      expect(dl.batchTotal, 1);
    });

    test('ignores a stored CDN manifest older than the bundled one', () async {
      File('${dir.path}/remote_videos.json').writeAsStringSync(
          _manifest('2025-12-01T00:00:00Z', {'A': 'from the cdn'}));
      File('${dir.path}/remote_videos.etag').writeAsStringSync('"x"');
      await open({'A': 'bundled'});
      expect(dl.entryFor('A')!.size, 'bundled'.length);
      expect(dl.remoteManifestETag, isNull);
    });
  });

  test('counts complete lessons only', () async {
    local('A', 'a');
    local('B', 'b');
    await open({'A': 'a', 'B': 'b', 'C': 'c'});
    expect(
        dl.completeLessons([
          {'A', 'B'},
          {'B', 'C'},
          <String>{},
        ]),
        1);
  });
}
