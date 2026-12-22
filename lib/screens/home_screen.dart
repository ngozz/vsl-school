import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart' show PackageInfo;

import '../l10n/l10n.dart';
import '../main.dart';
import '../models/lesson.dart';
import '../services/app_version.dart';
import '../services/download_service.dart' show VideoEntry;
import '../services/settings_service.dart';
import '../utils/format.dart';
import '../widgets/download_banner.dart';
import '../widgets/download_dialogs.dart';
import '../widgets/fitting_text.dart';
import '../widgets/onboarding.dart';
import '../config.dart' show AppConfig, CdnConfig;
import 'lesson_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool _ready = false;
  String? _error;
  Subject _subject = Subject.math;
  int _grade = 1;
  List<Lesson> _lessons = const [];

  /// lesson id → the videos its outline plays, for the tiles' download state
  /// (lite on Android/iOS only; empty until loaded).
  Map<String, Set<String>> _lessonVideos = const {};

  StreamSubscription<int>? _interruptedSub;
  StreamSubscription<void>? _stallSub;

  /// The background-stall hint is shown at most once per app session.
  static bool _stallHintShown = false;

  @override
  void initState() {
    super.initState();
    // Before _init starts the downloader: the prompt can fire during it.
    _interruptedSub =
        App.downloads.downloadAllInterrupted.listen(_onDownloadAllInterrupted);
    _stallSub = App.downloads.backgroundStall.listen(_onBackgroundStall);
    unawaited(AppVersion.load()); // the settings footer shows it
    _init();
  }

  @override
  void dispose() {
    _interruptedSub?.cancel();
    _stallSub?.cancel();
    super.dispose();
  }

  /// Android: the batch made no progress while the app was in the
  /// background (typically a firewall/VPN app blocking background network).
  void _onBackgroundStall(void _) {
    if (!mounted || _stallHintShown) return;
    _stallHintShown = true;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(context.l10n.backgroundStallHint),
      duration: const Duration(seconds: 10),
    ));
  }

  /// A download-all of an earlier run was cut short (the app was closed
  /// while videos still waited in its queue): offer to resume it.
  void _onDownloadAllInterrupted(int left) {
    if (!mounted) return;
    final l = context.l10n;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(l.downloadAllInterrupted(left)),
      duration: const Duration(seconds: 15),
      persist: false, // an action would keep it up for good
      action: SnackBarAction(
        label: l.resume,
        onPressed: () => unawaited(_downloadAllContent(confirm: false)),
      ),
    ));
  }

  Future<void> _init() async {
    try {
      // Settings must be loaded before `introSeen` is read below, otherwise
      // the onboarding can re-appear on every launch.
      // The downloader's plugin start is not waited for: downloads asked for
      // before it is done simply wait for it.
      await Future.wait([
        App.lessons.load(),
        App.settings.load(),
        App.downloads.initialize(),
      ]);
      if (!mounted) return;
      _applyFilter();
      setState(() => _ready = true);
      if (App.downloads.active) {
        unawaited(App.lessons.videosByLesson().then((m) {
          if (mounted) setState(() => _lessonVideos = m);
        }));
      }
      // Surface a silent downloader failure instead of degrading quietly.
      if (CdnConfig.useCdn &&
          !kIsWeb &&
          (Platform.isAndroid || Platform.isIOS)) {
        unawaited(App.downloads.started.then((_) {
          if (App.downloads.active) return;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _snack(context.l10n.cdnUnavailable);
          });
          WidgetsBinding.instance.scheduleFrame();
        }));
      }
      // First launch: show the onboarding once (re-openable in settings).
      if (!App.settings.introSeen) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_showIntro());
        });
      }
      // Runs even with nothing downloaded: the fetched manifest also becomes
      // the verification catalog, so re-encoded CDN files can still be
      // downloaded (iOS must download before playing).
      if (App.downloads.active && App.settings.checkUpdates) {
        unawaited(_startupUpdateCheck());
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _ready = true;
        });
      }
    }
  }

  /// True from a tile tap until its lesson (or download popup) closes, so a
  /// quick double tap cannot open the lesson twice.
  bool _opening = false;

  /// iOS: opening a not-fully-downloaded lesson blocks on the download
  /// popup (progress shows on the home screen); Android streams directly.
  Future<void> _openLesson(Lesson lesson) async {
    if (_opening) return;
    _opening = true;
    try {
      final dl = App.downloads;
      if (dl.active) {
        // Only the videos the outline plays: the manifest also lists spare
        // files no segment references.
        final names = {
          for (final s in await App.lessons.segments(lesson.id)) s.video,
        };
        if (!mounted) return;
        if (!kIsWeb && Platform.isIOS) {
          final entries = [
            for (final n in names)
              dl.entryFor(n) ?? VideoEntry(name: n, size: 0, sha256: ''),
          ];
          if (entries.any((e) => !dl.hasPlayableLocal(e.name))) {
            final ok = await DownloadDialogs.ensureLessonDownloaded(
                context, dl, entries);
            if (!mounted || !ok) return;
          }
        } else {
          // Already queued by a running download-all → fetch these next.
          dl.prioritize(names);
        }
      }
      await Navigator.of(context).push(
          MaterialPageRoute(builder: (ctx) => LessonScreen(lesson: lesson)));
    } finally {
      _opening = false;
      // Back from the lesson, or from the iOS download popup.
      _onReturnHome();
    }
  }

  Future<void> _deleteAllData() async {
    final dl = App.downloads;
    if (dl.downloadedCount == 0) return;
    if (!await DownloadDialogs.confirmDeleteAll(context, dl)) return;
    if (!mounted) return;
    final n = await dl.deleteAll();
    if (mounted) _snack(context.l10n.deletedVideos(n));
  }

  Future<void> _showIntro() async {
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => const OnboardingPage(), fullscreenDialog: true));
    App.settings.setIntroSeen();
    _onReturnHome();
  }

  /// The startup check finished while something covered the home screen (a
  /// lesson opened while the manifest was still loading, the onboarding, a
  /// dialog): its prompt waits for the next return home, once per session.
  bool _updatePromptPending = false;

  /// Auto-*check* at startup (cheap manifest fetch); applying is manual.
  Future<void> _startupUpdateCheck() async {
    await App.updates.check();
    if (!mounted) return;
    _updatePromptPending = true;
    _showPendingUpdatePrompt();
  }

  /// A route on top of home (lesson, onboarding) was closed.
  void _onReturnHome() {
    if (!_updatePromptPending) return;
    // After the pop has settled into this frame.
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _showPendingUpdatePrompt());
  }

  /// Shows the pending startup prompt, but only over the home screen itself:
  /// never on top of a lesson the user already opened.
  void _showPendingUpdatePrompt() {
    if (!mounted || !_updatePromptPending) return;
    if (ModalRoute.of(context)?.isCurrent != true) return; // stays pending
    _updatePromptPending = false;
    final diffs = App.updates.offersFor(App.downloads);
    if (diffs.isEmpty ||
        App.updates.dismissedThisSession ||
        App.downloads.downloadedCount == 0) {
      return;
    }
    unawaited(DownloadDialogs.showUpdatePrompt(context, diffs));
  }

  void _applyFilter() {
    _lessons = App.lessons.byFilter(_subject, _grade);
  }

  // ── Download actions ─────────────────────────────────────────────────────

  /// The download-all button, and the resume of an interrupted one
  /// ([confirm] false: the user just asked for it).
  Future<void> _downloadAllContent({bool confirm = true}) async {
    final dl = App.downloads;
    if (!dl.active) return;
    final remaining = dl.remainingEntries(await App.lessons.referencedVideos());
    if (!mounted) return;
    final bytes = remaining.fold(0, (a, e) => a + e.size);
    if (remaining.isEmpty) {
      _snack(context.l10n.allDownloaded);
      return;
    }
    if (confirm &&
        !await DownloadDialogs.confirmBatch(context, remaining.length, bytes)) {
      return;
    }
    if (!mounted) return;
    if (!await DownloadDialogs.ensureNetworkOk(context, dl, bytes,
        declinedMessage: context.l10n.mobileDataDeclined)) {
      return;
    }
    if (!mounted) return;
    final started =
        dl.enqueueAll(remaining, continued: true, downloadAll: true);
    _snack(context.l10n.downloadStarted(started));
  }

  Future<void> _manualUpdateCheck() async {
    await App.updates.check();
    if (!mounted) return;
    if (App.updates.lastError != null) {
      _snack(context.l10n.updateCheckFailed('${App.updates.lastError}'));
      return;
    }
    final diffs = App.updates.offersFor(App.downloads);
    if (diffs.isEmpty) {
      _snack(context.l10n.upToDate);
      return;
    }
    await DownloadDialogs.showUpdatePrompt(context, diffs);
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  // ── Settings sheet ───────────────────────────────────────────────────────

  void _showSettings(BuildContext context) {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        final theme = Theme.of(sheetContext);
        return AnimatedBuilder(
          animation: Listenable.merge([App.settings, App.downloads, App.updates]),
          builder: (sheetContext, _) {
            final dl = App.downloads;
            final l = sheetContext.l10n;
            final optionTitle = theme.textTheme.bodyMedium
                ?.copyWith(fontWeight: FontWeight.w600);
            final muted = theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant);
            return SafeArea(
              child: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(l.settingsTitle, style: theme.textTheme.titleLarge),
                      const SizedBox(height: 16),
                      Text(l.settingsLanguage, style: optionTitle),
                      const SizedBox(height: 8),
                      SegmentedButton<AppLanguage>(
                        showSelectedIcon: false, // no width change on select
                        segments: [
                          ButtonSegment(
                            value: AppLanguage.vi,
                            label: SizedBox(
                              width: 96,
                              child: Center(child: Text(l.languageVietnamese)),
                            ),
                          ),
                          ButtonSegment(
                            value: AppLanguage.en,
                            label: SizedBox(
                              width: 96,
                              child: Center(child: Text(l.languageEnglish)),
                            ),
                          ),
                        ],
                        selected: {App.settings.language},
                        onSelectionChanged: (sel) =>
                            App.settings.setLanguage(sel.first),
                      ),
                      const SizedBox(height: 20),
                      Text(l.settingsTheme, style: optionTitle),
                      const SizedBox(height: 8),
                      SegmentedButton<ThemeChoice>(
                        showSelectedIcon: false, // no width change on select
                        segments: [
                          ButtonSegment(
                              value: ThemeChoice.dark,
                              label: SizedBox(
                                  width: 60,
                                  child: Center(child: Text(l.themeDark)))),
                          ButtonSegment(
                              value: ThemeChoice.black,
                              label: SizedBox(
                                  width: 60,
                                  child: Center(child: Text(l.themeBlack)))),
                          ButtonSegment(
                              value: ThemeChoice.light,
                              label: SizedBox(
                                  width: 60,
                                  child: Center(child: Text(l.themeLight)))),
                        ],
                        selected: {App.settings.theme},
                        onSelectionChanged: (sel) =>
                            App.settings.setTheme(sel.first),
                      ),
                      const SizedBox(height: 4),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: Text(l.rememberSpeed, style: optionTitle),
                        subtitle: Text(l.rememberSpeedHint, style: muted),
                        value: App.settings.rememberSpeed,
                        onChanged: (v) => App.settings.setRememberSpeed(v),
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: Text(l.autoPlayNext, style: optionTitle),
                        subtitle: Text(l.autoPlayNextHint, style: muted),
                        value: App.settings.autoPlayNext,
                        onChanged: (v) => App.settings.setAutoPlayNext(v),
                      ),
                      if (dl.active) ...[
                        const SizedBox(height: 12),
                        Text(l.settingsDownloads, style: optionTitle),
                        const SizedBox(height: 8),
                        Text(
                          l.downloadedSummary(
                            dl.completeLessons(_lessonVideos.values),
                            App.lessons.count,
                            dl.downloadedCount,
                            formatBytes(dl.downloadedBytes),
                          ),
                          style: muted,
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: Text(l.checkUpdates, style: optionTitle),
                          subtitle: Text(l.checkUpdatesOff, style: muted),
                          value: App.settings.checkUpdates,
                          onChanged: (v) => App.settings.setCheckUpdates(v),
                        ),
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            OutlinedButton.icon(
                              icon: const Icon(Icons.download_for_offline_outlined,
                                  size: 18),
                              label: Text(l.downloadAll),
                              onPressed: () {
                                Navigator.pop(sheetContext);
                                _downloadAllContent();
                              },
                            ),
                            OutlinedButton.icon(
                              icon: App.updates.checking
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2))
                                  : const Icon(Icons.sync, size: 18),
                              label: Text(l.checkNow),
                              onPressed: App.updates.checking
                                  ? null
                                  : () {
                                      Navigator.pop(sheetContext);
                                      _manualUpdateCheck();
                                    },
                            ),
                            OutlinedButton.icon(
                              icon: const Icon(Icons.delete_outline, size: 18),
                              label: Text(l.deleteDownloaded),
                              onPressed: dl.downloadedCount == 0
                                  ? null
                                  : () {
                                      Navigator.pop(sheetContext);
                                      _deleteAllData();
                                    },
                            ),
                          ],
                        ),
                      ],
                      TextButton.icon(
                        icon: const Icon(Icons.slideshow, size: 18),
                        label: Text(l.replayIntro),
                        onPressed: () {
                          Navigator.pop(sheetContext);
                          _showIntro();
                        },
                      ),
                      const SizedBox(height: 12),
                      Text(
                        '${l.lessonCount(App.lessons.count)}\n\n'
                        '${l.dataCredit}',
                        style: muted,
                      ),
                      FutureBuilder<PackageInfo?>(
                        future: AppVersion.load(),
                        initialData: AppVersion.info,
                        builder: (_, snap) {
                          final info = snap.data;
                          if (info == null) return const SizedBox.shrink();
                          return Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(
                              l.appVersion(info.version, info.buildNumber),
                              style: muted,
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  // ── Body ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(context.l10n.appTitle,
            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 22)),
        actions: [
          IconButton(
            tooltip: context.l10n.settingsTooltip,
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => _showSettings(context),
          ),
        ],
      ),
      body: !_ready
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Text(context.l10n.loadError('$_error'),
                      textAlign: TextAlign.center))
              : Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: Column(
                      children: [
                        // Live on every download tick, on its own.
                        const DownloadBanner(),
                        Expanded(child: _lessonList()),
                      ],
                    ),
                  ),
                ),
    );
  }

  /// Filters and tiles. They depend on the downloaded set and the update
  /// diffs only, so they rebuild when a copy lands or goes (the revision)
  /// or an update check ends, not on every progress tick.
  Widget _lessonList() {
    return ListenableBuilder(
      listenable: Listenable.merge(
          [App.downloads.revisionListenable, App.updates]),
      builder: (context, _) {
        final dl = App.downloads;
        final staleIds = {
          for (final d in App.updates.diffsFor(dl))
            if (!d.isEmpty) d.lesson,
        };
        return CustomScrollView(
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              sliver: SliverToBoxAdapter(child: _filters()),
            ),
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, i) {
                    final l = _lessons[i];
                    final videos = _lessonVideos[l.id] ?? const <String>{};
                    return _LessonTile(
                        lesson: l,
                        hasUpdate: staleIds.contains(l.id),
                        videoCount: videos.length,
                        downloadedCount: dl.downloadedAmong(videos),
                        onTap: () => unawaited(_openLesson(l)));
                  },
                  childCount: _lessons.length,
                ),
              ),
            ),
            const SliverPadding(padding: EdgeInsets.only(bottom: 24)),
          ],
        );
      },
    );
  }

  Widget _filters() {
    final theme = Theme.of(context);
    final l = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SegmentedButton<Subject>(
          showSelectedIcon: false, // no width change on select
          segments: [
            ButtonSegment(
                value: Subject.math,
                label: SizedBox(
                    width: 104,
                    child: Center(
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.calculate, size: 15),
                      const SizedBox(width: 5),
                      Text(l.subjectMath),
                    ])))),
            ButtonSegment(
                value: Subject.literature,
                label: SizedBox(
                    width: 104,
                    child: Center(
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.menu_book, size: 15),
                      const SizedBox(width: 5),
                      Text(l.subjectLiterature),
                    ])))),
          ],
          selected: {_subject},
          onSelectionChanged: (sel) {
            setState(() {
              _subject = sel.first;
              _applyFilter();
            });
          },
        ),
        const SizedBox(height: 10),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final g in AppConfig.grades)
                Padding(
                  padding: EdgeInsets.only(
                      right: (g == AppConfig.grades.last ? 0 : 8)),
                  child: ChoiceChip(
                    label: Text(context.l10n.gradeChip(g)),
                    selected: _grade == g,
                    showCheckmark: false,
                    labelPadding: const EdgeInsets.symmetric(horizontal: 14),
                    visualDensity: const VisualDensity(
                        horizontal: -2, vertical: -2),
                    labelStyle: TextStyle(
                      fontWeight:
                          _grade == g ? FontWeight.w700 : FontWeight.w500,
                      color: _grade == g
                          ? theme.colorScheme.onPrimary
                          : theme.colorScheme.onSurface,
                    ),
                    selectedColor: theme.colorScheme.primary,
                    onSelected: (_) => setState(() {
                      _grade = g;
                      _applyFilter();
                    }),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _LessonTile extends StatelessWidget {
  final Lesson lesson;
  final VoidCallback onTap;
  final bool hasUpdate;

  /// The lesson's outline videos and how many of them are downloaded; both
  /// 0 where downloads do not apply (web, full flavor) or are not loaded.
  final int videoCount;
  final int downloadedCount;

  const _LessonTile({
    required this.lesson,
    required this.onTap,
    this.hasUpdate = false,
    this.videoCount = 0,
    this.downloadedCount = 0,
  });

  /// Download state: a check when every video is on the device, a small
  /// ring showing the share when only some are, nothing otherwise.
  Widget? _downloadState(BuildContext context, ThemeData theme) {
    if (videoCount == 0 || downloadedCount == 0) return null;
    if (downloadedCount >= videoCount) {
      return Tooltip(
        message: context.l10n.downloadedBadge,
        child: Icon(Icons.download_done,
            size: 18, color: theme.colorScheme.primary),
      );
    }
    return Tooltip(
      message: context.l10n.tilePartlyDownloaded(downloadedCount, videoCount),
      child: SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(
          value: downloadedCount / videoCount,
          strokeWidth: 2,
          color: theme.colorScheme.primary,
          backgroundColor: theme.colorScheme.outlineVariant,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final english = App.settings.language == AppLanguage.en;
    final downloadState = _downloadState(context, theme);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Material(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: onTap,
            child: Container(
              constraints: const BoxConstraints(minHeight: 84),
              padding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                children: [
                  Container(
                    width: 80,
                    height: 46,
                    alignment: Alignment.center,
                    child: Image.asset(
                      'data/thumbs/${lesson.id}.webp',
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) => Text(
                        lesson.id.startsWith('TOAN')
                            ? context.l10n.subjectMathShort
                            : context.l10n.subjectLiteratureShort,
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 13,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FittingText(
                      lesson.displayTitle(english: english),
                      maxLines: 3,
                      minFontSize: 12,
                      maxFontSize: 15,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                        height: 1.25,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (downloadState != null)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: downloadState,
                    ),
                  if (hasUpdate)
                    Padding(
                      padding: const EdgeInsets.only(right: 10),
                      child: Tooltip(
                        message: context.l10n.hasUpdate,
                        child: Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: theme.colorScheme.primary,
                          ),
                        ),
                      ),
                    ),
                  Icon(Icons.chevron_right,
                      size: 20, color: theme.colorScheme.outline),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
