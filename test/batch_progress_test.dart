import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vsl_school/l10n/app_localizations.dart';
import 'package:vsl_school/services/batch_progress.dart';

const _mb = 1048576;

class _FakeNotifier implements BatchNotifier {
  _FakeNotifier({this.summaryOnly = false});

  final calls = <String>[];

  @override
  final bool summaryOnly;

  @override
  VoidCallback? onCancel;

  @override
  Future<void> requestPermission() async => calls.add('permission');
  @override
  Future<void> running(BatchState s) async => calls.add('running ${s.text}');
  @override
  Future<void> canceling() async => calls.add('canceling');
  @override
  Future<void> finished(int done, int failed) async =>
      calls.add('finished $done $failed');
  @override
  Future<void> clear() async => calls.add('clear');
  @override
  Future<bool> launchedByCancel() async => false;
}

class _FakeTask implements ContinuedTask {
  final calls = <String>[];
  // One per start() call, created inside the test's fake-async zone.
  final starts = <Completer<int>>[];
  Completer<int> get startResult => starts.last;

  @override
  void Function(int id)? onExpired;

  @override
  Future<int> start(String title, String subtitle, int total) {
    calls.add('start $title|$subtitle|$total');
    starts.add(Completer<int>());
    return startResult.future;
  }

  @override
  Future<void> update(int id, int completed, int total, String subtitle) async =>
      calls.add('update #$id $completed/$total');
  @override
  Future<void> finish(int id, bool success) async =>
      calls.add('finish #$id $success');
}

AppLocalizations _en() => lookupAppLocalizations(const Locale('en'));

void main() {
  group('progress text', () {
    test('files and MB', () {
      expect(
        const BatchState(
          finished: 50,
          total: 766,
          doneBytes: 120 * _mb,
          totalBytes: 513 * _mb,
        ).text,
        '50/766 · 120/513 MB',
      );
    });

    test('GB once the total reaches 1024 MB', () {
      expect(bytesProgressText(1288490189, 3113851290), '1.2/2.9 GB');
      expect(bytesProgressText(512 * _mb, 1024 * _mb), '0.5/1.0 GB');
      expect(bytesProgressText(0, 1023 * _mb), '0/1023 MB');
    });

    test('count only without a byte total; clamped', () {
      expect(const BatchState(finished: 3, total: 10).text, '3/10');
      expect(const BatchState(finished: 12, total: 10).text, '10/10');
      expect(bytesProgressText(900, 100), '0/0 MB');
    });
  });

  group('Throttle', () {
    testWidgets('leading call, one coalesced trailing call', (tester) async {
      var runs = 0;
      final t = Throttle(const Duration(seconds: 1), () => runs++);
      t();
      expect(runs, 1);
      for (var i = 0; i < 5; i++) {
        t();
      }
      expect(runs, 1);
      await tester.pump(const Duration(milliseconds: 999));
      expect(runs, 1);
      await tester.pump(const Duration(milliseconds: 1));
      expect(runs, 2);
      // Quiet period: nothing more, and the next call is immediate again.
      await tester.pump(const Duration(seconds: 3));
      expect(runs, 2);
      t();
      expect(runs, 3);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('cancel drops the trailing call', (tester) async {
      var runs = 0;
      final t = Throttle(const Duration(seconds: 1), () => runs++);
      t();
      t();
      t.cancel();
      await tester.pump(const Duration(seconds: 2));
      expect(runs, 1);
      t();
      expect(runs, 2);
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('BatchProgress (Android notification)', () {
    late _FakeNotifier n;
    late BatchProgress p;
    var finished = 0;
    var reads = 0;
    BatchState read() {
      reads++;
      return BatchState(
        finished: finished,
        total: 10,
        doneBytes: 0,
        totalBytes: 10 * _mb,
      );
    }

    setUp(() {
      n = _FakeNotifier();
      p = BatchProgress(notifier: n, strings: _en);
      finished = 0;
      reads = 0;
    });

    testWidgets('posts at most once per second, last state wins', (
      tester,
    ) async {
      for (final f in [0, 1, 2, 3, 4]) {
        finished = f;
        p.update(read);
      }
      expect(n.calls, ['running 0/10 · 0/10 MB']);
      await tester.pump(const Duration(seconds: 1));
      expect(n.calls.last, 'running 4/10 · 0/10 MB');
      expect(n.calls, hasLength(2));
      expect(reads, 2, reason: 'the state is only read when posted');
      p.clear();
      expect(n.calls.last, 'clear');
    });

    testWidgets('heartbeat re-posts an unchanged batch', (tester) async {
      p.update(read);
      await tester.pump(const Duration(seconds: 6));
      expect(n.calls, ['running 0/10 · 0/10 MB', 'running 0/10 · 0/10 MB']);
      p.clear();
      await tester.pump(const Duration(seconds: 6));
      expect(n.calls, hasLength(3));
    });

    testWidgets('canceling wins over a trailing post, then clears', (
      tester,
    ) async {
      p.update(read);
      finished = 2;
      p.update(read);
      p.canceling();
      p.canceling();
      await tester.pump(const Duration(seconds: 2));
      expect(n.calls, ['running 0/10 · 0/10 MB', 'canceling']);
      p.clear();
      p.clear();
      expect(n.calls, ['running 0/10 · 0/10 MB', 'canceling', 'clear']);
    });

    testWidgets('a partial cancel goes back to running', (tester) async {
      p.update(read);
      p.canceling();
      await tester.pump(const Duration(seconds: 1));
      finished = 3;
      p.update(read);
      expect(n.calls.last, 'running 3/10 · 0/10 MB');
      p.clear();
    });

    testWidgets('finish replaces the progress; nothing trails it', (
      tester,
    ) async {
      p.update(read);
      finished = 9;
      p.update(read);
      p.finish(done: 9, failed: 1);
      await tester.pump(const Duration(seconds: 2));
      expect(n.calls, ['running 0/10 · 0/10 MB', 'finished 9 1']);
      // Idle: the clear that follows the end-of-batch repaint is a no-op.
      p.clear();
      p.finish(done: 1, failed: 0);
      expect(n.calls, hasLength(2));
    });

    test('permission is asked once; cancel action reaches onCancel', () {
      var canceled = 0;
      p.onCancel = () => canceled++;
      p.askPermission();
      p.askPermission();
      n.onCancel?.call();
      expect(n.calls, ['permission']);
      expect(canceled, 1);
    });
  });

  group('BatchProgress (iOS summary notification)', () {
    late _FakeNotifier n;
    late BatchProgress p;
    var foreground = false;
    BatchState read() => const BatchState(finished: 3, total: 10);

    setUp(() {
      n = _FakeNotifier(summaryOnly: true);
      foreground = false;
      p = BatchProgress(
        notifier: n,
        strings: _en,
        inForeground: () => foreground,
      );
    });

    testWidgets('finished in the background: one summary, no progress', (
      tester,
    ) async {
      p.update(read);
      p.update(read);
      await tester.pump(const Duration(seconds: 12));
      expect(n.calls, isEmpty, reason: 'no progress or heartbeat posts');
      p.finish(done: 9, failed: 1);
      p.finish(done: 9, failed: 1);
      p.clear();
      expect(n.calls, ['finished 9 1']);
      await tester.pump(const Duration(seconds: 6));
      expect(n.calls, hasLength(1));
    });

    testWidgets('finished in the foreground: nothing (in-app summary)', (
      tester,
    ) async {
      foreground = true;
      p.update(read);
      p.finish(done: 10, failed: 0);
      expect(n.calls, isEmpty);
      // The next batch, ending in the background, posts again.
      foreground = false;
      p.update(read);
      p.finish(done: 10, failed: 0);
      expect(n.calls, ['finished 10 0']);
    });

    testWidgets('cancelled: nothing, also not the canceling state', (
      tester,
    ) async {
      p.update(read);
      p.canceling();
      p.clear();
      p.finish(done: 3, failed: 0); // idle again: ignored
      expect(n.calls, isEmpty);
    });

    test('permission is asked once; no launch-by-cancel', () async {
      p.askPermission();
      p.askPermission();
      expect(n.calls, ['permission']);
      expect(await p.consumeLaunchCancel(), isFalse);
    });
  });

  group('BatchProgress (iOS continued task)', () {
    late _FakeTask task;
    late BatchProgress p;
    var finished = 0;
    var total = 30;
    BatchState read() => BatchState(finished: finished, total: total);

    setUp(() {
      task = _FakeTask();
      p = BatchProgress(continued: task, strings: _en);
      finished = 0;
      total = 30;
    });

    testWidgets('small batches never start one', (tester) async {
      total = 19;
      p.update(read);
      p.startContinued();
      expect(task.calls, isEmpty);
      p.clear();
      expect(task.calls, isEmpty);
    });

    testWidgets('starts once, updates at most 4/s, finishes with the outcome', (
      tester,
    ) async {
      p.update(read);
      p.startContinued();
      p.startContinued();
      expect(task.calls, ['start Downloading videos|0/30|30']);
      task.startResult.complete(1);
      await tester.pump();
      expect(task.calls.last, 'update #1 0/30');
      for (final f in [1, 2, 3, 4, 5, 6]) {
        finished = f;
        p.update(read);
      }
      expect(task.calls, hasLength(2));
      await tester.pump(const Duration(milliseconds: 250));
      expect(task.calls.last, 'update #1 6/30');
      expect(task.calls, hasLength(3));
      p.finish(done: 30, failed: 0);
      expect(task.calls.last, 'finish #1 true');
      await tester.pump(const Duration(seconds: 1));
      expect(task.calls, hasLength(4));
    });

    testWidgets('a cancel finishes it unsuccessfully', (tester) async {
      p.update(read);
      p.startContinued();
      task.startResult.complete(1);
      await tester.pump();
      p.canceling();
      p.clear();
      expect(task.calls.last, 'finish #1 false');
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('after expiry: no updates, no finish, no restart', (
      tester,
    ) async {
      p.update(read);
      p.startContinued();
      task.startResult.complete(1);
      await tester.pump();
      task.onExpired?.call(1);
      finished = 5;
      p.update(read);
      p.startContinued();
      await tester.pump(const Duration(seconds: 1));
      p.finish(done: 30, failed: 0);
      expect(task.calls, ['start Downloading videos|0/30|30', 'update #1 0/30']);
    });

    testWidgets('refused: behaves as before, a later user start retries', (
      tester,
    ) async {
      p.update(read);
      p.startContinued();
      task.startResult.complete(0);
      await tester.pump();
      p.update(read);
      await tester.pump(const Duration(seconds: 1));
      expect(task.calls, hasLength(1));
      p.startContinued();
      expect(task.calls, hasLength(2));
      p.clear();
      task.startResult.complete(0);
      await tester.pump();
    });

    testWidgets('a batch that ends while submitting finishes the late task', (
      tester,
    ) async {
      p.update(read);
      p.startContinued();
      p.finish(done: 29, failed: 1);
      task.startResult.complete(1);
      await tester.pump();
      expect(task.calls.last, 'finish #1 false');
      expect(task.calls.where((c) => c.startsWith('update')), isEmpty);
    });

    testWidgets('a stale start never ends or steals a newer batch\'s task', (
      tester,
    ) async {
      // Batch A submits, then ends before the submission resolves.
      p.update(read);
      p.startContinued();
      p.finish(done: 30, failed: 0);
      // Batch B starts while A's start is still in flight.
      finished = 0;
      total = 40;
      p.update(read);
      p.startContinued();
      expect(task.starts, hasLength(2));
      // A resolves late: it is finished under its own id only.
      task.starts[0].complete(1);
      await tester.pump();
      expect(task.calls.last, 'finish #1 true');
      // B resolves: its updates and its finish carry B's id.
      task.starts[1].complete(2);
      await tester.pump();
      expect(task.calls.last, 'update #2 0/40');
      // A late expiry of A changes nothing; B keeps reporting.
      task.onExpired?.call(1);
      finished = 7;
      p.update(read);
      await tester.pump(const Duration(milliseconds: 250));
      expect(task.calls.last, 'update #2 7/40');
      p.finish(done: 40, failed: 0);
      expect(task.calls.last, 'finish #2 true');
      expect(task.calls.where((c) => c.contains('#1')), [
        'finish #1 true',
      ]);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('an expiry for the active task stops it', (tester) async {
      p.update(read);
      p.startContinued();
      task.startResult.complete(5);
      await tester.pump();
      task.onExpired?.call(5);
      finished = 3;
      p.update(read);
      await tester.pump(const Duration(seconds: 1));
      p.clear();
      expect(task.calls, ['start Downloading videos|0/30|30', 'update #5 0/30']);
    });
  });
}
