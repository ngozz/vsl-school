import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../config.dart';
import '../models/lesson.dart';
import '../utils/format.dart';
import 'download_service.dart';

/// Checks the CDN media manifest for changed/new/removed content.
///
/// Knowledge is automatic (startup), changes are applied explicitly: nothing
/// is ever downloaded, replaced or deleted without a user action. Detection
/// compares the manifest against the local sidecar records — sha256 when
/// both sides know it, else size; no file is hashed for this.
///
/// A successfully fetched manifest is handed to [DownloadService], which
/// persists it (with its ETag) and verifies later downloads against it. The
/// check is conditional (`If-None-Match`): when the CDN answers 304 the
/// persisted copy is reused instead of downloading it again.
class UpdateService extends ChangeNotifier {
  final DownloadService _downloads;
  Manifest? _remote;
  String? lastError;
  bool checking = false;
  bool dismissedThisSession = false;
  Future<bool>? _inFlight;

  UpdateService(this._downloads);

  Manifest? get remote => _remote;

  /// Fetches the CDN manifest. Returns true if the manifest content changed
  /// relative to the last successful check. Silent failure (offline etc.):
  /// check `lastError`.
  ///
  /// Concurrent callers share one request instead of silently getting false.
  Future<bool> check() {
    if (!CdnConfig.useCdn) return Future.value(false);
    return _inFlight ??=
        _runCheck().whenComplete(() => _inFlight = null);
  }

  Future<bool> _runCheck() async {
    checking = true;
    lastError = null;
    notifyListeners();
    try {
      final etag = _downloads.remoteManifestETag;
      var fetched = await _fetchManifest(ifNoneMatch: etag);
      if (fetched.body == null) {
        // 304: the persisted manifest is current. DownloadService already
        // verifies against it; only load it here if this is the first check.
        if (_remote != null) return false;
        final stored = await _downloads.persistedRemoteManifest();
        final manifest = stored == null ? null : _tryParse(stored);
        if (manifest != null) {
          _remote = manifest;
          return true;
        }
        // Unreadable after all: fetch it again, unconditionally.
        fetched = await _fetchManifest();
      }
      final body = fetched.body!;
      final manifest = Manifest.fromJson(jsonDecode(body) as Map<String, dynamic>);
      final changed = _remote == null || _remote!.version != manifest.version;
      _remote = manifest;
      await _downloads.adoptRemoteManifest(body, manifest, etag: fetched.etag);
      return changed;
    } catch (e) {
      lastError = e.toString();
      return false;
    } finally {
      checking = false;
      notifyListeners();
    }
  }

  static Manifest? _tryParse(String raw) {
    try {
      return Manifest.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  /// GETs the manifest. With [ifNoneMatch] the request is conditional, and a
  /// 304 comes back as a null body.
  Future<({String? body, String? etag})> _fetchManifest(
      {String? ifNoneMatch}) async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client
          .getUrl(Uri.parse('${CdnConfig.baseUrl}/json/videos.json'))
          .timeout(const Duration(seconds: 30));
      if (ifNoneMatch != null) {
        req.headers.set(HttpHeaders.ifNoneMatchHeader, ifNoneMatch);
      }
      final res = await req.close().timeout(const Duration(seconds: 60));
      if (res.statusCode == HttpStatus.notModified && ifNoneMatch != null) {
        await res.drain<void>();
        return (body: null, etag: ifNoneMatch);
      }
      if (res.statusCode != 200) {
        throw HttpException('manifest HTTP ${res.statusCode}');
      }
      // PS5 BOM guard.
      final body = stripBom(await utf8.decoder
          .bind(res)
          .join()
          .timeout(const Duration(seconds: 60)));
      return (body: body, etag: res.headers.value(HttpHeaders.etagHeader));
    } finally {
      client.close(force: true); // also drops a body that timed out
    }
  }

  /// Diffs the latest manifest against the local downloads.
  ///
  /// Only lessons that hold downloaded files can produce differences here —
  /// untouched content cannot become stale.
  ///
  /// Callers re-run this on every download notification (including progress
  /// ticks); the result only changes when the manifest version or the set of
  /// downloaded files changes, so it is cached on those two (the latter via
  /// [DownloadService.revision]).
  List<LessonDiff>? _diffCache;
  String? _diffVersion;
  int _diffRevision = -1;

  List<LessonDiff> diffsFor(DownloadService dl) {
    final remote = _remote;
    if (remote == null) return const [];
    final revision = dl.revision;
    final cached = _diffCache;
    if (cached != null &&
        _diffVersion == remote.version &&
        _diffRevision == revision) {
      return cached;
    }
    final result = computeDiffs(remote.byName, {
      for (final name in dl.downloadedNames) name: ?dl.downloadedEntry(name),
    });
    _diffCache = result;
    _diffVersion = remote.version;
    _diffRevision = revision;
    return result;
  }

  /// [diffsFor] without the files already on their way: an old copy stays in
  /// use (and different) until its replacement is verified, and should not be
  /// offered again meanwhile.
  List<LessonDiff> offersFor(DownloadService dl) => withoutInFlight(
      diffsFor(dl), (name) => dl.isBusy(name) || dl.isPending(name));

  @visibleForTesting
  static List<LessonDiff> withoutInFlight(
          List<LessonDiff> diffs, bool Function(String name) inFlight) =>
      [
        for (final d in diffs)
          LessonDiff(d.lesson,
              changed: [
                for (final e in d.changed)
                  if (!inFlight(e.name)) e,
              ],
              removed: d.removed),
      ].where((d) => !d.isEmpty).toList();

  /// Per-lesson differences between a CDN manifest ([remote], by name) and
  /// the verified local copies ([downloaded], by name). Pure, for tests.
  @visibleForTesting
  static List<LessonDiff> computeDiffs(
      Map<String, VideoEntry> remote, Map<String, VideoEntry> downloaded) {
    final byLesson = <String, LessonDiff>{};
    // Growable lists: the const defaults of LessonDiff cannot be added to.
    LessonDiff groupFor(String lesson) => byLesson.putIfAbsent(
        lesson, () => LessonDiff(lesson, changed: [], removed: []));
    downloaded.forEach((name, meta) {
      final entry = remote[name];
      // Empty string marks "no known lesson"; the UI maps it to a localized
      // group label.
      final lesson = lessonIdOf(name) ?? '';
      if (entry == null) {
        groupFor(lesson).removed.add(name); // cleanup candidate
      } else if (differs(entry, meta)) {
        groupFor(lesson).changed.add(entry);
      }
    });
    return [
      for (final d in byLesson.values)
        if (!d.isEmpty) d,
    ];
  }

  /// Content differs: by sha256 when both sides know it, else by size.
  @visibleForTesting
  static bool differs(VideoEntry remote, VideoEntry local) {
    if (remote.sha256.isNotEmpty && local.sha256.isNotEmpty) {
      return remote.sha256 != local.sha256;
    }
    return remote.size != local.size;
  }
}
