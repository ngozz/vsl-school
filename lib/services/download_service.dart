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

/// Synchronous (it is tiny), so nothing can change between the last check of
/// a copy and its move into place.
void _writeMeta(String root, VideoEntry e) {
  try {
    File('$root/${e.name}.meta').writeAsStringSync(
        jsonEncode({'name': e.name, 'size': e.size, 'sha256': e.sha256}));
  } catch (err) {
    debugPrint('[DOWNLOAD] sidecar of ${e.name}: $err');
  }
}

/// Subdirectory of the download directory where downloads land. A file is
/// verified there and only then moved over the copy in use, so an update that
/// is cancelled, fails or is cut short never costs the old copy.
const _stagingName = '.staging';

/// Moves the verified staged copy of [name] over the one in [root].
///
/// Its sidecar is already in staging, so a crash between the two renames
/// leaves a staged sidecar next to the swapped file, and the next start
/// finishes the move (see [_recoverStaged]). Throws only if the video itself
/// could not be moved; the old copy is untouched then.
@visibleForTesting
void commitStaged(String root, String name) {
  File('$root/$_stagingName/$name.mp4').renameSync('$root/$name.mp4');
  try {
    File('$root/$_stagingName/$name.meta').renameSync('$root/$name.meta');
  } catch (e) {
    debugPrint('[DOWNLOAD] sidecar of $name: $e'); // healed at next start
  }
}

/// Finishes the moves a killed process left halfway. A staged sidecar is only
/// written after verification, so a staged video matching it is good, and a
/// staged sidecar without its video belongs to a video already moved.
void _recoverStaged(String root) {
  final staging = '$root/$_stagingName';
  final dir = Directory(staging);
  if (!dir.existsSync()) return;
  for (final f in dir.listSync().whereType<File>().toList()) {
    final file = f.uri.pathSegments.last;
    if (!file.toLowerCase().endsWith('.meta')) continue;
    final name = file.substring(0, file.length - 5);
    try {
      final meta = _readMeta(staging, name);
      final video = File('$staging/$name.mp4');
      final moved = File('$root/$name.mp4');
      if (meta != null && video.existsSync()) {
        if (video.lengthSync() == meta.size) {
          commitStaged(root, name);
          continue;
        }
      } else if (meta != null &&
          moved.existsSync() &&
          moved.lengthSync() == meta.size) {
        f.renameSync('$root/$name.meta');
        continue;
      }
      f.deleteSync();
    } catch (e) {
      debugPrint('[DOWNLOAD] recover $name: $e');
    }
  }
}

/// Deletes the staged files no download will claim any more: last modified
/// before [before] and not of a name to [keep] (one still in flight).
@visibleForTesting
void clearStagedOrphans(String root,
    {required bool Function(String name) keep, required DateTime before}) {
  try {
    final dir = Directory('$root/$_stagingName');
    if (!dir.existsSync()) return;
    for (final f in dir.listSync().whereType<File>().toList()) {
      final file = f.uri.pathSegments.last;
      final dot = file.lastIndexOf('.');
      if (keep(dot <= 0 ? file : file.substring(0, dot))) continue;
      if (f.lastModifiedSync().isBefore(before)) f.deleteSync();
    }
  } catch (e) {
    debugPrint('[DOWNLOAD] staging: $e');
  }
}

/// Whether the persisted CDN manifest [remote] is older than the [bundled]
/// one (an app update shipped newer data). Versions are ISO timestamps;
/// anything else can't be compared and counts as not older.
@visibleForTesting
bool manifestIsOlder(String remote, String bundled) {
  final r = DateTime.tryParse(remote);
  final b = DateTime.tryParse(bundled);
  return r != null && b != null && r.isBefore(b);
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
/// Then every other listed file (broken copies, orphaned sidecars, junk) is
/// deleted. Files that appear while the sweep runs are left alone. Moves out
/// of the staging directory that were cut short are finished first.
///
/// Plain dart:io, no plugin channels: it runs in an isolate and in tests.
@visibleForTesting
Future<Map<String, VideoEntry>> sweepDownloads(
  String root, {
  required Map<String, VideoEntry> catalog,
  required Map<String, VideoEntry> bundled,
}) async {
  final kept = <String, VideoEntry>{};
  try {
    _recoverStaged(root);
    final files = Directory(root).listSync().whereType<File>().toList();
    for (final f in files) {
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
          _writeMeta(root, healed);
          break;
        }
      }
    }
    // Anything still without a valid sidecar is broken: clean it up.
    for (final f in files) {
      final p = f.uri.pathSegments.last;
      final lower = p.toLowerCase();
      if (lower.endsWith('.mp4')) {
        if (kept.containsKey(p.substring(0, p.length - 4))) continue;
      } else if (lower.endsWith('.meta')) {
        // Orphaned sidecars go too.
        if (kept.containsKey(p.substring(0, p.length - 5))) continue;
      }
      // Broken copy, orphaned sidecar or unknown junk.
      if (f.existsSync()) await f.delete();
    }
  } catch (e) {
    debugPrint('[DOWNLOAD] sweep: $e');
  }
  return kept;
}

/// [sweepDownloads] with one argument, for [compute].
Future<Map<String, VideoEntry>> _sweepJob(
        (String, Map<String, VideoEntry>, Map<String, VideoEntry>) job) =>
    sweepDownloads(job.$1, catalog: job.$2, bundled: job.$3);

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
/// Downloads land in a staging directory ([_stagingName]). Every finished one
/// is verified there (size, then sha256 when known) and then moved into place
/// with a sidecar `<name>.meta` file, replacing an older copy only at that
/// moment. Startup sweeps remove anything that lacks a valid sidecar.
///
/// Expected sizes and hashes come from a merged catalog: the bundled
/// data/json/videos.json overlaid by the last CDN manifest the update check
/// fetched (persisted as [_remoteManifestName]), so files changed on the CDN
/// still verify. A download that does not match refreshes that manifest once
/// and is fetched once more (see [_finish]).
///
/// The app itself is the download queue: at most [_maxConcurrent] tasks are
/// native (WorkManager) at a time, refilled from an app-side pending list.
/// Every native registration and every cancel schedules a notification
/// worker, so keeping the registered set small is what keeps the notification
/// (and cancels) quiet — concurrency alone is already bounded by the plugin's
/// native holding queue.
///
/// When the app is backgrounded the whole pending list is handed to the
/// native queue. A lesson the user asks for goes to the native queue at once
/// and ahead of the batch there (see [prioritize]). Task updates do reach
/// Dart while the process lives, but the OS may freeze or kill a backgrounded
/// process at any time, and then nothing on the Dart side would refill a
/// partial window; the native holding queue drips the tasks at
/// [_maxConcurrent] on its own, without Dart. The plugin posts no
/// notifications, so a large native queue no longer schedules notification
/// jobs per task.
class DownloadService extends ChangeNotifier with WidgetsBindingObserver {
  /// [referencedVideos] lists the videos some lesson plays (see
  /// [remainingEntries]); it is read at startup only when a download-all of
  /// an earlier run may have been interrupted. [refreshManifest] runs an
  /// update check (see [_refreshManifestOnce]). The rest is for tests.
  DownloadService({
    Future<Set<String>> Function()? referencedVideos,
    this._refreshManifest,
    @visibleForTesting FileDownloader? downloader,
    @visibleForTesting Future<Directory> Function()? supportDirectory,
    @visibleForTesting Future<String> Function()? bundledManifest,
    @visibleForTesting bool? supported,
  })  : _referencedLoader = referencedVideos,
        _testDownloader = downloader,
        _supportDirectory = supportDirectory ?? getApplicationSupportDirectory,
        _bundledManifest = bundledManifest ??
            (() => rootBundle.loadString('data/json/videos.json')),
        _supported = supported ??
            (!kIsWeb &&
                CdnConfig.useCdn &&
                (Platform.isAndroid || Platform.isIOS));

  static const _dirName = 'videos';
  static const _remoteManifestName = 'remote_videos.json';
  static const _remoteETagName = 'remote_videos.etag';
  static const _taskGroup = 'vsl_downloads';
  static const _maxConcurrent = 3;

  /// Where the plugin writes: inside [_dirName], so it shares its volume (the
  /// final move is a rename) and its backup exclusion.
  static const _stagingDir = '$_dirName/$_stagingName';

  /// Queue priorities (lower goes first). Never below 5: Android would run
  /// those tasks as expedited work, which the plugin stops after 2 minutes,
  /// and the CDN cannot resume.
  static const _userPriority = 5;
  static const _batchPriority = 6;

  /// Records kept in the plugin's database. Far above the catalog size: a
  /// record dropped while its task still waits could not be rescheduled after
  /// a kill. Settled ones are deleted by [_retire].
  static const _maxRecords = 5000;

  /// Visual minimum for the "Đang huỷ…" state, so a fast cancel still reads
  /// as feedback instead of a flicker.
  static const _cancelVisualMin = Duration(milliseconds: 550);

  final FileDownloader? _testDownloader;
  late final FileDownloader _dl = _testDownloader ?? FileDownloader();
  final Future<Directory> Function() _supportDirectory;
  final Future<String> Function() _bundledManifest;
  final Future<void> Function()? _refreshManifest;
  final bool _supported;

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

  /// Task ids sent ahead of the batch for the user (see [prioritize]).
  final Set<String> _urgent = <String>{};

  /// Names already fetched again after a mismatch, in the current batch.
  final Set<String> _mismatchRetried = <String>{};
  Future<void>? _manifestRefresh; // of the batch [_refreshGeneration]
  int _refreshGeneration = -1;

  /// Completes once the plugin is configured and tracks tasks (or failed to
  /// start). Until then enqueues wait in [_enqueueChain].
  final Completer<void> _pluginReady = Completer<void>();
  Future<void>? _initializing;
  Future<void> _started = Future<void>.value();
  final DateTime _createdAt = DateTime.now();
  Future<void> _enqueueChain = Future<void>.value(); // serialises enqueues

  /// Settled tasks whose database records are about to be deleted.
  final Set<String> _retired = <String>{};
  Timer? _retireTimer;

  int _hashing = 0;
  final ListQueue<Completer<void>> _hashWaiters = ListQueue();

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

  /// Done when the plugin has started and what an earlier run left was taken
  /// over (or [active] turned false because it could not start).
  Future<void> get started => _started;

  int get downloadedCount => _downloaded.length;
  int get downloadedBytes => _downloaded.values.fold(0, (a, e) => a + e.size);
  Set<String> get downloadedNames => _downloaded.keys.toSet();

  /// How many of [lessons] (the videos each one plays) are complete here.
  int completeLessons(Iterable<Set<String>> lessons) =>
      lessons.where(allDownloaded).length;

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

  /// Those of [names] that are downloading, being verified or queued.
  Set<String> inFlight(Iterable<String> names) => {
        for (final n in names)
          if (isBusy(n) || isPending(n)) _baseName(n),
      };

  double progressOf(String name) => _progress[name] ?? 0;

  /// Expected entry for a video: the CDN manifest's when known, else the
  /// bundled one.
  VideoEntry? entryFor(String name) => _catalogByName[_baseName(name)];

  VideoEntry? downloadedEntry(String name) => _downloaded[name];

  File fileFor(String name) => File('$_root/${_baseName(name)}.mp4');

  String _metaPath(String name) => '$_root/${_baseName(name)}.meta';

  String get _stagingRoot => '$_root/$_stagingName';

  File _stagedFile(String name) => File('$_stagingRoot/$name.mp4');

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

  /// Loads what this app knows by itself (catalog, downloaded copies). When it
  /// is done, everything here can be used; the plugin starts in the background
  /// (see [started]) and enqueues wait for it.
  Future<void> initialize() => _initializing ??= _initialize();

  Future<void> _initialize() async {
    WidgetsBinding.instance.addObserver(this);
    _active = _supported;
    if (!_active) {
      notifyListeners();
      return;
    }
    _enqueueChain = _pluginReady.future;
    // Every repaint of the banner also moves the system progress.
    addListener(_syncProgress);
    _batchProgress.onCancel = () => unawaited(cancelBatch());
    try {
      final base = await _supportDirectory();
      _supportDir = base.path;
      _root = '${base.path}/$_dirName';
      await Directory(_stagingRoot).create(recursive: true);
      await _loadCatalog();
      await _sweepAndLoad();
      await _loadDownloadAllMarker();
      _started = _startPlugin();
    } catch (e) {
      debugPrint('[DOWNLOAD] init failed: $e');
      _active = false;
      _pluginReady.complete();
    }
    notifyListeners();
  }

  /// Starts the plugin and takes over what an earlier run left in it. Runs
  /// after the catalog is loaded (a replayed completion is verified against
  /// it), while the app is already usable.
  Future<void> _startPlugin() async {
    try {
      if (_downloadAllMarked) await _loadReferenced();
      // Before start(), which replays what happened while the app was closed.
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
      await _dl.start(doRescheduleKilledTasks: false);
      _dl.database.cleanUp(maxRecordCount: _maxRecords);
      _pluginReady.complete(); // enqueues made meanwhile go out now
      final rescheduled = await _rescheduleKilledTasks();
      await _adoptNativeTasks();
      if (rescheduled) await _finishAdoption();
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
      debugPrint('[DOWNLOAD] start failed: $e');
      _active = false;
      if (!_pluginReady.isCompleted) _pluginReady.complete();
    }
    notifyListeners();
  }

  /// Loads the bundled manifest, then overlays the last CDN manifest the
  /// update check persisted (sizes + sha256 for verification), unless an app
  /// update has shipped a newer one since.
  Future<void> _loadCatalog() async {
    var bundledVersion = '';
    try {
      final raw = await _bundledManifest();
      final m = Manifest.fromJson(
          jsonDecode(stripBom(raw)) as Map<String, dynamic>);
      bundledVersion = m.version;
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
        // An older one is ignored with its ETag: the next check fetches the
        // manifest again.
        if (!manifestIsOlder(m.version, bundledVersion)) {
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
    _rebuildCatalog(); // also what the downloads in flight verify against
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
  /// [sweepDownloads]). Off the UI isolate: it reads one file per download.
  Future<void> _sweepAndLoad() async {
    final kept =
        await compute(_sweepJob, (_root, _catalogByName, _bundledByName));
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
  }

  /// Needed to count what is still missing (see [_reportInterrupted]).
  Future<void> _loadReferenced() async {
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

  /// How long start-up waits for [_rescheduleKilledTasks] before it adopts
  /// what is there already.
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
  /// re-enqueued since and makes the interrupted check start-up deferred.
  Future<void> _adoptLate() async {
    await _adoptNativeTasks();
    await _finishAdoption();
    _checkInterrupted();
    notifyListeners();
  }

  /// Everything an earlier run left is known now. Stops the native tasks that
  /// were not adopted (duplicates of downloads the user started meanwhile, or
  /// leftovers of a batch cancelled meanwhile), then clears what no task will
  /// claim: staged files and records of settled tasks.
  Future<void> _finishAdoption() async {
    await _cancelNative(const [], sweepGroup: true)
        .timeout(const Duration(seconds: 10))
        .catchError((Object err) {
      debugPrint('[DOWNLOAD] adoption sweep: $err');
    });
    _adopted = true;
    await _salvageStaged();
    // Files of this run are never orphans; the margin covers file systems
    // that store whole (even) seconds.
    clearStagedOrphans(_root,
        keep: isBusy, before: _createdAt.subtract(const Duration(seconds: 3)));
    try {
      final busy = _verifying.values.toSet();
      final settled = [
        for (final r in await _dl.database.allRecords(group: _taskGroup))
          if (r.status.isFinalState && !busy.contains(r.taskId)) r.taskId,
      ];
      if (settled.isNotEmpty) {
        await _dl.database.deleteRecordsWithIds(settled);
      }
    } catch (e) {
      debugPrint('[DOWNLOAD] records: $e');
    }
  }

  /// Keeps the finished downloads of an earlier run that was killed before it
  /// had verified them: nothing reports those again.
  Future<void> _salvageStaged() async {
    final List<File> files;
    try {
      files = Directory(_stagingRoot).listSync().whereType<File>().toList();
    } catch (e) {
      debugPrint('[DOWNLOAD] staging: $e');
      return;
    }
    for (final f in files) {
      final file = f.uri.pathSegments.last;
      final name = _baseName(file);
      final expected = entryFor(name);
      // Without a checksum there is no telling whether it is complete.
      if (name == file || expected == null || expected.sha256.isEmpty) continue;
      final own = _downloaded[name];
      if (isBusy(name) || (own != null && _same(own, expected))) continue;
      try {
        final found = await _check(f, name, expected);
        // A cancel, delete-all or new download may have come in meanwhile.
        if (found == null || isBusy(name)) continue;
        if (_droppedLeftovers || _deletingAll) continue;
        if (!f.existsSync()) continue;
        _writeMeta(_stagingRoot, found);
        commitStaged(_root, name);
        _downloaded[name] = found;
        _bumpRevision();
      } catch (e) {
        debugPrint('[DOWNLOAD] salvage $name: $e');
      }
    }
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
  /// / delete-all can stop them.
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
    _attempts[task.taskId] = name;
    _current[name] = task.taskId;
  }

  /// Tracks a native task this run did not enqueue, as part of the batch.
  void _adopt(Task task) {
    final name = _nameOf(task);
    _taskGroups[name] = task.group;
    _status[name] ??= TaskStatus.enqueued;
    _progress.putIfAbsent(name, () => 0);
    if (task.group == _taskGroup) {
      _batchTotal++;
      _batchBytes += _catalogByName[name]?.size ?? 0;
    }
  }

  /// A task has ended for good and is no longer needed in the plugin's
  /// database. Deleted a little later: the plugin writes its last status to
  /// the database asynchronously (one written even later only leaves a
  /// settled record, removed at the next start).
  void _retire(String taskId) {
    _urgent.remove(taskId);
    _retired.add(taskId);
    _retireTimer ??= Timer(const Duration(seconds: 5), () async {
      _retireTimer = null;
      final ids = _retired.toList();
      _retired.clear();
      try {
        await _dl.database.deleteRecordsWithIds(ids);
      } catch (e) {
        debugPrint('[DOWNLOAD] records: $e');
      }
    });
  }

  /// An update of an attempt that is not current: only its leftovers matter.
  void _onStale(Task task, TaskUpdate update) {
    if (update is! TaskStatusUpdate || !update.status.isFinalState) return;
    final name = _nameOf(task);
    // A newer attempt overwrites the staged file itself.
    if (update.status == TaskStatus.complete &&
        _isStaged(task) &&
        !isBusy(name)) {
      _discardStaged(name);
    }
    _retire(task.taskId);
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
      if (current != null || _attempts.containsKey(task.taskId)) {
        _onStale(task, update);
        return;
      }
      // A task from a previous run (replayed by start(), or rescheduled by
      // the plugin) becomes the current attempt for its video. Only a status
      // claims it: a stray progress tick alone does not.
      if (update is! TaskStatusUpdate) return;
      // Not after a cancel emptied the batch while the reschedule still ran
      // (see _droppedLeftovers): such a leftover lands only to be stopped.
      if (_droppedLeftovers) {
        _onStale(task, update);
        return;
      }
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
          _retire(task.taskId);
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

  /// Verifies a finished download and moves it into place. Until then an
  /// older copy stays the one in use; on failure it simply stays.
  ///
  /// A file that does not match may be newer than the manifest: the manifest
  /// is refreshed (once per batch), the file is checked against it, and if it
  /// still does not match it is fetched once more.
  Future<void> _finish(String name, Task task) async {
    // A cancel or a fresh attempt for the same file can land while this one
    // is being verified.
    bool current() => _current[name] == task.taskId;
    bool wanted() => current() && !_unwanted(name);
    _verifying[name] = task.taskId; // before the first await (see _onUpdate)
    // Tasks of app versions before staging wrote straight into place.
    final staged = _isStaged(task);
    final file = staged ? _stagedFile(name) : fileFor(name);
    var again = false;
    try {
      final expected = entryFor(name);
      final own = _downloaded[name];
      VideoEntry? found;
      if (file.existsSync()) {
        found = await _check(file, name, expected);
        if (found == null && !staged && own != null) {
          found = await _check(file, name, own); // the old copy itself
        }
      } else if (own != null && expected != null && _same(own, expected)) {
        found = own; // a repeated update: moved into place already
      }
      if (found == null && wanted()) {
        await _refreshManifestOnce();
        final newer = entryFor(name);
        if (file.existsSync() &&
            newer != null &&
            (expected == null || !_same(newer, expected))) {
          found = await _check(file, name, newer);
        }
        if (found == null) {
          again = wanted() && _mismatchRetried.add(name);
          throw FileSystemException('not the expected file', file.path);
        }
      }
      if (!wanted() || found == null) {
        throw FileSystemException('$name no longer wanted', file.path);
      }
      if (!identical(found, own)) {
        // No await from the check above to here: a cancel can't slip in.
        _writeMeta(staged ? _stagingRoot : _root, found);
        if (staged) commitStaged(_root, name);
        _downloaded[name] = found;
        _bumpRevision();
      }
    } catch (e) {
      debugPrint('[DOWNLOAD] verify failed: $e');
      // A newer attempt owns the file name now; its file is not ours to drop.
      if (current() || _current[name] == null) {
        staged ? _discardStaged(name) : _discardLocal(name);
      }
      if (again && wanted()) {
        _fetchAgain(name, task);
        return;
      }
      if (wanted()) {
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
    _retire(task.taskId);
    // The slot counted as busy while verifying: top the queue back up, then
    // settle (the failure above is already counted).
    _refillBatch();
    _settleBatch();
    notifyListeners();
  }

  /// Replaces the finished attempt [task] by a new one, within the batch.
  void _fetchAgain(String name, Task task) {
    final urgent = _urgent.contains(task.taskId);
    final grouped = _taskGroups.containsKey(name);
    final entry =
        entryFor(name) ?? VideoEntry(name: name, size: 0, sha256: '');
    _verifying.remove(name);
    _retire(task.taskId);
    _enqueueNow(entry, _taskGroup, urgent: urgent);
    if (!grouped) {
      // A replayed completion that never joined the batch does so now.
      _batchTotal++;
      _batchBytes += entry.size;
    }
    notifyListeners();
  }

  static bool _same(VideoEntry a, VideoEntry b) =>
      a.size == b.size && a.sha256 == b.sha256;

  /// What [file] holds, or null if it is not [expected]. Without an expected
  /// entry any file is accepted.
  Future<VideoEntry?> _check(
      File file, String name, VideoEntry? expected) async {
    final size = file.lengthSync();
    if (expected != null && expected.sizeKnown && size != expected.size) {
      return null;
    }
    final sha = expected?.sha256 ?? '';
    if (sha.isNotEmpty && await _hash(file.path) != sha) return null;
    return VideoEntry(name: name, size: size, sha256: sha);
  }

  /// SHA-256 off the UI isolate, two at a time: many files can be waiting
  /// when the app returns after downloading in the background.
  Future<String> _hash(String path) async {
    while (_hashing >= 2) {
      final turn = Completer<void>();
      _hashWaiters.add(turn);
      await turn.future;
    }
    _hashing++;
    try {
      return await compute(_sha256OfFile, path);
    } finally {
      _hashing--;
      if (_hashWaiters.isNotEmpty) _hashWaiters.removeFirst().complete();
    }
  }

  /// One update check per batch, shared by all its mismatches.
  Future<void> _refreshManifestOnce() {
    final running = _manifestRefresh;
    if (running != null && _refreshGeneration == _batchGeneration) {
      return running;
    }
    _refreshGeneration = _batchGeneration;
    return _manifestRefresh = () async {
      try {
        await _refreshManifest?.call();
      } catch (e) {
        debugPrint('[DOWNLOAD] refresh manifest: $e');
      }
    }();
  }

  static bool _isStaged(Task task) => task.directory == _stagingDir;

  static String _nameOf(Task task) => _baseName(task.filename);

  // ── App-side queue ───────────────────────────────────────────────────────

  /// A fresh attempt for [e], registered as its current one. Every attempt
  /// gets its own task id; the file name stays `<name>.mp4`.
  DownloadTask _newTask(VideoEntry e, String group, {bool urgent = false}) {
    final task = DownloadTask(
      taskId: '${e.name}.mp4#${_attemptSeq++}',
      group: group,
      url: '${CdnConfig.baseUrl}/videos/${e.name}.mp4',
      filename: '${e.name}.mp4',
      baseDirectory: BaseDirectory.applicationSupport,
      directory: _stagingDir,
      priority: urgent ? _userPriority : _batchPriority,
      // Has no effect with the current CDN, which ignores Range requests: a
      // task Android stops after 9 minutes starts over (as a retry).
      allowPause: true,
      retries: 2,
      // Batch files show per-file progress (iOS lesson popup, lesson app
      // bar %); the plugin's default is status changes only.
      updates: group == _taskGroup
          ? Updates.statusAndProgress
          : Updates.status,
    );
    _track(task);
    if (urgent) _urgent.add(task.taskId);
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

  /// Drops what an attempt left in staging; the copy in use is not touched.
  void _discardStaged(String name) {
    try {
      // The sidecar first: alone it would vouch for the copy in place (see
      // _recoverStaged).
      final sidecar = File('$_stagingRoot/$name.meta');
      if (sidecar.existsSync()) sidecar.deleteSync();
      final file = _stagedFile(name);
      if (file.existsSync()) file.deleteSync();
    } catch (e) {
      debugPrint('[DOWNLOAD] discard staged $name: $e');
    }
  }

  /// Natively enqueues one task, [urgent] ones ahead of the batch. An existing
  /// copy stays in use until the new one is verified.
  ///
  /// Enqueues are serialised: a cancel can then wait for the chain and know
  /// every announced task is registered natively (otherwise it would race the
  /// plugin and cancel an id it does not know yet).
  void _enqueueNow(VideoEntry e, String group, {bool urgent = false}) {
    _discardStaged(e.name);
    _canceled.remove(e.name);
    _status[e.name] = TaskStatus.enqueued;
    _progress[e.name] = 0;
    final task = _newTask(e, group, urgent: urgent);
    _taskGroups[e.name] = group;
    _enqueueChain = _enqueueChain.then<void>((_) async {
      if (!_isCurrent(task)) return; // cancelled or replaced while it waited
      var ok = false;
      try {
        ok = await _dl.enqueue(task);
      } catch (err) {
        debugPrint('[DOWNLOAD] enqueue failed ($group): $err');
      }
      if (!ok) _enqueueFailed(task);
    });
  }

  bool _isCurrent(Task task) => _current[_nameOf(task)] == task.taskId;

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
    _retire(task.taskId);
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
      _discardStaged(e.name);
      final task = _newTask(e, _taskGroup);
      _status[e.name] = TaskStatus.enqueued;
      _taskGroups[e.name] = _taskGroup;
      tasks.add(task);
    }
    _enqueueChain = _enqueueChain.then<void>((_) async {
      final live = tasks.where(_isCurrent).toList();
      if (live.isEmpty) return;
      var results = const <bool>[];
      try {
        results = await _dl.enqueueAll(live);
      } catch (err) {
        debugPrint('[DOWNLOAD] flush failed: $err');
      }
      for (var i = 0; i < live.length; i++) {
        if (i >= results.length || !results[i]) _enqueueFailed(live[i]);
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
  /// copy is fetched again and stays in use until the new one is verified. A
  /// broken copy is always fetched again.
  ///
  /// Returns how many videos were actually added (started now plus queued).
  /// At most [_maxConcurrent] run natively; the rest wait in the app-side
  /// queue. With [urgent] (a lesson the user asked for) all of them, queued
  /// ones included, go ahead of the batch (see [prioritize]). Everything
  /// here is the batch, shown by the app-owned notification (BatchProgress).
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
      bool urgent = false,
      bool continued = false,
      bool downloadAll = false}) {
    if (!_active || entries.isEmpty) return 0;
    _batchProgress.askPermission();
    if (urgent) prioritize(entries.map((e) => e.name));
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
        if (!hasPlayableLocal(e.name)) {
          _discardLocal(e.name); // broken: nothing worth keeping
        } else if (!replace) {
          continue;
        }
      }
      if (urgent || created < slots) {
        _enqueueNow(e, _taskGroup, urgent: urgent);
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

  /// Sends the batch videos among [names] ahead of the rest: a lesson the
  /// user just opened should not wait behind a whole download-all. Those in
  /// the app-side queue are enqueued natively right away; those already
  /// waiting in the native queue (after a flush) are cancelled there and
  /// enqueued again with the higher priority. Running ones are left alone,
  /// and the batch totals do not change.
  void prioritize(Iterable<String> names) {
    final wanted = {for (final n in names) _baseName(n)};
    final front = [
      for (final e in _pending)
        if (wanted.contains(e.name)) e,
    ];
    if (front.isNotEmpty) {
      _pending.removeWhere((e) => wanted.contains(e.name));
      _pendingNames.removeAll(wanted);
    }
    final ids = <String>[];
    for (final n in wanted) {
      final id = _current[n];
      if (id == null ||
          _urgent.contains(id) ||
          _verifying.containsKey(n) ||
          _taskGroups[n] != _taskGroup ||
          _status[n] != TaskStatus.enqueued) {
        continue;
      }
      ids.add(id);
      front.add(entryFor(n) ?? VideoEntry(name: n, size: 0, sha256: ''));
    }
    if (front.isEmpty) return;
    _cancelInChain(ids);
    for (final e in front) {
      _enqueueNow(e, _taskGroup, urgent: true);
    }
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

  /// The user gave up waiting for a lesson: its downloads ([names]) are
  /// cancelled, except those in [keep]. They were part of the batch before
  /// the lesson was asked for and go back to it: the ones that have not
  /// started return to the head of the app-side queue, at normal priority.
  Future<void> releaseLesson(Iterable<String> names,
      {required Set<String> keep}) async {
    final flying = inFlight(names);
    final ids = <String>[];
    for (final n in flying.where(keep.contains).toList().reversed) {
      final id = _current[n];
      if (id == null ||
          !_urgent.contains(id) ||
          _verifying.containsKey(n) ||
          _status[n] != TaskStatus.enqueued) {
        continue;
      }
      ids.add(id);
      _urgent.remove(id);
      _current.remove(n); // its late acks are stale (see _onUpdate)
      _taskGroups.remove(n);
      _status.remove(n);
      _progress.remove(n);
      _pending
          .addFirst(entryFor(n) ?? VideoEntry(name: n, size: 0, sha256: ''));
      _pendingNames.add(n);
    }
    _cancelInChain(ids);
    final drop = flying.difference(keep);
    if (drop.isNotEmpty) {
      await cancelTasks(drop);
    } else {
      _refillBatch();
      notifyListeners();
    }
  }

  /// Cancels replaced attempts natively, in the enqueue chain: after they
  /// were registered, and before whatever is enqueued from now on.
  void _cancelInChain(List<String> ids) {
    if (ids.isEmpty) return;
    _enqueueChain = _enqueueChain.then<void>((_) async {
      try {
        await _dl.cancelTasksWithIds(ids).timeout(const Duration(seconds: 10));
      } catch (err) {
        debugPrint('[DOWNLOAD] requeue: $err');
      }
    });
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
      // Its _finish sees it is unwanted and drops the file; a new download
      // need not wait for that (it may be refreshing the manifest).
      _verifying.remove(n);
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
      _mismatchRetried.clear();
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
    _mismatchRetried.clear();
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
      clearStagedOrphans(_root,
          keep: isBusy, before: DateTime.now().add(const Duration(days: 1)));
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
