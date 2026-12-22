import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../main.dart';
import '../models/lesson.dart';
import '../services/download_service.dart';
import '../services/settings_service.dart' show AppLanguage;
import '../widgets/download_dialogs.dart';
import '../widgets/fitting_text.dart';
import '../widgets/lesson_video_player.dart';

/// One lesson: video player on top, clickable segment outline below.
class LessonScreen extends StatefulWidget {
  final Lesson lesson;
  const LessonScreen({super.key, required this.lesson});

  @override
  State<LessonScreen> createState() => _LessonScreenState();
}

class _LessonScreenState extends State<LessonScreen> {
  List<LessonSegment> _segments = const [];
  List<OutlineRole> _roles = const [];
  int _index = 0;
  bool _loading = true;

  /// Bumped when a tapped row plays the video that is already loaded (level-0
  /// headers share their first sub-row's video): the player then restarts
  /// it instead of ignoring the tap.
  int _restartToken = 0;

  @override
  void initState() {
    super.initState();
    App.lessons.segments(widget.lesson.id).then((s) {
      if (!mounted) return;
      setState(() {
        _segments = s;
        _roles = outlineRoles(s);
        _loading = false;
      });
    });
  }

  /// Plays row [i]; a row with the video already loaded restarts it.
  void _select(int i) => setState(() {
        if (_segments[i].video == _segments[_index].video) _restartToken++;
        _index = i;
      });

  /// The next row that plays a different video, or null at the end. A
  /// section header shares its video with its first sub-row, so that row is
  /// skipped instead of playing the same part twice.
  int? get _nextIndex {
    final current = _segments[_index].video;
    for (var i = _index + 1; i < _segments.length; i++) {
      if (_segments[i].video != current) return i;
    }
    return null;
  }

  Set<String> get _videoNames => {for (final s in _segments) s.video};

  /// Appbar download button: same confirmations as download-all.
  Future<void> _downloadLesson() async {
    final dl = App.downloads;
    final entries = <VideoEntry>[
      for (final n in _videoNames)
        if (!_isSafeToSkip(n))
          dl.entryFor(n) ?? VideoEntry(name: n, size: 0, sha256: ''),
    ];
    if (entries.isEmpty) {
      _snack(context.l10n.lessonDownloaded);
      return;
    }
    final bytes = entries.fold(0, (a, e) => a + e.size);
    if (!await DownloadDialogs.confirmBatch(context, entries.length, bytes)) {
      return;
    }
    if (!mounted) return;
    if (!await DownloadDialogs.ensureNetworkOk(context, dl, bytes)) return;
    if (!mounted) return;
    // Ahead of a running download-all; a broken copy is fetched again.
    final n = dl.enqueueAll(entries, urgent: true);
    if (n > 0) {
      _snack(context.l10n.downloadStarted(n));
    } else if (dl.allDownloaded(_videoNames)) {
      // Everything landed (or was queued elsewhere) while the dialogs were
      // open: nothing new started, so no "started 0 videos".
      _snack(context.l10n.lessonDownloaded);
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  /// Already here, downloading (or verifying), or waiting in the queue.
  bool _isSafeToSkip(String name) =>
      App.downloads.hasPlayableLocal(name) || _inFlight(name);

  /// Downloading, verifying or queued: the lesson shows progress + cancel.
  bool _inFlight(String name) =>
      App.downloads.isBusy(name) || App.downloads.isPending(name);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final english = App.settings.language == AppLanguage.en;
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 64,
        title: FittingText(
          widget.lesson.displayTitle(english: english),
          maxLines: 2,
          minFontSize: 13,
          maxFontSize: 17,
          style: theme.textTheme.titleMedium
              ?.copyWith(fontWeight: FontWeight.w600),
        ),
        actions: [
          if (App.downloads.active)
            AnimatedBuilder(
              animation: App.downloads,
              builder: (context, _) {
                if (_loading) return const SizedBox.shrink();
                final names = _videoNames;
                final l = context.l10n;
                if (App.downloads.allDownloaded(names)) {
                  return IconButton(
                    tooltip: l.downloadedBadge,
                    icon: const Icon(Icons.download_done,
                        color: Color(0xFF81C995)),
                    onPressed: null,
                  );
                }
                // While downloading, the button doubles as the cancel
                // action (already-downloaded segments are kept).
                if (names.any(_inFlight)) {
                  final progress =
                      App.downloads.lessonProgress(names).clamp(0.0, 1.0);
                  return Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('${(progress * 100).round()}%',
                          style: TextStyle(
                            color: theme.colorScheme.primary,
                            fontWeight: FontWeight.w700,
                            fontFeatures: const [
                              FontFeature.tabularFigures()
                            ],
                          )),
                      IconButton(
                        tooltip: l.cancelDownload,
                        icon: const Icon(Icons.close),
                        onPressed: () => App.downloads.cancelTasks(names),
                      ),
                    ],
                  );
                }
                return IconButton(
                  tooltip: l.downloadLesson,
                  icon: const Icon(Icons.download_outlined),
                  onPressed: _downloadLesson,
                );
              },
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _segments.isEmpty
              ? Center(
                  child: Text(context.l10n.lessonEmpty,
                      style: theme.textTheme.bodyLarge))
              : Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: Column(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                          child: LessonVideoPlayer(
                            videoAsset:
                                'data/videos/${_segments[_index].video}.mp4',
                            captionAsset:
                                'data/srt/${_segments[_index].video}.srt',
                            restartToken: _restartToken,
                            onNext: switch (_nextIndex) {
                              final next? => () => _select(next),
                              null => null,
                            },
                            // Lite on Android/iOS: the error view offers
                            // the same download as the app bar button.
                            onDownload: App.downloads.active
                                ? _downloadLesson
                                : null,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Expanded(child: _outlineList(theme, english)),
                      ],
                    ),
                  ),
                ),
    );
  }

  /// Outline rows: level-"0" rows read as section headers (bold, no card
  /// until selected), the rows of a section are indented under it. The text
  /// carries its own numbering ("3.", "a."), so no number badge.
  Widget _outlineList(ThemeData theme, bool english) {
    return ListView.builder(
      itemCount: _segments.length,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      itemBuilder: (context, i) {
        final sel = i == _index;
        final role = i < _roles.length ? _roles[i] : OutlineRole.item;
        final section = role == OutlineRole.section;
        final scheme = theme.colorScheme;
        return Padding(
          padding: EdgeInsets.only(
            left: role == OutlineRole.child ? 20 : 0,
            top: section && i > 0 ? 8 : 3,
            bottom: 3,
          ),
          child: Material(
            color: sel
                ? scheme.primaryContainer
                : section
                    ? Colors.transparent
                    : scheme.surface,
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => _select(i),
              child: Container(
                constraints: BoxConstraints(minHeight: section ? 44 : 52),
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _segments[i].displayContent(english: english),
                        maxLines: section ? 3 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: section
                            ? theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w800,
                                color: sel
                                    ? scheme.onPrimaryContainer
                                    : scheme.primary,
                              )
                            : theme.textTheme.bodyMedium?.copyWith(
                                fontWeight:
                                    sel ? FontWeight.w700 : FontWeight.w500,
                              ),
                      ),
                    ),
                    if (sel)
                      Padding(
                        padding: const EdgeInsets.only(left: 8),
                        child: Icon(Icons.play_arrow_rounded,
                            color: scheme.primary),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
