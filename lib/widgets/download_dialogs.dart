import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../main.dart';
import '../services/download_service.dart';
import '../utils/format.dart';

/// Shared confirmations for the download & update UX:
/// large-batch warning → Wi-Fi check → explicit mobile-data confirmation.
abstract final class DownloadDialogs {
  /// Wi-Fi fast-path; on mobile data shows the warning once per app session
  /// (the flag lives on [DownloadService] and resets on app start). With no
  /// connection at all it says so and returns false — nothing is started.
  /// [declinedMessage] is shown when the user turns mobile data down.
  static Future<bool> ensureNetworkOk(
      BuildContext context, DownloadService dl, int bytes,
      {String? declinedMessage}) async {
    final network = await dl.networkKind();
    if (network == NetworkKind.wifi) return true;
    if (!context.mounted) return false;
    if (network == NetworkKind.offline) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(context.l10n.offline)));
      return false;
    }
    if (dl.mobileDataConfirmedThisSession) return true;
    if (!(await confirmMobileData(context, bytes))) {
      if (declinedMessage != null && context.mounted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(declinedMessage)));
      }
      return false;
    }
    dl.mobileDataConfirmedThisSession = true;
    return true;
  }

  /// "Xoá tất cả dữ liệu đã tải?" — the cleanup confirmation.
  static Future<bool> confirmDeleteAll(
      BuildContext context, DownloadService dl) async {
    final l = context.l10n;
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(l.deleteTitle),
            content: Text(
                l.deleteBody(
                    dl.downloadedCount, formatBytes(dl.downloadedBytes))),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(l.cancel),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(l.delete),
              ),
            ],
          ),
        ) ??
        false;
  }

  /// iOS: blocks opening a lesson until its videos are on the device.
  /// Decision → live progress popup (stays on the home screen) → true when
  /// every entry has a verified local copy. Cancelling stops the downloads it
  /// started; videos a running batch was fetching anyway stay in that batch.
  static Future<bool> ensureLessonDownloaded(BuildContext context,
      DownloadService dl, List<VideoEntry> entries) async {
    final remaining = [
      for (final e in entries)
        if (!dl.hasPlayableLocal(e.name)) e,
    ];
    if (remaining.isEmpty) return true;
    final bytes = remaining.fold(0, (a, e) => a + e.size);
    if (!await confirmBatch(context, remaining.length, bytes)) return false;
    if (!context.mounted) return false;
    if (!await ensureNetworkOk(context, dl, bytes)) return false;
    if (!context.mounted) return false;
    final inBatch = dl.inFlight(remaining.map((e) => e.name));
    // Ahead of a running download-all, whose own entries move up too.
    dl.enqueueAll(remaining, urgent: true);
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _LessonProgressDialog(
          dl: dl, entries: remaining, inBatch: inBatch),
    );
    return result ?? false;
  }

  /// "Sẽ tải N video (~X MB)" — the 3 GB-class warning before download-all.
  static Future<bool> confirmBatch(
      BuildContext context, int fileCount, int bytes) async {
    final l = context.l10n;
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(l.batchTitle),
            content: Text(l.batchBody(fileCount, formatBytes(bytes))),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(l.later),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(l.download),
              ),
            ],
          ),
        ) ??
        false;
  }

  /// Second gate when no Wi-Fi is visible: keep bytes flowing consciously.
  static Future<bool> confirmMobileData(
      BuildContext context, int bytes) async {
    final l = context.l10n;
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(l.noWifiTitle),
            content: Text(l.noWifiBody(formatBytes(bytes))),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(l.cancel),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(l.continueLabel),
              ),
            ],
          ),
        ) ??
        false;
  }

  /// The dismissible startup prompt: per-lesson diffs, [Cập nhật] applies.
  static Future<void> showUpdatePrompt(
      BuildContext context, List<LessonDiff> diffs) async {
    final l = context.l10n;
    final totalBytes = diffs.fold(0, (a, d) => a + d.bytes);
    final totalFiles = diffs.fold(0, (a, d) => a + d.changed.length);
    String detailOf(LessonDiff d) => [
          if (d.changed.isNotEmpty) l.updateChanged(d.changed.length),
          if (d.removed.isNotEmpty) l.updateRemoved(d.removed.length),
        ].join(', ');
    final apply = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.new_releases_outlined),
        title: Text(l.updateTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final d in diffs.take(4))
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                    l.updateLessonLine(
                        d.lesson.isEmpty ? l.updateOtherGroup : d.lesson,
                        detailOf(d)),
                    style: Theme.of(context).textTheme.bodyMedium),
              ),
            if (diffs.length > 4)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(l.updateMore(diffs.length - 4),
                    style: Theme.of(context).textTheme.bodyMedium),
              ),
            const SizedBox(height: 6),
            Text(
                l.updateTotal(totalFiles, formatBytes(totalBytes)),
                style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l.later),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.update),
          ),
        ],
      ),
    );
    if (apply == null) return; // dismissed outside the buttons
    App.updates.dismissedThisSession = true;
    if (!apply || !context.mounted) return;
    await _applyUpdate(context, diffs, totalBytes);
  }

  /// [Cập nhật]: deletes local copies the CDN no longer has, then replaces
  /// the changed ones (same network gate as any other download). An old copy
  /// stays playable until its replacement has arrived; one that fails to
  /// arrive is offered again by the next check.
  static Future<void> _applyUpdate(
      BuildContext context, List<LessonDiff> diffs, int bytes) async {
    final l = context.l10n;
    final dl = App.downloads;
    // Resolve the messenger up front: the context may unmount while the
    // network gate is open.
    final messenger = ScaffoldMessenger.of(context);
    final removed = dl.removeDownloads(diffs.expand((d) => d.removed));
    final changed = diffs.expand((d) => d.changed).toList();
    if (changed.isEmpty) {
      if (removed > 0) {
        messenger
            .showSnackBar(SnackBar(content: Text(l.deletedVideos(removed))));
      }
      return;
    }
    if (!await ensureNetworkOk(context, dl, bytes)) return;
    final started =
        dl.enqueueAll(changed, replace: true, continued: true);
    messenger.showSnackBar(SnackBar(content: Text(l.updateStarted(started))));
  }
}

/// Live progress for the iOS lesson-download gate: X/Y video, MB counters
/// and a bar. Auto-closes when every entry has a verified local copy;
/// the Huỷ button stops the downloads (finished copies are kept), except
/// for videos that were part of a running batch before.
///
/// An entry that is neither playable, busy nor queued will not arrive on its
/// own (404, failed verification, retries exhausted offline): the dialog then
/// switches to an error state with [Thử lại] and [Đóng].
class _LessonProgressDialog extends StatefulWidget {
  final DownloadService dl;
  final List<VideoEntry> entries;

  /// Those a batch was fetching before the lesson was opened.
  final Set<String> inBatch;

  const _LessonProgressDialog(
      {required this.dl, required this.entries, required this.inBatch});

  @override
  State<_LessonProgressDialog> createState() => _LessonProgressDialogState();
}

class _LessonProgressDialogState extends State<_LessonProgressDialog> {
  bool _closed = false;

  void _finish(bool ok) {
    if (_closed) return;
    _closed = true;
    // _finish runs from build when the last copy lands; popping the route
    // during build is illegal, so defer it to after the frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop(ok);
    });
  }

  /// Stops this lesson's own downloads and closes (copies are kept).
  void _cancel() {
    _closed = true;
    widget.dl.releaseLesson(widget.entries.map((e) => e.name),
        keep: widget.inBatch);
    Navigator.of(context).pop(false);
  }

  Future<void> _retry(List<VideoEntry> missing) async {
    final dl = widget.dl;
    final bytes = missing.fold(0, (a, e) => a + e.size);
    if (!await DownloadDialogs.ensureNetworkOk(context, dl, bytes)) return;
    if (!mounted) return;
    dl.enqueueAll(missing, urgent: true);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return AnimatedBuilder(
      animation: widget.dl,
      builder: (context, _) {
        final dl = widget.dl;
        final entries = widget.entries;
        final allDone = entries.every((e) => dl.hasPlayableLocal(e.name));
        if (allDone) _finish(true);
        final stuck = [
          for (final e in entries)
            if (!dl.hasPlayableLocal(e.name) &&
                !dl.isBusy(e.name) &&
                !dl.isPending(e.name))
              e,
        ];
        final total = entries.fold(0, (a, e) => a + e.size);
        var doneBytes = 0;
        var doneCount = 0;
        for (final e in entries) {
          final done = dl.hasPlayableLocal(e.name);
          if (done) doneCount++;
          final p = done ? 1.0 : dl.progressOf(e.name).clamp(0.0, 1.0);
          doneBytes += (e.size * p).round();
        }
        final failed = stuck.isNotEmpty;
        return AlertDialog(
          title: Text(l.lessonDownloadTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                  l.lessonProgress(doneCount, entries.length,
                      formatBytes(doneBytes), formatBytes(total)),
                  style: Theme.of(context).textTheme.bodyMedium),
              const SizedBox(height: 12),
              LinearProgressIndicator(
                  value: total == 0 ? null : doneBytes / total),
              if (failed) ...[
                const SizedBox(height: 12),
                Text(l.lessonDownloadFailed(stuck.length),
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.error)),
              ],
            ],
          ),
          actions: failed
              ? [
                  TextButton(onPressed: _cancel, child: Text(l.close)),
                  FilledButton(
                    onPressed: () => _retry(stuck),
                    child: Text(l.retry),
                  ),
                ]
              : [
                  TextButton(onPressed: _cancel, child: Text(l.cancel)),
                ],
        );
      },
    );
  }
}
