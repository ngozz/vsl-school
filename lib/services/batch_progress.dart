import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../l10n/app_localizations.dart';
import 'settings_service.dart';

// Shared verbatim between vsl-dictionary and vsl-school: keep the two copies
// identical.

/// What the user sees of a running batch: the banner's numbers.
@immutable
class BatchState {
  final int finished;
  final int total;
  final int doneBytes;
  final int totalBytes;

  const BatchState({
    required this.finished,
    required this.total,
    this.doneBytes = 0,
    this.totalBytes = 0,
  });

  /// "50/766 · 120/513 MB" (see [batchProgressText]).
  String get text => batchProgressText(this);
}

/// "50/766 · 120/513 MB": files, then bytes in the unit of the total (same
/// thresholds as the app's byte formatter: whole MB, GB with one decimal from
/// 1024 MB). Without a known byte total only the file count is shown.
String batchProgressText(BatchState s) {
  final total = s.total < 0 ? 0 : s.total;
  final count = '${s.finished.clamp(0, total)}/$total';
  if (s.totalBytes <= 0) return count;
  return '$count · ${bytesProgressText(s.doneBytes, s.totalBytes)}';
}

/// "120/513 MB" or "1.2/2.9 GB": [done] of [total] bytes in one unit.
String bytesProgressText(int done, int total) {
  const mb = 1048576;
  const gb = 1073741824;
  final d = done.clamp(0, total < 0 ? 0 : total);
  if (total >= gb) {
    return '${(d / gb).toStringAsFixed(1)}/${(total / gb).toStringAsFixed(1)} GB';
  }
  return '${(d / mb).round()}/${(total / mb).round()} MB';
}

/// Runs [action] at most once per [interval]. The first call runs at once;
/// calls during the cool-down are coalesced into one trailing run at its end,
/// so the last state is always delivered.
class Throttle {
  final Duration interval;
  final void Function() action;
  Timer? _timer;
  bool _dirty = false;

  Throttle(this.interval, this.action);

  void call() {
    if (_timer != null) {
      _dirty = true;
      return;
    }
    action();
    _timer = Timer(interval, _cooledDown);
  }

  void _cooledDown() {
    _timer = null;
    if (_dirty) {
      _dirty = false;
      call();
    }
  }

  /// Drops a pending trailing run and ends the cool-down.
  void cancel() {
    _timer?.cancel();
    _timer = null;
    _dirty = false;
  }
}

/// Where the batch is shown outside the app: its progress and summary in an
/// Android notification, or only the summary on iOS.
abstract class BatchNotifier {
  /// True for a notifier that only posts the end-of-batch summary, and only
  /// while the app is not in the foreground (iOS: the in-app summary covers
  /// the foreground). It never gets progress, canceling or clear posts.
  bool get summaryOnly;

  /// Called when the user taps the notification's cancel action.
  set onCancel(VoidCallback? callback);

  Future<void> requestPermission();
  Future<void> running(BatchState state);
  Future<void> canceling();
  Future<void> finished(int done, int failed);
  Future<void> clear();

  /// Whether this process was started by the cancel action of a notification
  /// left over from a previous (dead) process.
  Future<bool> launchedByCancel();
}

/// A system task that keeps the app running in the background and shows its
/// progress (iOS 26+ BGContinuedProcessingTask, with its Live Activity).
///
/// Every started task has its own id; [update] and [finish] name the task
/// they mean, and the platform ignores an id that is not its current task,
/// so a late call for an ended task can never touch a newer one.
abstract class ContinuedTask {
  /// The system ended task [id] (or the user tapped Stop in its Live
  /// Activity; the two can't be told apart).
  set onExpired(void Function(int id)? callback);

  /// The new task's id (> 0), or 0 when unavailable (iOS < 26, older SDK)
  /// or refused by the system.
  Future<int> start(String title, String subtitle, int total);
  Future<void> update(int id, int completed, int total, String subtitle);
  Future<void> finish(int id, bool success);
}

AppLocalizations _currentStrings() =>
    lookupAppLocalizations(SettingsService.currentLanguage.locale);

enum _Phase { idle, running, canceling }

enum _TaskState { none, starting, active, expired }

/// App-owned progress of the batch download ("download all" / updates),
/// mirrored from DownloadService: an Android notification and, on iOS 26+, a
/// continued-processing task with its system Live Activity. On iOS a local
/// notification reports the end of a batch that finished in the background.
///
/// The service reports transitions ([update], [canceling], [finish],
/// [clear]); [update] hands over a reader that is only evaluated when a post
/// is actually due, so per-event calls stay cheap. Posts are throttled (1/s
/// for the notification, 4/s for the continued task) with the trailing state
/// always delivered. Single-video and per-lesson downloads never come here.
class BatchProgress {
  BatchProgress({
    this.notifier,
    this.continued,
    Duration notifyInterval = const Duration(seconds: 1),
    Duration taskInterval = const Duration(milliseconds: 250),
    this.heartbeat = const Duration(seconds: 5),
    this.minContinuedFiles = 20,
    AppLocalizations Function()? strings,
    bool Function()? inForeground,
  }) : _strings = strings ?? _currentStrings,
       _inForeground = inForeground ?? _appInForeground {
    _notify = Throttle(notifyInterval, _postNotification);
    _task = Throttle(taskInterval, _postTask);
    notifier?.onCancel = () => onCancel?.call();
    continued?.onExpired = _onExpired;
  }

  /// The platform's instance: the notification on Android, the continued
  /// task and the summary notification on iOS, nothing elsewhere (web,
  /// desktop, tests).
  static final BatchProgress instance = BatchProgress(
    notifier: kIsWeb
        ? null
        : Platform.isAndroid
        ? AndroidBatchNotifier()
        : Platform.isIOS
        ? DarwinBatchNotifier()
        : null,
    continued: !kIsWeb && Platform.isIOS ? ContinuedTaskChannel() : null,
  );

  static bool _appInForeground() =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  final BatchNotifier? notifier;
  final ContinuedTask? continued;

  /// Re-post interval of the running notification while nothing changes, so
  /// its timeout (see [AndroidBatchNotifier]) only fires when the process is
  /// gone.
  final Duration heartbeat;

  /// Smaller batches never start a continued task.
  final int minContinuedFiles;

  final AppLocalizations Function() _strings;
  final bool Function() _inForeground;

  /// Cancels the batch (the notification's cancel action).
  VoidCallback? onCancel;

  late final Throttle _notify;
  late final Throttle _task;
  Timer? _heartbeatTimer;
  _Phase _phase = _Phase.idle;
  BatchState Function()? _read;
  bool _askedPermission = false;
  bool _launchChecked = false;

  _TaskState _taskState = _TaskState.none;
  int _taskId = 0; // id of the active task (0 when none)
  int _taskGeneration = 0; // bumped when a batch ends: stale starts finish
  bool _lastSuccess = false;

  /// Asks for the notification permission (Android 13+, iOS), once per run.
  /// A denial changes nothing but the missing notification.
  void askPermission() {
    if (_askedPermission) return;
    _askedPermission = true;
    unawaited(notifier?.requestPermission());
  }

  /// The batch is running (or grew, or progressed). Cheap: [read] is only
  /// called when a post is due.
  void update(BatchState Function() read) {
    _read = read;
    final progress = _progressNotifier != null;
    if (_phase != _Phase.running) {
      if (_phase == _Phase.idle && progress) {
        _heartbeatTimer = Timer.periodic(heartbeat, (_) => _notify());
      }
      _phase = _Phase.running;
    }
    if (progress) _notify();
    if (_taskState == _TaskState.active) _task();
  }

  /// The user started (or grew) the batch from the foreground: on iOS 26+
  /// ask the system to keep the app running with a Live Activity. Call it
  /// right after [update]. No-op elsewhere, for small batches, while a task
  /// is starting or active, and after the system ended one for this batch.
  void startContinued() {
    final task = continued;
    final read = _read;
    if (task == null || read == null || _phase != _Phase.running) return;
    if (_taskState != _TaskState.none) return;
    final s = read();
    if (s.total < minContinuedFiles) return;
    _taskState = _TaskState.starting;
    final generation = _taskGeneration;
    unawaited(
      task
          .start(_strings().notifRunningTitle, s.text, s.total)
          .then(
            (id) {
              if (generation != _taskGeneration) {
                // The batch ended while the task was being submitted. Its id
                // is its own: a task started since for a newer batch stays.
                if (id > 0) unawaited(task.finish(id, _lastSuccess));
                return;
              }
              if (id <= 0) {
                _taskState = _TaskState.none; // behave exactly as before iOS 26
                return;
              }
              _taskId = id;
              _taskState = _TaskState.active;
              _task();
            },
            onError: (Object e) {
              debugPrint('[PROGRESS] continued task: $e');
              if (generation == _taskGeneration) _taskState = _TaskState.none;
            },
          ),
    );
  }

  /// A cancel is being settled: "Canceling…" with an indeterminate bar.
  void canceling() {
    if (_phase != _Phase.running) return;
    _phase = _Phase.canceling;
    _notify.cancel(); // a trailing "running" post must not overwrite it
    unawaited(_progressNotifier?.canceling());
  }

  /// The batch ran to its end: a dismissible summary replaces the progress
  /// (iOS: posted only when the app is not in the foreground).
  void finish({required int done, required int failed}) {
    if (_phase == _Phase.idle) return;
    _end(success: failed == 0);
    final n = notifier;
    if (n == null || (n.summaryOnly && _inForeground())) return;
    unawaited(n.finished(done, failed));
  }

  /// The batch is gone without a summary (cancelled, delete-all).
  void clear() {
    if (_phase == _Phase.idle) return;
    _end(success: false);
    unawaited(_progressNotifier?.clear());
  }

  /// True once if this process was launched by the cancel action of a
  /// notification left by a previous process (it timed out otherwise).
  Future<bool> consumeLaunchCancel() async {
    final n = _progressNotifier;
    if (n == null || _launchChecked) return false;
    _launchChecked = true;
    return n.launchedByCancel();
  }

  /// The notifier, when it shows the running progress (Android).
  BatchNotifier? get _progressNotifier {
    final n = notifier;
    return n == null || n.summaryOnly ? null : n;
  }

  void _end({required bool success}) {
    _phase = _Phase.idle;
    _read = null;
    _notify.cancel();
    _task.cancel();
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    final task = continued;
    if (task == null) return;
    if (_taskState == _TaskState.active) {
      unawaited(task.finish(_taskId, success));
    }
    _lastSuccess = success;
    _taskGeneration++;
    _taskState = _TaskState.none;
    _taskId = 0;
  }

  void _onExpired(int id) {
    // Stop reporting; the downloads themselves keep going (the native
    // session continues and the in-app banner still offers Cancel). An
    // earlier task's late expiry changes nothing.
    if (_taskState == _TaskState.active && id == _taskId) {
      _taskState = _TaskState.expired;
      _task.cancel();
    }
  }

  void _postNotification() {
    final read = _read;
    final n = _progressNotifier;
    if (read == null || n == null || _phase != _Phase.running) return;
    unawaited(n.running(read()));
  }

  void _postTask() {
    final read = _read;
    final task = continued;
    if (read == null || task == null || _taskState != _TaskState.active) {
      return;
    }
    final s = read();
    unawaited(task.update(_taskId, s.finished, s.total, s.text));
  }
}

/// The batch notification on Android (flutter_local_notifications), on a
/// low-importance, silent channel.
///
/// The running notification is ongoing and carries `timeoutAfter`, re-applied
/// on every post (refreshed every 5 s): if the process dies or stalls it
/// vanishes within 30 seconds instead of going stale. The cancel action uses
/// `showsUserInterface`: the plugin
/// delivers such taps to the running isolate (the app comes to the front);
/// actions without it would only reach a fresh background isolate.
class AndroidBatchNotifier implements BatchNotifier {
  AndroidBatchNotifier({AppLocalizations Function()? strings})
    : _strings = strings ?? _currentStrings;

  static const _id = 7401;
  static const _channelId = 'downloads';
  static const _icon = 'ic_stat_download'; // res/drawable, kept in keep.xml
  static const _cancelAction = 'cancel_batch';
  static const _timeoutMs = 30000;

  final AppLocalizations Function() _strings;
  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  Future<bool>? _ready;
  Future<void> _chain = Future<void>.value();
  bool _showing = false;

  @override
  bool get summaryOnly => false;

  @override
  VoidCallback? onCancel;

  Future<bool> _initialize() async {
    final ok = await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings(_icon),
      ),
      onDidReceiveNotificationResponse: (r) {
        if (r.actionId == _cancelAction) onCancel?.call();
      },
    );
    return ok ?? false;
  }

  /// Runs [op] after every earlier one (a stale post can never land after a
  /// clear), lazily initialising the plugin. Errors are logged, never thrown.
  Future<void> _run(
    Future<void> Function(AndroidFlutterLocalNotificationsPlugin p) op,
  ) {
    return _chain = _chain.then((_) async {
      try {
        if (!await (_ready ??= _initialize())) return;
        final android = _plugin
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
        if (android != null) await op(android);
      } catch (e) {
        debugPrint('[NOTIFY] $e');
      }
    });
  }

  AndroidNotificationDetails _details(
    AppLocalizations l, {
    bool ongoing = true,
    int? max,
    int? progress,
    bool indeterminate = false,
    List<AndroidNotificationAction>? actions,
  }) => AndroidNotificationDetails(
    _channelId,
    l.notifChannelName,
    icon: _icon,
    importance: Importance.low,
    priority: Priority.low,
    playSound: false,
    enableVibration: false,
    channelShowBadge: false,
    silent: true,
    onlyAlertOnce: true,
    ongoing: ongoing,
    autoCancel: !ongoing,
    showWhen: !ongoing,
    showProgress: max != null || indeterminate,
    maxProgress: max ?? 0,
    progress: progress ?? 0,
    indeterminate: indeterminate,
    timeoutAfter: ongoing ? _timeoutMs : null,
    category: ongoing
        ? AndroidNotificationCategory.progress
        : AndroidNotificationCategory.status,
    actions: actions,
  );

  /// (Re)creates the channel with the current language's name before the
  /// first post of a batch (creating an existing channel renames it).
  Future<void> _ensureChannel(
    AndroidFlutterLocalNotificationsPlugin p,
    AppLocalizations l,
  ) async {
    if (_showing) return;
    _showing = true;
    await p.createNotificationChannel(
      AndroidNotificationChannel(
        _channelId,
        l.notifChannelName,
        importance: Importance.low,
        playSound: false,
        enableVibration: false,
        showBadge: false,
      ),
    );
  }

  @override
  Future<void> requestPermission() => _run((p) async {
    await p.requestNotificationsPermission();
  });

  @override
  Future<void> running(BatchState s) => _run((p) async {
    final l = _strings();
    await _ensureChannel(p, l);
    final total = s.total < 0 ? 0 : s.total;
    await p.show(
      id: _id,
      title: l.notifRunningTitle,
      body: s.text,
      notificationDetails: _details(
        l,
        max: total,
        progress: s.finished.clamp(0, total),
        actions: [
          AndroidNotificationAction(
            _cancelAction,
            l.cancel,
            showsUserInterface: true,
            // Stays up and switches to "Canceling…" until the cancel
            // has settled (or times out if the app never gets there).
            cancelNotification: false,
          ),
        ],
      ),
    );
  });

  @override
  Future<void> canceling() => _run((p) async {
    final l = _strings();
    await _ensureChannel(p, l);
    await p.show(
      id: _id,
      title: l.bannerCanceling,
      notificationDetails: _details(l, indeterminate: true),
    );
  });

  @override
  Future<void> finished(int done, int failed) => _run((p) async {
    final l = _strings();
    await _ensureChannel(p, l);
    _showing = false;
    await p.show(
      id: _id,
      title: failed == 0 ? l.notifCompleteTitle : l.notifErrorTitle,
      body: failed == 0
          ? l.notifCompleteBody(done)
          : l.notifErrorBody(failed, done + failed),
      notificationDetails: _details(l, ongoing: false),
    );
  });

  @override
  Future<void> clear() => _run((p) async {
    _showing = false;
    await p.cancel(id: _id);
  });

  @override
  Future<bool> launchedByCancel() async {
    var cancel = false;
    await _run((p) async {
      final d = await _plugin.getNotificationAppLaunchDetails();
      cancel =
          (d?.didNotificationLaunchApp ?? false) &&
          d?.notificationResponse?.actionId == _cancelAction;
      // That notification belonged to the previous process: it goes now.
      if (cancel) await p.cancel(id: _id);
    });
    return cancel;
  }
}

/// The end-of-batch summary on iOS (flutter_local_notifications): one local
/// notification when a batch finished while the app was not in the
/// foreground (BatchProgress decides; iOS wakes the app when its background
/// URLSession completes). Never any progress: the Live Activity of the
/// continued task covers that on iOS 26+.
///
/// The permission (alert only, no sound or badge) is asked at the first
/// user-started batch, as on Android; initialising the plugin asks for
/// nothing. Without it nothing is posted. No UNUserNotificationCenter
/// delegate is set: it only matters for notifications shown while the app
/// is in the foreground and for taps, and a tap still just opens the app.
class DarwinBatchNotifier implements BatchNotifier {
  DarwinBatchNotifier({AppLocalizations Function()? strings})
    : _strings = strings ?? _currentStrings;

  static const _id = 7401;

  final AppLocalizations Function() _strings;
  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  Future<bool>? _ready;

  @override
  bool get summaryOnly => true;

  @override
  set onCancel(VoidCallback? callback) {} // no cancel action on iOS

  Future<bool> _initialize() async {
    final ok = await _plugin.initialize(
      settings: const InitializationSettings(
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestSoundPermission: false,
          requestBadgePermission: false,
          defaultPresentSound: false,
          defaultPresentBadge: false,
        ),
      ),
    );
    return ok ?? false;
  }

  /// Runs [op] with the plugin's iOS implementation, lazily initialising it.
  /// Errors are logged, never thrown.
  Future<void> _run(
    Future<void> Function(IOSFlutterLocalNotificationsPlugin p) op,
  ) async {
    try {
      if (!await (_ready ??= _initialize())) return;
      final ios = _plugin
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >();
      if (ios != null) await op(ios);
    } catch (e) {
      debugPrint('[NOTIFY] $e');
    }
  }

  @override
  Future<void> requestPermission() => _run((p) async {
    await p.requestPermissions(alert: true);
  });

  @override
  Future<void> finished(int done, int failed) => _run((p) async {
    final granted = await p.checkPermissions();
    if (granted == null ||
        !(granted.isEnabled || granted.isProvisionalEnabled)) {
      return;
    }
    final l = _strings();
    await p.show(
      id: _id,
      title: failed == 0 ? l.notifCompleteTitle : l.notifErrorTitle,
      body: failed == 0
          ? l.notifCompleteBody(done)
          : l.notifErrorBody(failed, done + failed),
      notificationDetails: const DarwinNotificationDetails(
        presentSound: false,
        presentBadge: false,
      ),
    );
  });

  @override
  Future<void> running(BatchState state) async {}

  @override
  Future<void> canceling() async {}

  @override
  Future<void> clear() async {}

  @override
  Future<bool> launchedByCancel() async => false;
}

/// iOS side of `vsl/continued_task` (ios/Runner/AppDelegate.swift).
class ContinuedTaskChannel implements ContinuedTask {
  static const _channel = MethodChannel('vsl/continued_task');
  bool _listening = false;

  @override
  void Function(int id)? onExpired;

  void _listen() {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'expired') {
        final args = call.arguments;
        final id = args is Map ? args['id'] : null;
        onExpired?.call(id is int ? id : 0);
      }
      return null;
    });
  }

  @override
  Future<int> start(String title, String subtitle, int total) async {
    _listen();
    try {
      return await _channel.invokeMethod<int>('start', <String, Object>{
            'title': title,
            'subtitle': subtitle,
            'total': total,
          }) ??
          0;
    } catch (e) {
      debugPrint('[PROGRESS] continued start: $e');
      return 0;
    }
  }

  @override
  Future<void> update(int id, int completed, int total, String subtitle) async {
    try {
      await _channel.invokeMethod<void>('update', <String, Object>{
        'id': id,
        'completed': completed,
        'total': total,
        'subtitle': subtitle,
      });
    } catch (e) {
      debugPrint('[PROGRESS] continued update: $e');
    }
  }

  @override
  Future<void> finish(int id, bool success) async {
    try {
      await _channel.invokeMethod<void>('finish', <String, Object>{
        'id': id,
        'success': success,
      });
    } catch (e) {
      debugPrint('[PROGRESS] continued finish: $e');
    }
  }
}
