import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart'
    show ValueListenable, compute, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config.dart';
import '../models/lesson.dart';
import '../utils/format.dart';
import 'batch_progress.dart';

/// How the player plays a given video file.
enum VideoSource { asset, localFile, network }

/// What the device is connected through right now (download UX gates).
enum NetworkKind { wifi, mobile, offline }

/// One video file as described by the manifest (data/json/videos.json).
@immutable
class VideoEntry {
  final String name; // file name without extension, e.g. TOANL3KB01_02
  final int size;
  final String sha256;

  const VideoEntry({
    required this.name,
    required this.size,
    required this.sha256,
  });

  bool get sizeKnown => size > 0;

  factory VideoEntry.fromJson(Map<String, dynamic> j) => VideoEntry(
        name: j['n'] as String,
        size: (j['size'] as num).toInt(),
        sha256: (j['sha256'] as String?) ?? '',
      );
}

/// SHA-256 (hex) of a file. Top-level so [compute] can run it off the UI
/// isolate; on web, which has no isolates, it simply runs inline.
Future<String> _sha256OfFile(String path) async =>
    (await crypto.sha256.bind(File(path).openRead()).single).toString();

/// The `<name>.meta` sidecar's record of a verified copy in [root], or null
/// if it is missing or unreadable.
VideoEntry? _readMeta(String root, String name) {
  try {
    final f = File('$root/$name.meta');
    if (!f.existsSync()) return null;
    final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    final size = (j['size'] as num?)?.toInt() ?? 0;
    if (size <= 0) return null;
    return VideoEntry(
        name: name, size: size, sha256: (j['sha256'] as String?) ?? '');
  } catch (_) {
    return null;
  }
}

Future<void> _writeMeta(String root, VideoEntry e) async {
  try {
    await File('$root/${e.name}.meta').writeAsString(
        jsonEncode({'name': e.name, 'size': e.size, 'sha256': e.sha256}));
  } catch (_) {}
}

/// The startup sweep of the download directory [root]: returns the verified
/// copies and deletes everything else.
///
/// A copy is kept when
///  1. its `<name>.meta` sidecar parses and records the file's exact size.
///     Sidecars are only written after verification, so this also keeps an
///     older copy playable until the user accepts a CDN update; or
///  2. it has no usable sidecar but matches a [catalog] size exactly (merged
///     catalog first, then [bundled]). That heals copies completed while the
///     app was closed, before their sidecar was written; the sidecar is
///     written now.
/// Then anything still unpromoted (broken copies, orphaned sidecars, junk) is
/// deleted.
///
/// Plain dart:io, no plugin channels, so it is unit-testable.
@visibleForTesting
Future<Map<String, VideoEntry>> sweepDownloads(
  String root, {
  required Map<String, VideoEntry> catalog,
  required Map<String, VideoEntry> bundled,
}) async {
  final kept = <String, VideoEntry>{};
  try {
    final dir = Directory(root);
    for (final f in dir.listSync().whereType<File>().toList()) {
      final n = f.uri.pathSegments.last;
      if (!n.toLowerCase().endsWith('.mp4')) continue;
      final name = n.substring(0, n.length - 4);
      final length = f.lengthSync();
      final meta = _readMeta(root, name);
      if (meta != null && meta.size == length) {
        kept[name] = meta;
        continue;
      }
      for (final entry in [catalog[name], bundled[name]]) {
        if (entry != null && entry.sizeKnown && length == entry.size) {
          final healed =
              VideoEntry(name: name, size: entry.size, sha256: entry.sha256);
          kept[name] = healed;
          await _writeMeta(root, healed);
          break;
        }
      }
    }
    // Anything still without a valid sidecar is broken: clean it up.
    for (final f in dir.listSync().whereType<File>().toList()) {
      final p = f.uri.pathSegments.last;
      final lower = p.toLowerCase();
      if (lower.endsWith('.mp4')) {
        if (kept.containsKey(p.substring(0, p.length - 4))) continue;
      } else if (lower.endsWith('.meta')) {
        // Orphaned sidecars go too.
        if (kept.containsKey(p.substring(0, p.length - 5))) continue;
      }
      await f.delete(); // broken copy, orphaned sidecar or unknown junk
    }
  } catch (e) {
    debugPrint('[DOWNLOAD] sweep: $e');
  }
  return kept;
}

/// The native task ids a cancel stops: every id in [collected] (the attempts
/// the cancel released, snapshotted before its first await), plus each task
/// in [native] that is not a live attempt, i.e. not the [current] attempt
/// (name → task id) of a [tracked] name. A download started after the cancel
/// began is live, so it survives.
@visibleForTesting
List<String> nativeCancelIds({
  required Iterable<String> collected,
  required Iterable<Task> native,
  required Map<String, String> current,
  required Set<String> tracked,
}) {
  final ids = <String>{...collected};
  for (final t in native) {
    final name = DownloadService._nameOf(t);
    final live = current[name] == t.taskId && tracked.contains(name);
    if (!live) ids.add(t.taskId);
  }
  return ids.toList();
}

/// The batch total after an enqueue into the batch group.
///
/// [current] is the running batch's total (0 when idle), [outstanding] the
/// batch files in flight or queued right after the enqueue, [added] how many
/// of those this enqueue added. A fresh batch counts what is outstanding; a
/// running one grows by exactly [added] (its finished files stay counted, so
/// 60 done of 100 plus 30 more reads 60/130), never below what is outstanding.
@visibleForTesting
int nextBatchTotal(int current,
    {required int outstanding, required int added}) {
  if (current <= 0) return outstanding;
  final grown = current + added;
  return grown > outstanding ? grown : outstanding;
}

/// Whether a batch seems to have stalled while the app was in the
/// background: it is still [running] (not canceling) and is the batch that
/// ran at the pause ([sameBatch]: not a new one started after it ended), the
/// app was away for at least [minAway], nothing moved meanwhile (not one more
/// file finished, not one more byte fetched: a slow network still moves
/// bytes), and the device is [online]. The usual cause is a firewall/VPN app
/// that blocks background network access (Android); the app then shows a
/// hint. Lesson videos are large, so [minAway] is generous.
@visibleForTesting
bool backgroundStallSuspected({
  required bool running,
  required bool sameBatch,
  required Duration away,
  required int finishedBefore,
  required int finishedAfter,
  required int bytesBefore,
  required int bytesAfter,
  required bool online,
  Duration minAway = const Duration(seconds: 90),
}) =>
    running &&
    sameBatch &&
    online &&
    away >= minAway &&
    finishedAfter <= finishedBefore &&
    bytesAfter <= bytesBefore;

/// Per-lesson differences between the CDN manifest and the local downloads.
@immutable
class LessonDiff {
  final String lesson;
  final List<VideoEntry> changed; // same name, different content on the CDN
  final List<String> removed; // downloaded locally but gone from the CDN

  const LessonDiff(
    this.lesson, {
    this.changed = const [],
    this.removed = const [],
  });

  int get bytes => changed.fold(0, (a, e) => a + e.size);
  bool get isEmpty => changed.isEmpty && removed.isEmpty;
}

/// Downloads lesson videos from the CDN and keeps verified local copies.
///
/// Every finished download is verified (size, then sha256 when known) before
/// a sidecar `<name>.meta` file is written; the sidecar is what makes a copy
/// "promoted". Startup sweeps remove anything that lacks a valid sidecar.
///
/// Expected sizes and hashes come from a merged catalog: the bundled
/// data/json/videos.json overlaid by the last CDN manifest the update check
/// fetched (persisted as [_remoteManifestName]), so files changed on the CDN
/// still verify.
///
/// The app itself is the download queue: at most [_maxConcurrent] tasks are
/// native (WorkManager) at a time, refilled from an app-side pending list.
/// Every native registration and every cancel schedules a notification
/// worker, so keeping the registered set small is what keeps the notification
/// (and cancels) quiet — concurrency alone is already bounded by the plugin's
/// native holding queue.
///
/// When the app is backgrounded the whole pending list is handed to the
/// native queue. Task updates do reach Dart while the process lives, but the
/// OS may freeze or kill a backgrounded process at any time, and then nothing
/// on the Dart side would refill a partial window; the native holding queue
/// drips the tasks at [_maxConcurrent] on its own, without Dart. The plugin
/// posts no notifications, so a large native queue no longer schedules
/// notification jobs per task.
class DownloadService extends ChangeNotifier with WidgetsBindingObserver {
  /// [referencedVideos] lists the videos some lesson plays (see
  /// [remainingEntries]); it is read at startup only when a download-all of
  /// an earlier run may have been interrupted.
  DownloadService({Future<Set<String>> Function()? referencedVideos})
      : _referencedLoader = referencedVideos;

  static const _dirName = 'videos';
  static const _remoteManifestName = 'remote_videos.json';
  static const _remoteETagName = 'remote_videos.etag';
  static const _taskGroup = 'vsl_downloads';
  static const _maxConcurrent = 3;


  /// Visual minimum for the "Đang huỷ…" state, so a fast cancel still reads
  /// as feedback instead of a flicker.
  static const _cancelVisualMin = Duration(milliseconds: 550);

  final FileDownloader _dl = FileDownloader();

  /// taskId → expected manifest entry for tasks currently in flight.
  final Map<String, VideoEntry> _expect = {};

  /// taskId → video name for every attempt this run created or adopted.
  /// Kept after an attempt ends, so its late acks are still recognised as
  /// stale instead of being adopted as a leftover from a previous run.
  final Map<String, String> _attempts = {};

  /// video name → taskId of its current attempt. Each attempt gets a fresh
  /// id (see [_newTask]): a late `canceled` ack from a cancelled attempt must
  /// not end a quick re-download of the same file.
  final Map<String, String> _current = {};

  /// Attempt counter for task ids. Seeded from the clock, so ids also stay
  /// unique across runs (adopted tasks from a previous run keep theirs).
  int _attemptSeq = DateTime.now().microsecondsSinceEpoch;

  /// video name → verified local entry (only validated copies live here).
  final Map<String, VideoEntry> _downloaded = {};

  final Map<String, double> _progress = {}; // name → 0..1
  final Map<String, TaskStatus> _status = {}; // name → TaskStatus
  final Map<String, String> _taskGroups = {}; // name → notification group
  final ListQueue<VideoEntry> _pending = ListQueue(); // app-side queue
  final Set<String> _pendingNames = <String>{};
  final Set<String> _canceled = <String>{}; // names the user just cancelled

  /// name → task id of the completed attempt whose file [_finish] is still
  /// checking. Busy until promoted (or dropped), so nothing re-enqueues (and
  /// thereby deletes) a file while it is hashed, the lesson popup does not
  /// read it as stuck, and the batch does not settle before it is counted.
  final Map<String, String> _verifying = {};
  Future<void> _enqueueChain = Future<void>.value(); // serialises enqueues

  /// The plugin's re-enqueue of tasks a killed process lost (see
  /// [_rescheduleKilledTasks]); done once all of them are registered.
  Future<void> _rescheduling = Future<void>.value();

  /// A full cancel (or delete-all) emptied the batch before [_adopted]: what
  /// the reschedule brings back belonged to what was cancelled. It is
  /// neither claimed (see [_onUpdate]) nor adopted, and the sweeps stop it.
  bool _droppedLeftovers = false;

  bool _canceling = false;
  bool _progressTick = false; // notifying a per-file progress tick only
  bool _deletingAll = false;

  /// Bumped whenever a batch ends: it settles, or is cancelled or deleted.
  int _batchGeneration = 0;
  int _batchTotal = 0; // baked total of the current batch (notification/UI)
  int _batchBytes = 0; // baked byte total of the current batch (notification)
  int _batchFailed = 0; // videos of the current batch that failed
  int _deleteDone = 0;
  int _deleteTotal = 0;
  int _revision = 0; // bumped whenever the downloaded set changes
  final ValueNotifier<int> _revisionNotifier = ValueNotifier<int>(0);
  String? _remoteETag; // ETag of the persisted CDN manifest

  final Map<String, VideoEntry> _bundledByName = {}; // bundled manifest
  final Map<String, VideoEntry> _remoteByName = {}; // last CDN manifest
  final Map<String, VideoEntry> _catalogByName = {}; // bundled ← remote
  final Map<String, List<VideoEntry>> _lessonEntries = {};

  String _supportDir = '';
  String _root = '';
  bool _ready = false;
  bool _active = false;

  /// The batch's notification (Android) / Live Activity (iOS 26+).
  final BatchProgress _batchProgress = BatchProgress.instance;

  /// Background-stall detection (Android): where the batch stood when the
  /// app was paused (finished files, fetched bytes, which batch, when), and
  /// the check pending after a resume.
  static const _stallSettle = Duration(seconds: 5);
  static final bool _stallHints = !kIsWeb && Platform.isAndroid;
  ({int finished, int bytes, int generation, DateTime at})? _pausedBatch;
  Timer? _stallCheck;
  final StreamController<void> _backgroundStall =
      StreamController<void>.broadcast();

  /// Set while a user-started "download all" runs. The app-side queue lives
  /// in memory only: a killed process leaves only the native tasks (and
  /// those the plugin reschedules), so on the next launch this tells an
  /// interrupted download-all apart from a finished batch (see
  /// [_reportInterrupted]).
  static const _downloadAllKey = 'vsl_school.download_all_incomplete';
  bool _downloadAllMarked = false; // the persisted marker is set
  bool _downloadAllOwned = false; // ...by a download-all of this process
  Future<void> _markerWrite = Future<void>.value(); // serialises the writes

  /// False until [initialize] has adopted the previous run's native tasks,
  /// the rescheduled ones included (see [_adoptLate]): a batch that settles
  /// before that (a replayed update) is not the whole adopted batch, so the
  /// interrupted check waits for the adoption.
  bool _adopted = false;

  final Future<Set<String>> Function()? _referencedLoader;

  /// The lesson-referenced videos, loaded at startup when the marker is set.
  Set<String>? _referenced;

  final StreamController<int> _downloadAllInterrupted =
      StreamController<int>.broadcast();

  /// Fires (with how many videos are still missing) when a download-all of
  /// an earlier run turns out to have been cut short: once whatever it left
  /// running natively has settled, or right at startup if nothing was left.
  /// The home screen offers a resume; the batch reports no summary then.
  Stream<int> get downloadAllInterrupted => _downloadAllInterrupted.stream;

  /// Android only: after a resume, the running batch made no progress while
  /// the app was in the background although the device is online (see
  /// [backgroundStallSuspected]). Home shows a firewall/VPN hint.
  Stream<void> get backgroundStall => _backgroundStall.stream;

  /// False on bundled (full) APKs, web and unsupported platforms.
  bool get active => _active;
  bool get ready => _ready;
  int get downloadedCount => _downloaded.length;
  int get downloadedBytes => _downloaded.values.fold(0, (a, e) => a + e.size);
  Set<String> get downloadedNames => _downloaded.keys.toSet();
  int get downloadedLessonCount =>
      _downloaded.keys.map(lessonIdOf).whereType<String>().toSet().length;
  int get catalogLessonCount => _lessonEntries.length;

  /// Changes whenever a copy is added to or removed from the downloaded set
  /// (a cheap cache key: a remove plus an add keeps the count but not this).
  int get revision => _revision;

  /// [revision] as a listenable. It fires only when the downloaded set
  /// changes, not on progress ticks, so the home list can depend on it
  /// without rebuilding while a download runs.
  ValueListenable<int> get revisionListenable => _revisionNotifier;

  void _bumpRevision() {
    _revision++;
    _revisionNotifier.value = _revision;
  }

  /// How many of [names] have a verified local copy (the home tiles' state).
  int downloadedAmong(Iterable<String> names) =>
      names.where(_downloaded.containsKey).length;

  /// True once the user confirmed a download on mobile data this session;
  /// the warning is skipped for the rest of the session and resets on app
  /// start (plain field).
  bool mobileDataConfirmedThisSession = false;

  /// Running natively, or downloaded and still being verified.
  bool isBusy(String name) {
    final n = _baseName(name);
    if (_verifying.containsKey(n)) return true;
    final s = _status[n];
    return s != null && _isBusy(s);
  }

  /// Waiting in the app-side queue (not yet handed to the plugin).
  bool isPending(String name) => _pendingNames.contains(_baseName(name));

  double progressOf(String name) => _progress[name] ?? 0;

  /// Expected entry for a video: the CDN manifest's when known, else the
  /// bundled one.
  VideoEntry? entryFor(String name) => _catalogByName[_baseName(name)];

  VideoEntry? downloadedEntry(String name) => _downloaded[name];

  File fileFor(String name) => File('$_root/${_baseName(name)}.mp4');

  String _metaPath(String name) => '$_root/${_baseName(name)}.meta';

  String get _remotePath => '$_supportDir/$_remoteManifestName';

  String get _remoteETagPath => '$_supportDir/$_remoteETagName';

  /// ETag of the persisted CDN manifest, for a conditional update check.
  /// Null unless the manifest file itself exists: a 304 is only useful when
  /// there is something to reuse.
  String? get remoteManifestETag {
    final etag = _remoteETag;
    if (etag == null || _supportDir.isEmpty) return null;
    try {
      return File(_remotePath).existsSync() ? etag : null;
    } catch (_) {
      return null;
    }
  }

  /// The persisted CDN manifest (raw JSON, BOM stripped), or null when there
  /// is none or it cannot be read. Used when the CDN answers 304.
  Future<String?> persistedRemoteManifest() async {
    if (_supportDir.isEmpty) return null;
    try {
      final f = File(_remotePath);
      if (!f.existsSync()) return null;
      return stripBom(await f.readAsString());
    } catch (e) {
      debugPrint('[DOWNLOAD] read stored CDN manifest: $e');
      return null;
    }
  }

  /// Strips a stray '.mp4' so callers can pass either form; every internal
  /// map (sidecars, downloads, catalog) is keyed by extension-less names.
  static String _baseName(String name) {
    if (name.toLowerCase().endsWith('.mp4')) {
      return name.substring(0, name.length - 4);
    }
    return name;
  }

  /// Whether a verified, size-matching local copy exists right now.
  bool hasPlayableLocal(String name) {
    final n = _baseName(name);
    final meta = _downloaded[n];
    if (meta == null) return false;
    try {
      final f = fileFor(n);
      return f.existsSync() && f.lengthSync() == meta.size;
    } catch (_) {
      return false;
    }
  }

  /// Resolves how a video filename plays ('TOANL1KB01_02.mp4').
  ///
  /// Downloaded copies are trusted only together with a matching size (the
  /// play-time validity check); broken/missing copies fall back to streaming.
  VideoSource resolve(String rawName) {
    final name = _baseName(rawName);
    final meta = _downloaded[name];
    if (meta != null) {
      try {
        final f = fileFor(name);
        if (f.existsSync() && f.lengthSync() == meta.size) {
          return VideoSource.localFile;
        }
      } catch (_) {}
      // Invalid copy (corrupt / missing) — falls through; the sweep
      // deletes it at next startup.
    }
    if (CdnConfig.useCdn) return VideoSource.network;
    return VideoSource.asset;
  }

  // ── Init ─────────────────────────────────────────────────────────────────

  Future<void> initialize() async {
    if (_ready) return; // idempotent: a second call must not double-listen
    _ready = true;
    WidgetsBinding.instance.addObserver(this);
    try {
      _active = !kIsWeb &&
          CdnConfig.useCdn &&
          (Platform.isAndroid || Platform.isIOS);
      if (!_active) {
        notifyListeners();
        return;
      }
      // Every repaint of the banner also moves the system progress.
      addListener(_syncProgress);
      _batchProgress.onCancel = () => unawaited(cancelBatch());
      // Order matters. The directory and the catalog must exist before the
      // first update arrives (a completion is verified against them), and
      // the listener must be registered before start(), which replays what
      // happened while the app was closed.
      final base = await getApplicationSupportDirectory();
      _supportDir = base.path;
      _root = '${base.path}/$_dirName';
      await Directory(_root).create(recursive: true);
      await _loadCatalog();
      await _sweepAndLoad();
      await _loadDownloadAllMarker();
      _dl.updates.listen(_onUpdate, onError: (Object e) {
        debugPrint('[DOWNLOAD] update stream error: $e');
      });
      // Limit to a few concurrent downloads so Wi-Fi browsers and calls
      // keep bandwidth to themselves.
      await _dl.configure(
          globalConfig: (Config.holdingQueue, (_maxConcurrent, null, null)));
      // No plugin notifications: the batch progress is app-owned (see
      // BatchProgress). The plugin's own reschedule would run on a timer,
      // after the adoption below: it runs here, before it (see
      // _rescheduleKilledTasks).
      await _dl.start(autoCleanDatabase: true, doRescheduleKilledTasks: false);
      final rescheduled = await _rescheduleKilledTasks();
      await _adoptNativeTasks();
      _adopted = rescheduled;
      // Launched by the Cancel action of a notification the previous
      // process left behind: that batch is still running natively (or is
      // still being rescheduled).
      // Always consumed: launchedByCancel() also removes that leftover
      // notification, which must go even when no batch survived (it would
      // otherwise sit there until its timeout). Either way nothing resumes.
      final launchCancel = await _batchProgress.consumeLaunchCancel();
      if (launchCancel) {
        if (_batchTotal > 0 || !rescheduled) {
          unawaited(cancelBatch());
        } else {
          _setDownloadAllMarker(false);
        }
      } else if (rescheduled) {
        _checkInterrupted();
      }
      // The reschedule outlasted the wait: the rest is adopted (and the
      // interrupted check made) once it is done.
      if (!rescheduled) unawaited(_rescheduling.then((_) => _adoptLate()));
    } catch (e) {
      debugPrint('[DOWNLOAD] init failed: $e');
      _active = false;
    }
    notifyListeners();
  }

  /// Loads the bundled manifest, then overlays the last CDN manifest the
  /// update check persisted (sizes + sha256 for verification).
  Future<void> _loadCatalog() async {
    try {
      final raw = await rootBundle.loadString('data/json/videos.json');
      final m = Manifest.fromJson(
          jsonDecode(stripBom(raw)) as Map<String, dynamic>);
      _lessonEntries
        ..clear()
        ..addAll(m.lessons);
      _bundledByName
        ..clear()
        ..addAll(m.byName);
    } catch (e) {
      debugPrint('[DOWNLOAD] manifest unavailable: $e');
    }
    try {
      final f = File(_remotePath);
      if (f.existsSync()) {
        final m = Manifest.fromJson(jsonDecode(stripBom(await f.readAsString()))
            as Map<String, dynamic>);
        _remoteByName
          ..clear()
          ..addAll(m.byName);
        // Only trusted next to a manifest that parsed: a 304 reuses it.
        final tag = File(_remoteETagPath);
        if (tag.existsSync()) {
          final etag = (await tag.readAsString()).trim();
          _remoteETag = etag.isEmpty ? null : etag;
        }
      }
    } catch (e) {
      debugPrint('[DOWNLOAD] stored CDN manifest unreadable: $e');
    }
    _rebuildCatalog();
  }

  void _rebuildCatalog() {
    _catalogByName
      ..clear()
      ..addAll(_bundledByName)
      ..addAll(_remoteByName);
  }

  /// Takes over a CDN manifest the update check just fetched: it is
  /// persisted (so the next start verifies against it too) and overlaid on
  /// the bundled catalog, so downloads of changed files verify against what
  /// the CDN serves now. Nothing is downloaded or deleted here.
  ///
  /// [etag] is persisted next to it for the next conditional check.
  Future<void> adoptRemoteManifest(String raw, Manifest manifest,
      {String? etag}) async {
    if (!_active || _supportDir.isEmpty) return;
    _remoteByName
      ..clear()
      ..addAll(manifest.byName);
    _rebuildCatalog();
    // Tasks in flight fetch the current CDN bytes: verify them against it.
    _expect.updateAll((_, e) => _catalogByName[e.name] ?? e);
    // Order matters: the old ETag goes first and the new one is written
    // last, so an interrupted write can never pair a fresh ETag with a stale
    // or half-written manifest (the worst case is one unconditional fetch).
    _remoteETag = null;
    try {
      final tag = File(_remoteETagPath);
      if (tag.existsSync()) await tag.delete();
      await File(_remotePath).writeAsString(raw, flush: true);
      if (etag != null && etag.isNotEmpty) {
        await tag.writeAsString(etag, flush: true);
        _remoteETag = etag;
      }
    } catch (e) {
      debugPrint('[DOWNLOAD] persist CDN manifest: $e');
    }
  }

  /// Loads verified downloads; removes incomplete/corrupt leftovers (see
  /// [sweepDownloads]).
  Future<void> _sweepAndLoad() async {
    final kept = await sweepDownloads(_root,
        catalog: _catalogByName, bundled: _bundledByName);
    if (kept.isEmpty) return;
    _downloaded.addAll(kept);
    _bumpRevision();
  }

  Future<void> _loadDownloadAllMarker() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _downloadAllMarked = prefs.getBool(_downloadAllKey) ?? false;
    } catch (e) {
      debugPrint('[DOWNLOAD] marker read: $e');
    }
    if (!_downloadAllMarked) return;
    // Needed to count what is still missing (see _reportInterrupted).
    try {
      _referenced = await _referencedLoader?.call();
    } catch (e) {
      debugPrint('[DOWNLOAD] referenced videos: $e');
    }
  }

  /// Sets (a download-all of this process starts) or clears the persisted
  /// download-all marker.
  void _setDownloadAllMarker(bool on) {
    _downloadAllOwned = on;
    if (_downloadAllMarked == on) return;
    _downloadAllMarked = on;
    _markerWrite = _markerWrite.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        if (on) {
          await prefs.setBool(_downloadAllKey, true);
        } else {
          await prefs.remove(_downloadAllKey);
        }
      } catch (e) {
        debugPrint('[DOWNLOAD] marker write: $e');
      }
    });
  }

  /// A download-all of an earlier run is over as far as this run can tell
  /// (whatever it adopted has settled). If videos are still missing, offers
  /// a resume through [downloadAllInterrupted] and returns true. The marker
  /// goes either way: the prompt is shown once, a resume sets it again.
  bool _reportInterrupted() {
    final referenced = _referenced ??
        {
          for (final list in _lessonEntries.values)
            for (final e in list) e.name,
        };
    final left = remainingEntries(referenced).length;
    _setDownloadAllMarker(false);
    if (left == 0) return false;
    _downloadAllInterrupted.add(left);
    return true;
  }

  /// Records a verified copy and writes its sidecar.
  Future<void> _promote(String name, int size, String sha) async {
    final entry = VideoEntry(name: name, size: size, sha256: sha);
    _downloaded[name] = entry;
    _bumpRevision();
    await _writeMeta(_root, entry);
  }

  /// How long start-up waits for [_rescheduleKilledTasks] before it goes on
  /// without it (home waits for start-up).
  static const _rescheduleWait = Duration(seconds: 10);

  /// Re-enqueues the tasks the plugin's database still records as queued or
  /// running but the native side no longer has: its holding queue lives in
  /// memory only, so a killed process loses a whole background flush.
  ///
  /// Runs before the adoption, so the rescheduled tasks are native by then:
  /// adopted into the batch (banner, notification, cancel) and counted as
  /// busy before the interrupted check. Never throws; false when it is still
  /// running after [_rescheduleWait] (its rest is adopted by [_adoptLate]).
  Future<bool> _rescheduleKilledTasks() async {
    final done = _dl.rescheduleKilledTasks().then<void>((r) {
      final (ok, failed) = r;
      if (ok.isNotEmpty || failed.isNotEmpty) {
        debugPrint('[DOWNLOAD] rescheduled ${ok.length} killed tasks '
            '(${failed.length} failed)');
      }
    }, onError: (Object e) {
      debugPrint('[DOWNLOAD] reschedule: $e');
    });
    _rescheduling = done;
    var settled = true;
    await done.timeout(_rescheduleWait, onTimeout: () {
      settled = false;
    });
    return settled;
  }

  /// The reschedule outlasted start-up and is done now: adopts what it
  /// re-enqueued since, stops duplicates of attempts made meanwhile (and,
  /// after a cancel, the leftovers), and makes the interrupted check
  /// start-up deferred.
  Future<void> _adoptLate() async {
    await _adoptNativeTasks();
    await _cancelNative(const [], sweepGroup: true)
        .timeout(const Duration(seconds: 10))
        .catchError((Object err) {
      debugPrint('[DOWNLOAD] late sweep: $err');
    });
    _adopted = true;
    _checkInterrupted();
    notifyListeners();
  }

  /// A download-all of an earlier run was cut short: its adopted rest
  /// reports when it settles (it may already have, e.g. a replayed update
  /// while adopting: then settle now); with nothing of it left running, say
  /// so now.
  void _checkInterrupted() {
    if (!_downloadAllMarked || _downloadAllOwned) return;
    if (_batchTotal > 0) {
      _settleBatch();
    } else {
      _reportInterrupted();
    }
  }

  /// Re-attaches tasks that survived the previous app run (still queued or
  /// running natively, or rescheduled), so the banner shows them and cancel
  /// / delete-all can stop them. Each gets its expected size/sha256 from the
  /// merged catalog (see [_adopt]).
  Future<void> _adoptNativeTasks() async {
    // Emptied by a cancel during a late reschedule: its leftovers go to the
    // sweep instead.
    if (_droppedLeftovers) return;
    try {
      final tasks = await _dl.allTasks(group: _taskGroup);
      for (final t in tasks) {
        // Already known (a replayed update tracked it, and may already have
        // ended it), or the name has a newer attempt of its own.
        if (_attempts.containsKey(t.taskId) ||
            _current.containsKey(_nameOf(t))) {
          continue;
        }
        _track(t);
        _adopt(t);
      }
    } catch (e) {
      debugPrint('[DOWNLOAD] adopt tasks: $e');
    }
  }

  /// Makes [task] the current attempt for its video. A replaced attempt
  /// will not be verified any more.
  void _track(Task task) {
    final name = _nameOf(task);
    final previous = _current[name];
    if (previous != null && previous != task.taskId) _expect.remove(previous);
    _attempts[task.taskId] = name;
    _current[name] = task.taskId;
  }

  /// Tracks a native task this run did not enqueue, as part of the batch.
  void _adopt(Task task) {
    final name = _nameOf(task);
    _taskGroups[name] = task.group;
    _status[name] ??= TaskStatus.enqueued;
    _progress.putIfAbsent(name, () => 0);
    final expected = _catalogByName[name];
    if (expected != null) _expect[task.taskId] = expected;
    if (task.group == _taskGroup) {
      _batchTotal++;
      _batchBytes += expected?.size ?? 0;
    }
  }

  // ── Events ───────────────────────────────────────────────────────────────

  void _onUpdate(TaskUpdate update) {
    final task = update.task;
    final name = _attempts[task.taskId] ?? _nameOf(task);
    final current = _current[name];
    if (current != task.taskId) {
      // An attempt this run already cancelled or replaced (its acks trickle
      // in late), or a leftover from a previous run while this run has an
      // attempt of its own for the file: neither may touch the current state.
      if (current != null || _attempts.containsKey(task.taskId)) return;
      // A task from a previous run (replayed by start(), or rescheduled by
      // the plugin) becomes the current attempt for its video. Only a status
      // claims it: a stray progress tick alone does not.
      if (update is! TaskStatusUpdate) return;
      // Not after a cancel emptied the batch while the reschedule still ran
      // (see _droppedLeftovers): such a leftover lands only to be stopped.
      if (_droppedLeftovers) return;
      _track(task);
    }
    // A cancelled task keeps emitting acks (and its notification worker keeps
    // running) for a while; none of that may move the in-app banner again.
    if (_canceled.contains(name)) return;
    // Already being verified: a repeated `complete` (or a late tick) must not
    // verify twice or move the state.
    if (_verifying[name] == task.taskId) return;
    if (update is TaskProgressUpdate) {
      // Per-file progress (popup bar, lesson %): only the map moves. Negative
      // values are the plugin's status sentinels, and ticks for a task that
      // is not running natively are late or replayed.
      final s = _status[name];
      final p = update.progress;
      if (p < 0 || s == null || !_isBusy(s) || _progress[name] == p) return;
      _progress[name] = p > 1 ? 1.0 : p;
      // The batch notification counts files, not percentages: no re-post.
      _progressTick = true;
      try {
        notifyListeners();
      } finally {
        _progressTick = false;
      }
      return;
    } else if (update is TaskStatusUpdate) {
      final status = update.status;
      _status[name] = status;
      // A task this run never enqueued (left over from a previous run, or
      // rescheduled by the plugin) joins the batch.
      if (_isBusy(status) && !_taskGroups.containsKey(name)) {
        _adopt(task);
      }
      if (status == TaskStatus.complete) {
        // Busy from here until _finish has promoted or dropped the file
        // (set before its first await): it stays counted, and the batch
        // settles only once it is.
        _verifying[name] = task.taskId;
        _progress[name] = 1.0;
        unawaited(_finish(name, task));
      } else {
        if (!_isBusy(status)) {
          _progress.remove(name);
          // Terminal: no verification is coming.
          _expect.remove(task.taskId);
        }
        // Cancel is not a failure (not counted as one), but both end the
        // task the same way here.
        if (isFailure(status)) {
          if (status != TaskStatus.canceled) _batchFailed++;
          _taskGroups.remove(name);
          _settleBatch();
        }
      }
      // Top the native queue back up as slots free up.
      _refillBatch();
    }
    notifyListeners();
  }

  static bool _isBusy(TaskStatus s) =>
      s == TaskStatus.enqueued ||
      s == TaskStatus.running ||
      s == TaskStatus.waitingToRetry ||
      s == TaskStatus.paused;

  /// `true` for statuses meaning the task will not complete unaided.
  static bool isFailure(TaskStatus s) =>
      s == TaskStatus.failed ||
      s == TaskStatus.canceled ||
      s == TaskStatus.notFound;

  /// Cancelled, or wiped by a running delete-all: the copy is unwanted.
  bool _unwanted(String name) => _canceled.contains(name) || _deletingAll;

  Future<void> _finish(String name, Task task) async {
    // A cancel or a fresh attempt for the same file can land while this one
    // is being verified.
    bool current() => _current[name] == task.taskId;
    _verifying[name] = task.taskId; // before the first await (see _onUpdate)
    // Tasks adopted from a previous run have no expectation of their own:
    // the catalog still verifies them.
    final expected = _expect.remove(task.taskId) ?? entryFor(name);
    final file = fileFor(name);
    try {
      if (!file.existsSync()) {
        throw FileSystemException('missing after download', file.path);
      }
      final actual = file.lengthSync();
      if (expected != null && expected.sizeKnown && actual != expected.size) {
        throw FileSystemException(
            'size mismatch for $name ($actual != ${expected.size})', file.path);
      }
      var sha = '';
      final expectedSha = expected?.sha256 ?? '';
      if (expectedSha.isNotEmpty) {
        // Off the UI isolate: hashing a large video would drop frames.
        sha = await compute(_sha256OfFile, file.path);
        if (sha != expectedSha) {
          throw FileSystemException('sha mismatch for $name', file.path);
        }
      }
      // Checked last: a cancel may land while the hash is computed.
      if (_unwanted(name) || !current()) {
        throw FileSystemException('$name no longer wanted', file.path);
      }
      await _promote(name, actual, sha);
    } catch (e) {
      debugPrint('[DOWNLOAD] verify failed: $e');
      // A newer attempt owns the file name now; its copy is not ours to drop.
      // Otherwise the whole local copy goes (file, sidecar and entry): an
      // entry left behind without its file would make download-all and the
      // lesson download skip the name as already downloaded.
      if (current() || _current[name] == null) _discardLocal(name);
      if (!_unwanted(name) && current()) {
        _status[name] = TaskStatus.failed;
        _batchFailed++;
      }
    }
    if (current()) {
      _progress.remove(name);
      _taskGroups.remove(name);
    }
    // Only by this attempt: a newer one may be verifying the same name.
    if (_verifying[name] == task.taskId) _verifying.remove(name);
    // The slot counted as busy while verifying: top the queue back up, then
    // settle (the failure above is already counted).
    _refillBatch();
    _settleBatch();
    notifyListeners();
  }

  static String _nameOf(Task task) => _baseName(task.filename);

  // ── App-side queue ───────────────────────────────────────────────────────

  /// A fresh attempt for [e], registered as its current one (expected entry
  /// included). Every attempt gets its own task id; the file name stays
  /// `<name>.mp4`.
  DownloadTask _newTask(VideoEntry e, String group) {
    final task = DownloadTask(
      taskId: '${e.name}.mp4#${_attemptSeq++}',
      group: group,
      url: '${CdnConfig.baseUrl}/videos/${e.name}.mp4',
      filename: '${e.name}.mp4',
      baseDirectory: BaseDirectory.applicationSupport,
      directory: _dirName,
      allowPause: true, // resumes across Android's 9-min Worker cycles
      retries: 2,
      // Batch files show per-file progress (iOS lesson popup, lesson app
      // bar %); the plugin's default is status changes only.
      updates: group == _taskGroup
          ? Updates.statusAndProgress
          : Updates.status,
    );
    _track(task);
    _expect[task.taskId] = entryFor(e.name) ?? e;
    return task;
  }

  /// Drops a local copy: file, sidecar and its verified entry.
  void _discardLocal(String name) {
    try {
      final file = fileFor(name);
      if (file.existsSync()) file.deleteSync();
      final sidecar = File(_metaPath(name));
      if (sidecar.existsSync()) sidecar.deleteSync();
    } catch (e) {
      debugPrint('[DOWNLOAD] discard $name: $e');
    }
    if (_downloaded.remove(name) != null) _bumpRevision();
  }

  /// Discards any old copy, then natively enqueues one task.
  ///
  /// Enqueues are serialised: a cancel can then wait for the chain and know
  /// every announced task is registered natively (otherwise it would race the
  /// plugin and cancel an id it does not know yet).
  void _enqueueNow(VideoEntry e, String group) {
    _discardLocal(e.name);
    _canceled.remove(e.name);
    _status[e.name] = TaskStatus.enqueued;
    _progress[e.name] = 0;
    final task = _newTask(e, group);
    _taskGroups[e.name] = group;
    _enqueueChain = _enqueueChain.then<void>((_) async {
      var ok = false;
      try {
        ok = await _dl.enqueue(task);
      } catch (err) {
        debugPrint('[DOWNLOAD] enqueue failed ($group): $err');
      }
      if (!ok) _enqueueFailed(task);
    });
  }

  /// The plugin refused a task, so it will never report back: mark it failed
  /// and free its slot instead of leaving it "busy" forever.
  void _enqueueFailed(Task task) {
    final name = _nameOf(task);
    // Cancelled or replaced meanwhile, or already reporting (so it did
    // register).
    if (_current[name] != task.taskId ||
        _canceled.contains(name) ||
        _status[name] != TaskStatus.enqueued) {
      return;
    }
    _status[name] = TaskStatus.failed;
    _batchFailed++;
    _taskGroups.remove(name);
    _expect.remove(task.taskId);
    _progress.remove(name);
    _refillBatch();
    _settleBatch();
    notifyListeners();
  }

  /// Tops the native queue back up to [_maxConcurrent] from [_pending].
  void _refillBatch() {
    while (_pending.isNotEmpty && busyBatchCount < _maxConcurrent) {
      final e = _pending.removeFirst();
      // The name is now native, not queued: the banner derives "finished" from
      // (total − busy − pending), so a stale pending name would pin it at 0.
      _pendingNames.remove(e.name);
      _enqueueNow(e, _taskGroup);
    }
  }

  /// Called when the app is backgrounded: hand the pending list to the native
  /// queue so downloads continue after the Dart isolate is suspended.
  ///
  /// Everything is flushed, on Android too. Task updates do reach Dart while
  /// the process lives, but a backgrounded process can be frozen or killed
  /// at any time, and then nothing would refill a partial window (downloads
  /// stalled until the app was reopened). The native holding queue keeps
  /// going without Dart, at [_maxConcurrent]. It lives in memory only: if the
  /// process dies, the plugin's database still records the tasks as queued,
  /// and [_rescheduleKilledTasks] re-enqueues them on the next start.
  void _flushPendingToNative() {
    if (_pending.isEmpty) return;
    final limit = _pending.length;
    final tasks = <DownloadTask>[];
    while (_pending.isNotEmpty && tasks.length < limit) {
      final e = _pending.removeFirst();
      _pendingNames.remove(e.name);
      _canceled.remove(e.name);
      // Registers the expected entry too, so background-flushed downloads
      // get the same size/sha256 verification as foreground ones.
      final task = _newTask(e, _taskGroup);
      _status[e.name] = TaskStatus.enqueued;
      _taskGroups[e.name] = _taskGroup;
      tasks.add(task);
    }
    _enqueueChain = _enqueueChain.then<void>((_) async {
      var results = const <bool>[];
      try {
        results = await _dl.enqueueAll(tasks);
      } catch (err) {
        debugPrint('[DOWNLOAD] flush failed: $err');
      }
      for (var i = 0; i < tasks.length; i++) {
        if (i >= results.length || !results[i]) _enqueueFailed(tasks[i]);
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _flushPendingToNative();
      _notePause();
    } else if (state == AppLifecycleState.resumed) {
      // Slots freed while we were away: top the native queue back up and let
      // the banner re-settle (e.g. after a batch finished in the background).
      _refillBatch();
      _settleBatch();
      notifyListeners();
      _checkStallAfterResume();
    }
  }

  /// A batch is running and not being cancelled (or deleted).
  bool get _batchRunning => _batchTotal > 0 && !_canceling && !_deletingAll;

  /// Remembers where the running batch stood when the app was paused.
  void _notePause() {
    _stallCheck?.cancel();
    _stallCheck = null;
    _pausedBatch = _stallHints && _batchRunning
        ? (
            finished: _batchState().finished,
            bytes: _fetchedBatchBytes(),
            generation: _batchGeneration,
            at: DateTime.now(),
          )
        : null;
  }

  /// Bytes the batch has fetched: its finished files, plus what the running
  /// ones have so far (per-file progress ticks, see [_progress]).
  int _fetchedBatchBytes() {
    var inFlight = 0.0;
    _taskGroups.forEach((n, g) {
      if (g == _taskGroup && isBusy(n)) {
        inFlight += (_progress[n] ?? 0) * (_catalogByName[n]?.size ?? 0);
      }
    });
    return _batchState().doneBytes + inFlight.round();
  }

  /// Once the updates held back while in the background had [_stallSettle]
  /// to arrive: reports through [backgroundStall] if the batch stalled.
  void _checkStallAfterResume() {
    final paused = _pausedBatch;
    _pausedBatch = null;
    if (paused == null) return;
    final away = DateTime.now().difference(paused.at);
    _stallCheck?.cancel();
    _stallCheck = Timer(_stallSettle, () async {
      _stallCheck = null;
      final running = _batchRunning;
      final stalled = backgroundStallSuspected(
        running: running,
        sameBatch: paused.generation == _batchGeneration,
        away: away,
        finishedBefore: paused.finished,
        finishedAfter: running ? _batchState().finished : paused.finished,
        bytesBefore: paused.bytes,
        bytesAfter: running ? _fetchedBatchBytes() : paused.bytes,
        online: await _online(),
      );
      // Still in front (a pause during the connectivity check drops it).
      if (stalled &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        _backgroundStall.add(null);
      }
    });
  }

  // ── Enqueueing ───────────────────────────────────────────────────────────

  bool _isBusyOrDone(String name) =>
      _downloaded.containsKey(name) ||
      isBusy(name) ||
      _pendingNames.contains(name);

  /// Downloads [entries], skipping busy/queued ones and, unless [replace],
  /// already-downloaded ones. With [replace] (content updates) an existing
  /// copy is dropped first (file, sidecar and entry) and fetched again.
  ///
  /// Returns how many videos were actually added (started now plus queued).
  /// At most [_maxConcurrent] run natively; the rest wait in the app-side
  /// queue. Everything here is the batch, shown by the app-owned
  /// notification (BatchProgress).
  ///
  /// [continued]: the user started this batch (download-all, update) from
  /// the foreground, so on iOS 26+ the system may keep the app running with
  /// a Live Activity while it downloads (batches of 20+ videos only). The
  /// per-lesson downloads leave it off.
  ///
  /// [downloadAll]: this is the user's "download all" (or its resume); it is
  /// remembered across a killed process until the batch settles (see
  /// [downloadAllInterrupted]). Lesson downloads and updates leave it off.
  int enqueueAll(List<VideoEntry> entries,
      {bool replace = false,
      bool continued = false,
      bool downloadAll = false}) {
    if (!_active || entries.isEmpty) return 0;
    _batchProgress.askPermission();
    final batchRunning = _batchTotal > 0;
    var outstanding = 0;
    _taskGroups.forEach((n, g) {
      if (g == _taskGroup && isBusy(n)) outstanding++;
    });
    final slots = (_maxConcurrent - outstanding).clamp(0, _maxConcurrent);
    var created = 0;
    var added = 0;
    var addedBytes = 0;
    for (final e in entries) {
      if (isBusy(e.name) || _pendingNames.contains(e.name)) continue;
      if (_downloaded.containsKey(e.name)) {
        if (!replace) continue;
        _discardLocal(e.name);
      }
      if (created < slots) {
        _enqueueNow(e, _taskGroup);
        created++;
      } else {
        _pending.add(e);
        _pendingNames.add(e.name);
        _canceled.remove(e.name);
      }
      added++;
      addedBytes += e.size;
    }
    if (added == 0) {
      notifyListeners();
      return 0;
    }
    // The in-app banner uses (total − busy − pending). Growing a running
    // batch adds exactly what was added, so neither the denominator nor the
    // finished count jumps; a fresh batch starts from what is outstanding.
    _batchTotal = nextBatchTotal(_batchTotal,
        outstanding: busyBatchCount + pendingBatchCount, added: added);
    // Bytes follow the same rule.
    final remaining = _remainingBatchBytes();
    final grown = batchRunning ? _batchBytes + addedBytes : 0;
    _batchBytes = grown > remaining ? grown : remaining;
    if (!batchRunning) _batchFailed = 0;
    if (downloadAll) _setDownloadAllMarker(true);
    _canceling = false; // a fresh batch wins over a lingering cancel state
    notifyListeners();
    if (continued) _batchProgress.startContinued();
    return added;
  }

  /// Catalog videos that some lesson plays ([referenced]) and that are not
  /// downloaded, busy or queued yet. Manifest files no lesson references are
  /// left out.
  List<VideoEntry> remainingEntries(Set<String> referenced) {
    if (!_active) return const [];
    return [
      for (final e in _catalogByName.values)
        if (referenced.contains(e.name) && !_isBusyOrDone(e.name)) e,
    ];
  }

  /// Moves [names] that wait in the app-side queue to its front (the lesson
  /// the user just opened should not wait behind a whole download-all).
  void prioritize(Iterable<String> names) {
    final wanted = {for (final n in names) _baseName(n)};
    final front = [
      for (final e in _pending)
        if (wanted.contains(e.name)) e,
    ];
    if (front.isEmpty) return;
    _pending.removeWhere((e) => wanted.contains(e.name));
    for (final e in front.reversed) {
      _pending.addFirst(e);
    }
    _refillBatch();
    notifyListeners();
  }

  bool allDownloaded(Iterable<String> names) =>
      names.isNotEmpty && names.every(_downloaded.containsKey);

  double lessonProgress(Iterable<String> names) {
    var sum = 0.0;
    var n = 0;
    for (final name in names) {
      if (_downloaded.containsKey(name)) {
        sum += 1.0;
      } else if (isBusy(name)) {
        sum += _progress[name] ?? 0;
      }
      n++;
    }
    return n == 0 ? 1.0 : sum / n;
  }

  /// Cancels in-flight tasks for [names]; downloaded copies are kept.
  ///
  /// Pending (app-side queued) entries are dropped too, and the UI settles
  /// before any native call, so cancelling never looks like "it kept going".
  Future<void> cancelTasks(Iterable<String> names) =>
      _cancelNames(names, visual: true);

  /// Cancels the current batch: in-flight tasks are canceled, app-side
  /// pending entries are dropped; downloaded copies are kept.
  Future<void> cancelBatch() => _cancelNames(
        [
          ..._pendingNames,
          ..._taskGroups.entries
              .where((e) => e.value == _taskGroup)
              .map((e) => e.key),
        ],
        batch: true,
        visual: true,
      );

  /// One cancel path for every caller.
  ///
  /// 1. Drops matching entries from the app-side queue and marks them
  ///    cancelled synchronously, then repaints — the banner switches to
  ///    "Đang huỷ…" immediately.
  /// 2. Only then waits for the enqueue chain and asks the plugin to cancel
  ///    the collected native ids (for a [batch], plus the group's native
  ///    tasks that are not a live attempt of this run, see [_cancelNative]),
  ///    with a timeout so the banner can never stick.
  /// 3. If that wait gave up (a large flush, or the reschedule of killed
  ///    tasks, still registering), cancels again once that has landed: a
  ///    cancel of a task not registered yet does nothing. The released ids
  ///    are never current again, and the sweep spares live attempts, so a
  ///    download started after the cancel survives.
  Future<void> _cancelNames(
    Iterable<String> names, {
    bool batch = false,
    bool visual = true,
  }) async {
    final targets = {for (final n in names) _baseName(n)};
    if (targets.isEmpty && !batch) return;
    final started = DateTime.now();
    final ids = <String>[];
    var droppedFromBatch = 0;
    var droppedBytes = 0;
    for (final n in targets) {
      final wasPending = _pendingNames.remove(n);
      if ((wasPending || _taskGroups[n] == _taskGroup)) {
        droppedFromBatch++;
        droppedBytes += _catalogByName[n]?.size ?? 0;
      }
      // The attempt stops being current: its late acks are ignored (see
      // _onUpdate), and a re-download gets a fresh id.
      final id = _current.remove(n);
      // Read before the status is overwritten below. Only attempts still
      // native: a verifying one is done there (its _finish drops the file).
      final s = _status[n];
      if (!wasPending && id != null && s != null && _isBusy(s)) ids.add(id);
      _canceled.add(n); // ignore the plugin's acks for this task
      if (id != null) _expect.remove(id); // no verification once cancelled
      _taskGroups.remove(n);
      _status[n] = TaskStatus.canceled;
      _progress.remove(n);
    }
    _pending.removeWhere((e) => targets.contains(e.name));
    // A partial cancel must not make the banner count cancelled items as
    // finished; a full batch cancel clears the total outright.
    if (batch) {
      _batchTotal = 0;
      _batchBytes = 0;
      _batchFailed = 0;
      _batchGeneration++;
      _setDownloadAllMarker(false); // cancelled or deleted: nothing to resume
      // What the reschedule still brings back belonged to what was just
      // cancelled: it must not come back (see _onUpdate, _adoptNativeTasks).
      if (!_adopted) _droppedLeftovers = true;
    } else if (droppedFromBatch > 0) {
      _batchTotal = (_batchTotal - droppedFromBatch).clamp(0, _batchTotal);
      _batchBytes = (_batchBytes - droppedBytes).clamp(0, _batchBytes);
    }
    _canceling = visual;
    _refillBatch(); // a partial cancel must not stall the rest of the batch
    notifyListeners();

    try {
      // Let announced enqueues register first, but never wait on a large
      // flush for long (nor fail on one): the banner must not stick.
      var registered = true;
      await _registrations
          .timeout(const Duration(seconds: 10), onTimeout: () {
        registered = false;
      }).catchError((Object err) {
        debugPrint('[DOWNLOAD] enqueue chain: $err');
      });
      if (!registered) {
        // Whatever of it registers after this pass would download unseen.
        unawaited(_registrations.then((_) => _cancelLate(ids, batch)));
      }
      // Never the whole group: downloads started while this cancel settles
      // (a new batch, a retry) are already registered, and must survive.
      await _cancelNative(ids, sweepGroup: batch)
          .timeout(const Duration(seconds: 10))
          .catchError((Object err) {
        debugPrint('[DOWNLOAD] cancel failed: $err');
      });
      if (visual) {
        final elapsed = DateTime.now().difference(started);
        if (elapsed < _cancelVisualMin) {
          await Future<void>.delayed(_cancelVisualMin - elapsed);
        }
      }
    } finally {
      _canceling = false;
      _settleBatch();
      notifyListeners();
    }
  }

  /// Every native registration announced so far: the enqueue chain and the
  /// reschedule of killed tasks. Never fails.
  Future<void> get _registrations =>
      Future.wait([_enqueueChain, _rescheduling]).then<void>((_) {},
          onError: (Object err) {
        debugPrint('[DOWNLOAD] registrations: $err');
      });

  /// The second pass of a cancel whose wait for [_registrations] gave up,
  /// run once they have landed (see [_cancelNames], step 3).
  Future<void> _cancelLate(List<String> ids, bool sweepGroup) async {
    try {
      await _cancelNative(ids, sweepGroup: sweepGroup);
    } catch (err) {
      debugPrint('[DOWNLOAD] late cancel: $err');
    }
    notifyListeners();
  }

  /// Cancels [ids] (the attempts a cancel released, collected before any
  /// await) and, with [sweepGroup], the group's native tasks this run does
  /// not track as a live attempt (see [nativeCancelIds]): leftovers of a
  /// previous run, stale attempts, tasks only a progress tick had seen.
  ///
  /// The sweep reads the native list now, but a download started after the
  /// cancel began is the live attempt of a tracked name by then, so it is
  /// never in it.
  Future<void> _cancelNative(List<String> ids,
      {required bool sweepGroup}) async {
    var native = const <Task>[];
    if (sweepGroup) {
      try {
        native = await _dl.allTasks(group: _taskGroup);
      } catch (err) {
        // Still cancel what was collected.
        debugPrint('[DOWNLOAD] list tasks for cancel: $err');
      }
    }
    // Evaluated after the await: whatever is live by now stays.
    final cancel = nativeCancelIds(
      collected: ids,
      native: native,
      current: _current,
      tracked: _taskGroups.keys.toSet(),
    );
    if (cancel.isEmpty) return;
    final doomed = cancel.toSet();
    for (final t in native) {
      if (!doomed.contains(t.taskId)) continue;
      final name = _nameOf(t);
      _expect.remove(t.taskId); // no verification once cancelled
      if (_current[name] == t.taskId) {
        // Current but never grouped: retire it like any cancelled attempt
        // (its acks are ignored from now on, see _onUpdate).
        _current.remove(name);
        _canceled.add(name);
        final s = _status[name];
        if (s != null && _isBusy(s)) _status[name] = TaskStatus.canceled;
        _progress.remove(name);
      }
    }
    await _dl.cancelTasksWithIds(cancel);
  }

  /// Clears the baked batch total once nothing is running or queued, and
  /// lets the notification report how the batch went (a cancelled batch has
  /// no total left and reports nothing).
  void _settleBatch() {
    if (busyBatchCount != 0 || pendingBatchCount != 0) return;
    if (_batchTotal > 0) {
      // The adopted rest of an earlier run's download-all: when videos are
      // still missing, the resume prompt replaces the summary (which would
      // read as complete), and _syncProgress clears the notification.
      // Before the adoption is done, the decision waits for initialize.
      final interrupted = _downloadAllMarked &&
          !_downloadAllOwned &&
          (!_adopted || _reportInterrupted());
      if (!interrupted) {
        // Before the repaint that follows: the summary replaces the progress
        // (a batch that ends without one is cleared by _syncProgress).
        final failed = _batchFailed.clamp(0, _batchTotal);
        _batchProgress.finish(done: _batchTotal - failed, failed: failed);
      }
    }
    // A download-all of this process ran to its end (failures included).
    if (_downloadAllOwned) _setDownloadAllMarker(false);
    if (_batchTotal > 0) _batchGeneration++;
    _batchTotal = 0;
    _batchBytes = 0;
    _batchFailed = 0;
  }

  /// Mirrors the batch into its notification / Live Activity on every
  /// repaint (BatchProgress throttles; the state is read only when posted).
  void _syncProgress() {
    // A per-file tick changes no count the notification shows.
    if (_progressTick) return;
    if (_canceling) {
      _batchProgress.canceling();
    } else if (_batchTotal > 0) {
      _batchProgress.update(_batchState);
    } else {
      _batchProgress.clear(); // cancelled or deleted: no summary
    }
  }

  /// The banner's numbers, plus bytes.
  BatchState _batchState() {
    final total = _batchTotal;
    final left = busyBatchCount + pendingBatchCount;
    final remaining = _remainingBatchBytes();
    final totalBytes = remaining > _batchBytes ? remaining : _batchBytes;
    return BatchState(
      finished: (total - left).clamp(0, total),
      total: total,
      doneBytes: totalBytes - remaining,
      totalBytes: totalBytes,
    );
  }

  /// Bytes of the batch videos still in flight or queued.
  int _remainingBatchBytes() {
    var bytes = 0;
    _taskGroups.forEach((n, g) {
      if (g == _taskGroup && isBusy(n)) bytes += _catalogByName[n]?.size ?? 0;
    });
    for (final e in _pending) {
      bytes += e.size;
    }
    return bytes;
  }

  /// In-flight batch downloads (the notification group).
  int get busyBatchCount => _taskGroups.entries
      .where((e) => e.value == _taskGroup && isBusy(e.key))
      .length;

  /// Batch videos waiting in the app-side queue.
  int get pendingBatchCount => _pendingNames.length;

  /// The baked total of the current batch (0 when idle).
  int get batchTotal => _batchTotal;

  /// True while a cancel is being settled (banner shows an indeterminate bar).
  bool get canceling => _canceling;

  /// Deletion progress for the in-app banner (0/0 when idle).
  int get deleteDone => _deleteDone;
  int get deleteTotal => _deleteTotal;

  /// Deletes every downloaded copy, canceling in-flight tasks first.
  /// Reports progress via [deleteDone]/[deleteTotal] for the in-app banner.
  Future<int> deleteAll() async {
    if (_deletingAll) return 0; // already deleting (double tap)
    _deletingAll = true;
    try {
      _pending.clear();
      _pendingNames.clear();
      // Only active work needs cancelling — walking the whole catalog would
      // mark hundreds of untouched videos "cancelled" for nothing.
      await _cancelNames(_taskGroups.keys.toList(), batch: true, visual: false);
      final names = _downloaded.keys.toList();
      if (names.isEmpty) return 0;
      _deleteTotal = names.length;
      _deleteDone = 0;
      notifyListeners();
      var removed = 0;
      for (final name in names) {
        if (_removeOne(name)) removed++;
        _deleteDone++;
        notifyListeners();
        // Yield so the banner can repaint between files.
        await Future<void>.delayed(Duration.zero);
      }
      return removed;
    } finally {
      _deletingAll = false;
      _deleteDone = 0;
      _deleteTotal = 0;
      notifyListeners();
    }
  }

  /// Deletes the given local copies (e.g. files the CDN no longer has).
  /// Returns how many were removed.
  int removeDownloads(Iterable<String> names) {
    var removed = 0;
    for (final name in names) {
      if (_removeOne(_baseName(name))) removed++;
    }
    if (removed > 0) notifyListeners();
    return removed;
  }

  bool _removeOne(String name) {
    if (!_downloaded.containsKey(name)) return false;
    try {
      final f = fileFor(name);
      if (f.existsSync()) f.deleteSync();
      final m = File(_metaPath(name));
      if (m.existsSync()) m.deleteSync();
    } catch (e) {
      debugPrint('[DOWNLOAD] remove $name: $e');
      return false;
    }
    _downloaded.remove(name);
    _bumpRevision();
    return true;
  }

  // ── Network detection (Wi-Fi / mobile-data UX) ──────────────────────────

  Future<NetworkKind> networkKind() async {
    final r = await Connectivity().checkConnectivity();
    if (r.contains(ConnectivityResult.wifi) ||
        r.contains(ConnectivityResult.ethernet)) {
      return NetworkKind.wifi;
    }
    if (r.every((c) => c == ConnectivityResult.none)) {
      return NetworkKind.offline; // also true for an empty result
    }
    return NetworkKind.mobile;
  }

  /// Whether any network is connected (false if that can't be told).
  Future<bool> _online() async {
    try {
      return await networkKind() != NetworkKind.offline;
    } catch (e) {
      debugPrint('[DOWNLOAD] connectivity: $e');
      return false;
    }
  }
}

/// Parses the whole CDN manifest (same layout as the bundled
/// data/json/videos.json) for update checks.
class Manifest {
  final String version;
  final Map<String, List<VideoEntry>> lessons;
  final List<VideoEntry> extras;
  final Map<String, VideoEntry> byName;

  const Manifest(this.version, this.lessons, this.extras, this.byName);

  static Manifest fromJson(Map<String, dynamic> j) {
    final lessons = <String, List<VideoEntry>>{};
    final byName = <String, VideoEntry>{};
    final jm = (j['lessons'] as Map<String, dynamic>?) ?? {};
    jm.forEach((k, v) {
      final list = [
        for (final e in (v as List).cast<Map<String, dynamic>>())
          VideoEntry.fromJson(e)
      ];
      lessons[k] = list;
      for (final e in list) {
        byName[e.name] = e;
      }
    });
    final extras = [
      for (final e
          in ((j['extras'] as List?) ?? const []).cast<Map<String, dynamic>>())
        VideoEntry.fromJson(e)
    ];
    for (final e in extras) {
      byName[e.name] = e;
    }
    return Manifest((j['version'] as String?) ?? '', lessons, extras, byName);
  }
}
