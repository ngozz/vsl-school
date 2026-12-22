import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../l10n/l10n.dart';
import '../main.dart';
import '../config.dart';
import '../services/caption_service.dart';
import '../services/download_service.dart' show VideoSource;
import '../services/settings_service.dart' show AppLanguage;
import '../utils/format.dart';

const _accent = Color(0xFF81C995); // active state colour (always on dark video)

/// Web: browsers may block an unmuted play() that no tap started, and
/// video_player_web then marks the controller erroneous. So nothing plays by
/// itself until the user has started a video by hand once in this page
/// (after that, browsers allow it); a blocked one is recovered (see
/// [_LessonVideoPlayerState._recover]).
bool _webPlayUnlocked = false;

/// The CDN ignores Range and always sends the whole file. ExoPlayer copes (it
/// skips to the position, and keeps what it has played, see [_backBuffer]);
/// a browser or AVPlayer can only seek a stream once all of it is buffered.
bool get _streamSeeks =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// Android: how much of a stream stays in memory behind the position, so a
/// replay or a seek back does not download it again. Longer than any video;
/// the files are at most 23 MB.
const _backBuffer = Duration(minutes: 10);

/// Paused at the end of the video (the same 50 ms slack as the replay icon).
bool _atEnd(VideoPlayerValue v) {
  final durMs = v.duration.inMilliseconds;
  return durMs > 0 &&
      !v.isPlaying &&
      v.position.inMilliseconds >= durMs - 50;
}

/// Caption font size for a player [width]: scales with the video, clamped
/// so small inline players stay readable and fullscreen does not shout.
@visibleForTesting
double captionFontSize(double width) =>
    width.isFinite ? (width * 0.042).clamp(13.0, 22.0) : 14.0;

/// 16:9 lesson video with custom controls, SRT captions and a speed dropup.
///
/// Give it new asset paths and it reloads itself; a new [restartToken] with
/// the same paths plays the current video again from the start. Captions are
/// parsed by video_player's `closedCaptionFile` support but rendered here
/// (see [_Captions]); on/off and speed prefs live in [App.settings].
///
/// When the video ends, a "Next part" button calls [onNext] (or it is called
/// right away when auto-play next is on). The fullscreen route follows the
/// current video, so that also works in fullscreen.
class LessonVideoPlayer extends StatefulWidget {
  final String videoAsset; // e.g. data/videos/TOANL3KB01_02.mp4
  final String captionAsset; // e.g. data/srt/TOANL3KB01_02.srt (may not exist)
  final int restartToken;

  /// Plays the next part; null on the last one.
  final VoidCallback? onNext;

  /// Offered beside Retry when the video cannot play (lite on mobile).
  final VoidCallback? onDownload;

  const LessonVideoPlayer({
    super.key,
    required this.videoAsset,
    required this.captionAsset,
    this.restartToken = 0,
    this.onNext,
    this.onDownload,
  });

  @override
  State<LessonVideoPlayer> createState() => _LessonVideoPlayerState();
}

class _LessonVideoPlayerState extends State<LessonVideoPlayer> {
  VideoPlayerController? _controller;
  Future<void>? _init;
  bool _hasCaptions = false;
  bool _isNetwork = false;

  /// The controller reported an error after it initialised (a stream that
  /// dropped, a decoder failure): shown like a failed initialise.
  bool _failed = false;

  /// Last end state seen by [_onValue]; auto-play next fires on its rise.
  bool _ended = false;

  /// Web: when this video last played without a tap of its own, and whether
  /// it was already re-initialised once after the browser blocked that.
  DateTime? _autoPlayedAt;
  bool _recovered = false;

  /// The user is dragging the seek bar: reaching the end does not count yet.
  bool _scrubbing = false;

  /// The fullscreen route is open; the inline box stays black meanwhile. Two
  /// views of one player would compete for its single <video> element on web.
  bool _fullscreen = false;

  /// Web: the player whose <video> element is moving between the inline box
  /// and fullscreen, which pauses it (see [_keepPlaying]).
  VideoPlayerController? _moving;
  Timer? _movingTimer;

  /// New key per created surface; also bumped after fullscreen because on web
  /// the recycled platform view can end up with an empty texture.
  Key _surfaceKey = UniqueKey();

  /// Bumped whenever the surface changes. The fullscreen route is built from
  /// this state but is not part of its subtree, so it listens here.
  final ValueNotifier<int> _view = ValueNotifier<int>(0);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(LessonVideoPlayer old) {
    super.didUpdateWidget(old);
    if (old.videoAsset != widget.videoAsset) {
      _load();
    } else if (old.restartToken != widget.restartToken) {
      _restart();
    }
  }

  /// The same video was asked for again: play it from the start.
  void _restart() {
    final c = _controller;
    if (_failed || (c != null && c.value.hasError)) {
      _load(); // the tapped row is worth another try
      return;
    }
    // Still starting: it begins at 0 anyway.
    if (c == null || !c.value.isInitialized) return;
    // Where a stream can't seek until it is fully buffered, start it over.
    final v = c.value;
    final buffered = v.buffered.isNotEmpty &&
        v.buffered.last.end >= v.duration - const Duration(milliseconds: 30);
    if (_isNetwork && !_streamSeeks && !buffered) {
      _load();
      return;
    }
    unawaited(c
        .seekTo(Duration.zero)
        .then((_) => _autoPlay(c))
        .catchError((Object e) => debugPrint('[VIDEO] restart: $e')));
  }

  @override
  void dispose() {
    _movingTimer?.cancel();
    _controller?.removeListener(_onValue);
    _controller?.dispose();
    _view.dispose();
    super.dispose();
  }

  /// Tells the fullscreen route to rebuild. Not while a frame is being
  /// built (didUpdateWidget): the route is outside this subtree, so it may
  /// only be marked dirty once the frame is done.
  void _bumpView() {
    void bump() {
      if (mounted) _view.value++;
    }

    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => bump());
    } else {
      bump();
    }
  }

  void _changed() {
    if (!mounted) return;
    setState(() {});
    _bumpView();
  }

  /// Creates the controller for the current video. [autoplay] false leaves
  /// it paused on its first frame.
  void _load({bool autoplay = true, bool recovering = false}) {
    final old = _controller;
    _controller = null;
    _hasCaptions = false; // new video: CC stays off until its SRT resolves
    _failed = false;
    _ended = false;
    _scrubbing = false;
    _moving = null;
    _autoPlayedAt = null;
    _recovered = recovering;
    if (old != null) {
      old.removeListener(_onValue);
      // Dispose after this frame (the fullscreen route may still show the
      // old controller until it hears about the new one) and with a guard:
      // disposing while the previous controller's initialize() is still
      // pending can throw on Android.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited((old.dispose()).catchError((Object e) {
          debugPrint('[VIDEO] stale player dispose: $e');
        }));
      });
      WidgetsBinding.instance.scheduleFrame();
    }
    // Resolver order: downloaded file → CDN stream (lite) or bundled asset
    // (full flavor).
    final name = widget.videoAsset.split('/').last; // e.g. TOANL3KB01_02.mp4
    final src = !CdnConfig.useCdn
        ? VideoSource.asset
        : App.downloads.resolve(name);
    _isNetwork = src == VideoSource.network;
    final c = switch (src) {
      VideoSource.asset => VideoPlayerController.asset(
          widget.videoAsset,
          closedCaptionFile: _loadCaptions(widget.captionAsset),
          // Never steal audio focus from other apps.
          videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
        ),
      VideoSource.localFile => VideoPlayerController.file(
          App.downloads.fileFor(name),
          closedCaptionFile: _loadCaptions(widget.captionAsset),
          videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
        ),
      VideoSource.network => VideoPlayerController.networkUrl(
          Uri.parse('${CdnConfig.baseUrl}/videos/$name'),
          closedCaptionFile: _loadCaptions(widget.captionAsset),
          videoPlayerOptions: VideoPlayerOptions(
            mixWithOthers: true,
            backBufferDurationMs: _backBuffer.inMilliseconds, // Android only
          ),
        ),
    };
    _controller = c;
    c.addListener(_onValue);
    _surfaceKey = UniqueKey();
    // Errors are shown by the FutureBuilder, which may subscribe a frame later.
    _init = _start(c, autoplay: autoplay)..ignore();
    _bumpView();
  }

  /// Retry from the error view: a fresh controller for the same video.
  void _retry() {
    _load();
    _changed();
  }

  Future<ClosedCaptionFile> _loadCaptions(String asset) async {
    final vi = await _tryLoad(asset);
    String? en;
    if (App.settings.language == AppLanguage.en) {
      // data/srt/<video>.srt -> data/srt_en/<video>.srt
      en = await _tryLoad(asset.replaceFirst('/srt/', '/srt_en/'));
    }
    final file = PreferredCaptionFile(vi, en);
    // Only apply for the video that is still current; a superseded load may
    // resolve after a newer one and would describe the wrong video. Parsing
    // never throws (a malformed SRT yields no cues), so the button reflects
    // what will actually show.
    if (mounted && widget.captionAsset == asset) {
      _hasCaptions = file.captions.isNotEmpty;
    }
    return file;
  }

  /// Missing assets are normal (some segments have no SRT, and English is
  /// optional), so they resolve to an empty string instead of throwing.
  Future<String> _tryLoad(String asset) async {
    try {
      // A BOM would make the first cue number unparseable.
      return stripBom(await rootBundle.loadString(asset));
    } catch (_) {
      return '';
    }
  }

  Future<void> _start(VideoPlayerController c, {required bool autoplay}) async {
    final asset = widget.videoAsset;
    // After every await: the route may have popped (controller disposed) or
    // a newer video may have superseded this one.
    bool stale() => !mounted || _controller != c;
    try {
      await c.initialize();
      if (stale()) return;
      final s = App.settings;
      final target = s.rememberSpeed ? s.speed : 1.0;
      // Web: the first video waits for the user's tap (see _webPlayUnlocked).
      final play = autoplay && (!kIsWeb || _webPlayUnlocked);
      // iOS: AVPlayer resets the rate on play() (Apple's own TV app shares
      // this quirk — see flutter/flutter#71264), so the remembered speed is
      // re-asserted once playback is actually running.
      if (target != 1.0) {
        var applied = false;
        late final VoidCallback l;
        l = () {
          if (applied) {
            c.removeListener(l);
            return;
          }
          final v = c.value;
          if (v.isPlaying && !v.isBuffering && v.position > Duration.zero) {
            applied = true;
            c.removeListener(l);
            // A speed the user picked meanwhile wins over the remembered one.
            if (v.playbackSpeed == target) c.setPlaybackSpeed(target);
          }
        };
        c.addListener(l);
      }
      if (play) await _autoPlay(c);
      if (stale()) return;
      if (target != 1.0) await c.setPlaybackSpeed(target);
      if (stale()) return;
      _changed();
    } catch (e) {
      debugPrint('[VIDEO] $asset: $e');
      if (stale()) return;
      _failed = true;
      rethrow; // shown as the error view
    }
  }

  /// A play() no tap of this video's own started (first load, restart,
  /// resume after fullscreen, next part). On web a blocked one is recovered.
  Future<void> _autoPlay(VideoPlayerController c) async {
    _autoPlayedAt = DateTime.now();
    try {
      await c.play();
    } catch (e) {
      if (!kIsWeb) rethrow;
      debugPrint('[VIDEO] web play blocked: $e');
      Timer.run(() => _recover(c));
    }
  }

  /// Web: re-initialises once without autoplay after the browser blocked an
  /// automatic play() (the controller is erroneous by then), so the paused
  /// first frame and the play button come back instead of a dead player.
  /// Returns false when that is not the case (not web, already recovered,
  /// or no automatic play just happened).
  bool _recover(VideoPlayerController c) {
    final at = _autoPlayedAt;
    if (!kIsWeb ||
        !mounted ||
        _controller != c ||
        _recovered ||
        at == null ||
        DateTime.now().difference(at) > const Duration(seconds: 5)) {
      return false;
    }
    _webPlayUnlocked = false; // wait for a tap again
    _load(autoplay: false, recovering: true);
    _changed();
    return true;
  }

  /// Controller listener: late errors, web recovery and end of the video.
  void _onValue() {
    final c = _controller;
    if (c == null) return;
    final v = c.value;
    if (v.hasError) {
      if (_failed) return;
      // The listener runs inside the controller's notification: replace it
      // only once that is over.
      if (kIsWeb && !_recovered && _autoPlayedAt != null) {
        Timer.run(() {
          if (!_recover(c) && mounted && _controller == c && !_failed) {
            _failed = true;
            _changed();
          }
        });
        return;
      }
      _failed = true;
      _changed();
      return;
    }
    if (_moving == c && !v.isPlaying && !_atEnd(v)) {
      Timer.run(() => _resumeMoved(c)); // not from inside the notification
    }
    final ended = _atEnd(v) && !_scrubbing;
    if (ended == _ended) return;
    _ended = ended;
    if (ended && widget.onNext != null && App.settings.autoPlayNext) {
      // Not from inside the notification: moving on disposes [c].
      Timer.run(() {
        if (mounted && _controller == c && _ended) widget.onNext?.call();
      });
    }
  }

  void _next() => widget.onNext?.call();

  void _onScrub(bool active) {
    if (!mounted) return;
    _scrubbing = active;
    if (!active) _onValue(); // it may have ended meanwhile
  }

  /// Web: the <video> element of [c], which is playing, is about to be moved
  /// to another view. The browser pauses it for that, so for a moment a pause
  /// the user did not ask for (see [_onUserToggle]) is undone.
  void _keepPlaying(VideoPlayerController c) {
    _moving = c;
    _movingTimer?.cancel();
    _movingTimer = Timer(const Duration(milliseconds: 1500), () {
      _moving = null;
    });
  }

  void _resumeMoved(VideoPlayerController c) {
    if (!mounted || _moving != c) return;
    if (c.value.isPlaying || _atEnd(c.value)) return;
    unawaited(_autoPlay(c)
        .catchError((Object e) => debugPrint('[VIDEO] resume: $e')));
  }

  /// The user pressed play or pause: that wins over [_keepPlaying].
  void _onUserToggle() => _moving = null;

  void _enterFullscreen() {
    final c = _controller;
    if (_fullscreen || c == null || !c.value.isInitialized) return;
    if (kIsWeb && c.value.isPlaying) _keepPlaying(c);
    setState(() => _fullscreen = true);
    SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    Navigator.of(context)
        .push(PageRouteBuilder(
          // Opaque once the fade has finished, so the lesson screen stops
          // painting underneath.
          opaque: true,
          transitionDuration: const Duration(milliseconds: 200),
          pageBuilder: (ctx, _, _) => Scaffold(
            backgroundColor: Colors.black,
            // Follows the current video (next part, retry), not just the
            // one that was playing when fullscreen opened.
            body: ValueListenableBuilder<int>(
              valueListenable: _view,
              builder: (_, _, _) => _surface(
                fullscreen: true,
                onFullscreen: () => Navigator.of(ctx).pop(),
              ),
            ),
          ),
          transitionsBuilder: (_, anim, _, child) =>
              FadeTransition(opacity: anim, child: child),
        ))
        .then((_) {
      SystemChrome.setPreferredOrientations(
          const [DeviceOrientation.portraitUp]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      if (!mounted) return;
      final current = _controller;
      // Respect a pause made in fullscreen.
      final resume = current != null && current.value.isPlaying;
      if (kIsWeb && resume) _keepPlaying(current);
      setState(() {
        _fullscreen = false;
        _surfaceKey = UniqueKey(); // fresh surface (web fix)
      });
      if (resume && !kIsWeb) {
        unawaited(_autoPlay(current).catchError(
            (Object e) => debugPrint('[VIDEO] resume: $e')));
      }
    });
  }

  /// Spinner, error view or the player, for the inline box or fullscreen.
  Widget _surface({required bool fullscreen, required VoidCallback onFullscreen}) {
    final c = _controller;
    return FutureBuilder<void>(
      future: _init,
      builder: (context, snap) {
        // While a new load runs, the snapshot still carries the old error.
        final done = snap.connectionState == ConnectionState.done;
        if (_failed || (done && snap.hasError)) {
          return _ErrorView(
            onRetry: _retry,
            // Inline only: its dialogs belong to the lesson screen.
            onDownload: fullscreen ? null : widget.onDownload,
            onExitFullscreen: fullscreen ? onFullscreen : null,
          );
        }
        if (!done || c == null || !c.value.isInitialized) {
          return const Center(child: CircularProgressIndicator());
        }
        return _PlayerView(
          // Fullscreen: fresh controls/captions state per video.
          key: fullscreen ? ObjectKey(c) : _surfaceKey,
          controller: c,
          hasCaptions: _hasCaptions,
          isNetwork: _isNetwork,
          isFullscreen: fullscreen,
          onFullscreen: onFullscreen,
          onNext: widget.onNext == null ? null : _next,
          onScrub: _onScrub,
          onUserToggle: _onUserToggle,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: ColoredBox(
          color: Colors.black,
          child: _fullscreen
              ? const SizedBox.expand()
              : _surface(fullscreen: false, onFullscreen: _enterFullscreen),
        ),
      ),
    );
  }
}

/// Shown when a video cannot be played: a short message, [Retry] and, where
/// it is available, "Download this lesson".
class _ErrorView extends StatelessWidget {
  final VoidCallback onRetry;
  final VoidCallback? onDownload;
  final VoidCallback? onExitFullscreen;

  const _ErrorView({
    required this.onRetry,
    this.onDownload,
    this.onExitFullscreen,
  });

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final onDownload = this.onDownload;
    final onExit = onExitFullscreen;
    return Stack(
      fit: StackFit.expand,
      children: [
        Center(
          child: Padding(
            padding: const EdgeInsets.all(12),
            // Scales down rather than overflowing a small inline box.
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.error_outline,
                      size: 32, color: Colors.white54),
                  const SizedBox(height: 8),
                  Text(
                    l.videoError,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: Colors.white70, fontWeight: FontWeight.w500),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: onRetry,
                        icon: const Icon(Icons.refresh, size: 18),
                        label: Text(l.retry),
                      ),
                      if (onDownload != null) ...[
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          onPressed: onDownload,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.white,
                            side: const BorderSide(color: Colors.white54),
                          ),
                          icon: const Icon(Icons.download_outlined, size: 18),
                          label: Text(l.downloadLesson),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
        if (onExit != null)
          Positioned(
            top: 8,
            right: 8,
            child: SafeArea(
              child: IconButton(
                onPressed: onExit,
                tooltip: l.exitFullscreen,
                color: Colors.white,
                icon: const Icon(Icons.fullscreen_exit),
              ),
            ),
          ),
      ],
    );
  }
}

/// Frame + captions + controls. Used inline and in the fullscreen route.
class _PlayerView extends StatefulWidget {
  final VideoPlayerController controller;
  final bool hasCaptions;
  final bool isNetwork;
  final bool isFullscreen;
  final VoidCallback onFullscreen;
  final VoidCallback? onNext; // null on the last part
  final ValueChanged<bool> onScrub; // the seek bar is grabbed / let go
  final VoidCallback onUserToggle; // play or pause pressed

  const _PlayerView({
    super.key,
    required this.controller,
    required this.hasCaptions,
    required this.isNetwork,
    required this.isFullscreen,
    required this.onFullscreen,
    this.onNext,
    required this.onScrub,
    required this.onUserToggle,
  });

  @override
  State<_PlayerView> createState() => _PlayerViewState();
}

class _PlayerViewState extends State<_PlayerView> {
  /// Whether the control bar is on screen; captions ride above it
  /// (YouTube-style) and drop when it fades out.
  final ValueNotifier<bool> _controlsVisible = ValueNotifier<bool>(true);

  @override
  void dispose() {
    _controlsVisible.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.controller.value.size;
    final onNext = widget.onNext;
    return Stack(
      fit: StackFit.expand,
      children: [
        FittedBox(
          fit: BoxFit.contain,
          child: SizedBox(
            width: size.width <= 0 ? 1920.0 : size.width,
            height: size.height <= 0 ? 1080.0 : size.height,
            child: VideoPlayer(widget.controller),
          ),
        ),
        _Captions(
          controller: widget.controller,
          isFullscreen: widget.isFullscreen,
          controlsVisible: _controlsVisible,
        ),
        _Controls(
          controller: widget.controller,
          hasCaptions: widget.hasCaptions,
          isNetwork: widget.isNetwork,
          isFullscreen: widget.isFullscreen,
          onFullscreen: widget.onFullscreen,
          onScrub: widget.onScrub,
          onUserToggle: widget.onUserToggle,
          controlsVisible: _controlsVisible,
        ),
        // Above the controls' tap target, so the button gets its taps.
        if (onNext != null)
          _NextButton(controller: widget.controller, onNext: onNext),
      ],
    );
  }
}

/// "Next part" over the video once it has ended. Rebuilds only when the end
/// state flips, not on every position tick.
class _NextButton extends StatefulWidget {
  final VideoPlayerController controller;
  final VoidCallback onNext;

  const _NextButton({required this.controller, required this.onNext});

  @override
  State<_NextButton> createState() => _NextButtonState();
}

class _NextButtonState extends State<_NextButton> {
  bool _ended = false;

  @override
  void initState() {
    super.initState();
    _ended = _atEnd(widget.controller.value);
    widget.controller.addListener(_tick);
  }

  @override
  void didUpdateWidget(_NextButton old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_tick);
      widget.controller.addListener(_tick);
      _ended = _atEnd(widget.controller.value);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_tick);
    super.dispose();
  }

  void _tick() {
    final ended = _atEnd(widget.controller.value);
    if (ended != _ended) setState(() => _ended = ended);
  }

  @override
  Widget build(BuildContext context) {
    if (!_ended) return const SizedBox.shrink();
    return Center(
      child: FilledButton.icon(
        onPressed: widget.onNext,
        style: FilledButton.styleFrom(
          backgroundColor: _accent,
          foregroundColor: const Color(0xFF00210C),
        ),
        icon: const Icon(Icons.skip_next_rounded),
        label: Text(context.l10n.nextPart),
      ),
    );
  }
}

/// Caption overlay. Every cue covering the position is shown, one per line
/// (see [captionTextAt]). Rebuilds only when the visible text changes, not
/// on every position tick. The font scales with the player width.
class _Captions extends StatefulWidget {
  final VideoPlayerController controller;
  final bool isFullscreen;
  final ValueNotifier<bool> controlsVisible;

  const _Captions({
    required this.controller,
    required this.isFullscreen,
    required this.controlsVisible,
  });

  @override
  State<_Captions> createState() => _CaptionsState();
}

class _CaptionsState extends State<_Captions> {
  final ValueNotifier<String> _text = ValueNotifier<String>('');
  List<Caption> _cues = const []; // sorted by start

  @override
  void initState() {
    super.initState();
    _attach(widget.controller);
  }

  @override
  void didUpdateWidget(_Captions old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_tick);
      _attach(widget.controller);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_tick);
    _text.dispose();
    super.dispose();
  }

  void _attach(VideoPlayerController c) {
    _cues = const [];
    c.addListener(_tick);
    // Already resolved by initialize(); this only reads the parsed cues.
    c.closedCaptionFile?.then((file) {
      if (!mounted || widget.controller != c) return;
      _cues = List<Caption>.of(file.captions)
        ..sort((a, b) => a.start.compareTo(b.start));
      _tick();
    }, onError: (Object e) => debugPrint('[VIDEO] captions: $e'));
    _tick();
  }

  void _tick() {
    final v = widget.controller.value;
    _text.value = captionTextAt(_cues, v.position + v.captionOffset);
  }

  @override
  Widget build(BuildContext context) {
    final isFullscreen = widget.isFullscreen;
    return IgnorePointer(
      child: LayoutBuilder(
        builder: (context, box) {
          final fontSize = captionFontSize(box.maxWidth);
          return ListenableBuilder(
            listenable: Listenable.merge([App.settings, _text]),
            builder: (_, _) {
              final text = _text.value;
              if (!App.settings.subtitles || text.isEmpty) {
                return const SizedBox.shrink();
              }
              return Align(
                alignment: Alignment.bottomCenter,
                child: ValueListenableBuilder<bool>(
                  valueListenable: widget.controlsVisible,
                  builder: (_, controlsUp, _) {
                    // Ride above the control bar while it is on screen
                    // (YouTube-style), drop low when it fades out.
                    final bottom = controlsUp
                        ? (isFullscreen ? 76.0 : 58.0)
                        : (isFullscreen ? 20.0 : 14.0);
                    return AnimatedPadding(
                      duration: const Duration(milliseconds: 180),
                      curve: Curves.easeOut,
                      padding: EdgeInsets.fromLTRB(16, 0, 16, bottom),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: const Color(0xAA000000),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          child: Text(
                            text,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: fontSize,
                              fontWeight: FontWeight.w500,
                              height: 1.3,
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              );
            },
          );
        },
      ),
    );
  }
}

/// The parts of the bar that do not move with the position: they change a
/// few times per video, so the bar rebuilds on these, not on every tick.
@immutable
class _BarState {
  final bool playing;
  final bool ended;
  final bool scrubLocked;
  final double speed;

  const _BarState({
    required this.playing,
    required this.ended,
    required this.scrubLocked,
    required this.speed,
  });

  @override
  bool operator ==(Object other) =>
      other is _BarState &&
      other.playing == playing &&
      other.ended == ended &&
      other.scrubLocked == scrubLocked &&
      other.speed == speed;

  @override
  int get hashCode => Object.hash(playing, ended, scrubLocked, speed);
}

/// [play] [——seek——] [0:01 / 0:03] [CC] [speed] [fullscreen]
/// Tap the video to show/hide. Auto-hides while playing.
///
/// Only the seek bar and the time label follow the position (each in its
/// own builder); everything else rebuilds when [_BarState] changes.
class _Controls extends StatefulWidget {
  final VideoPlayerController controller;
  final bool hasCaptions;
  final bool isNetwork; // streamed over http
  final bool isFullscreen;
  final VoidCallback onFullscreen; // enter, or exit when isFullscreen
  final ValueChanged<bool> onScrub;
  final VoidCallback onUserToggle;
  final ValueNotifier<bool> controlsVisible; // captions ride this

  const _Controls({
    required this.controller,
    required this.hasCaptions,
    this.isNetwork = false,
    required this.isFullscreen,
    required this.onFullscreen,
    required this.onScrub,
    required this.onUserToggle,
    required this.controlsVisible,
  });

  @override
  State<_Controls> createState() => _ControlsState();
}

class _ControlsState extends State<_Controls> {
  Timer? _hideTimer;
  bool _visible = true;

  /// Position (ms) the bar shows while it is dragged, and until the seek that
  /// follows has landed.
  final ValueNotifier<double?> _drag = ValueNotifier<double?>(null);
  int _drags = 0; // counts them, so an old seek can't end a newer drag
  bool _playingBeforeDrag = false;
  bool _scrubUnlocked = false; // sticky: true once the whole file is buffered
  // Last value pushed to [widget.controlsVisible]; see _publishControlsVisible.
  bool _publishedVisible = true;
  late _BarState _bar;
  late Listenable _position; // controller + drag: the seek bar and time label

  VideoPlayerController get _c => widget.controller;

  /// Seek is locked while a stream that can't seek (see [_streamSeeks]) is
  /// not fully buffered.
  bool get _scrubLocked =>
      widget.isNetwork && !_streamSeeks && !_scrubUnlocked;

  @override
  void initState() {
    super.initState();
    _attach();
    _scheduleHide();
  }

  @override
  void didUpdateWidget(_Controls old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_onValue);
      _scrubUnlocked = false;
      _attach();
    }
  }

  void _attach() {
    _c.addListener(_onValue);
    _position = Listenable.merge([_c, _drag]);
    _bar = _barState();
  }

  @override
  void dispose() {
    _c.removeListener(_onValue);
    _hideTimer?.cancel();
    if (_drag.value != null) {
      // Closed mid-drag (fullscreen left): the end of the video counts again.
      final onScrub = widget.onScrub;
      Timer.run(() => onScrub(false));
    }
    _drag.dispose();
    super.dispose();
  }

  _BarState _barState() {
    final v = _c.value;
    // Once the whole (small) file is buffered, seeking is free for good.
    final durMs = v.duration.inMilliseconds;
    if (durMs > 0 &&
        v.buffered.isNotEmpty &&
        v.buffered.last.end.inMilliseconds >= durMs - 30) {
      _scrubUnlocked = true;
    }
    return _BarState(
      playing: v.isPlaying,
      ended: _atEnd(v),
      scrubLocked: _scrubLocked,
      speed: v.playbackSpeed,
    );
  }

  void _onValue() {
    final next = _barState();
    if (next == _bar) return;
    // Started again without a tap on the bar (outline row, resume).
    if (next.playing && !_bar.playing) _scheduleHide();
    setState(() => _bar = next);
  }

  void _startDrag(double ms) {
    _drags++;
    _playingBeforeDrag = _c.value.isPlaying;
    widget.onScrub(true);
    setState(() => _drag.value = ms);
  }

  /// Seeks once, on release: every seek of a stream may cost a download.
  Future<void> _endDrag(double ms) async {
    final drag = _drags;
    final c = _c;
    _drag.value = ms;
    // It ran out while the bar was held: play on from the new position.
    final ranOut = _playingBeforeDrag && _atEnd(c.value);
    try {
      await c.seekTo(Duration(milliseconds: ms.round()));
      if (mounted && drag == _drags && ranOut && !_atEnd(c.value)) {
        await c.play();
      }
    } catch (e) {
      debugPrint('[VIDEO] seek: $e');
    }
    if (!mounted || drag != _drags) return;
    setState(() => _drag.value = null);
    widget.onScrub(false);
    _scheduleHide();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(Duration(seconds: AppConfig.autoHideControlsSeconds), () {
      if (mounted && _c.value.isPlaying && _drag.value == null) {
        setState(() => _visible = false);
      }
    });
  }

  void _poke() {
    if (!_visible) setState(() => _visible = true);
    _scheduleHide();
  }

  /// Pushes the bar visibility to the captions overlay.
  ///
  /// The value is computed in build, but writing it there would notify a
  /// sibling widget while the tree is building ("setState() called during
  /// build"). Publish after the frame instead, only on a real change.
  void _publishControlsVisible(bool show) {
    if (_publishedVisible == show) return;
    _publishedVisible = show;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.controlsVisible.value = show;
    });
  }

  Future<void> _togglePlay(bool playing, bool ended) async {
    // A tap: on web, later videos may now start by themselves.
    if (!playing && kIsWeb) _webPlayUnlocked = true;
    widget.onUserToggle();
    if (ended) {
      if (_scrubLocked) return; // seek back to 0 stays locked until buffered
      await _c.seekTo(Duration.zero);
      await _c.play();
    } else {
      await (playing ? _c.pause() : _c.play());
    }
    if (!mounted) return;
    _poke();
  }

  /// YouTube-style "dropup": the menu opens ABOVE the button, right-aligned
  /// to it. Uses the app's popup-menu theme, so it follows light/dark/black.
  Future<void> _pickSpeed(BuildContext button, double current) async {
    _hideTimer?.cancel(); // keep the bar up while the menu is open
    const itemH = 40.0;
    final box = button.findRenderObject() as RenderBox;
    final overlay = Overlay.of(button).context.findRenderObject() as RenderBox;
    final origin = box.localToGlobal(Offset.zero, ancestor: overlay);
    final menuH = AppConfig.playbackSpeeds.length * itemH + 16; // + menu's vertical padding
    final picked = await showMenu<double>(
      context: button,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(origin.dx, origin.dy - menuH - 4, box.size.width, menuH),
        Offset.zero & overlay.size,
      ),
      items: [
        for (final r in AppConfig.playbackSpeeds)
          CheckedPopupMenuItem<double>(
            value: r,
            checked: r == current,
            height: itemH,
            child: Text(r == 1.0 ? '1×' : '$r×'),
          ),
      ],
    );
    if (picked != null) {
      await _c.setPlaybackSpeed(picked);
      App.settings.setSpeed(picked);
    }
    if (!mounted) return;
    _poke();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final bar = _bar;
    final scrubLocked = bar.scrubLocked;
    final show = _visible || !bar.playing || _drag.value != null;
    // Captions ride above the bar; published after this frame (see
    // _publishControlsVisible).
    _publishControlsVisible(show);

    Widget controls = Padding(
      padding: EdgeInsets.fromLTRB(4, 0, 4, widget.isFullscreen ? 8 : 2),
      child: Row(
        children: [
          _BarButton(
            icon: bar.ended
                ? Icons.replay
                : bar.playing
                    ? Icons.pause
                    : Icons.play_arrow,
            tooltip: bar.ended ? l.replay : bar.playing ? l.pause : l.play,
            onPressed: (bar.ended && scrubLocked)
                ? null
                : () => _togglePlay(bar.playing, bar.ended),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                activeTrackColor: Colors.white,
                inactiveTrackColor: Colors.white30,
                thumbColor: Colors.white,
                overlayColor: Colors.white24,
                thumbShape: const RoundSliderThumbShape(
                  enabledThumbRadius: 5,
                  elevation: 0,
                  pressedElevation: 0,
                ),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
              ),
              // Position-driven: rebuilt on every tick, alone.
              child: ListenableBuilder(
                listenable: _position,
                builder: (_, _) {
                  final (posMs, maxMs) = _positionMs();
                  return Slider(
                    min: 0,
                    max: maxMs,
                    value: posMs,
                    onChangeStart: scrubLocked ? null : _startDrag,
                    onChanged: scrubLocked ? null : (v) => _drag.value = v,
                    onChangeEnd: scrubLocked ? null : _endDrag,
                  );
                },
              ),
            ),
          ),
          ListenableBuilder(
            listenable: _position,
            builder: (_, _) {
              final (posMs, _) = _positionMs();
              return Text(
                '${_fmt(Duration(milliseconds: posMs.round()))} / '
                '${_fmt(_c.value.duration)}',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              );
            },
          ),
          const SizedBox(width: 4),
          // CC — on/off is remembered in settings (default on).
          ListenableBuilder(
            listenable: App.settings,
            builder: (_, _) {
              final on = App.settings.subtitles;
              return _BarButton(
                icon: on ? Icons.closed_caption : Icons.closed_caption_outlined,
                tooltip: l.subtitles,
                color: on ? _accent : Colors.white,
                onPressed: widget.hasCaptions
                    ? () {
                        App.settings.setSubtitles(!on);
                        _poke();
                      }
                    : null,
              );
            },
          ),
          // Speed — opens the dropup. Tinted while not at normal speed.
          Builder(
            builder: (ctx) => _BarButton(
              icon: Icons.slow_motion_video,
              tooltip: l.playbackSpeed,
              color: bar.speed == 1.0 ? Colors.white : _accent,
              onPressed: () => _pickSpeed(ctx, bar.speed),
            ),
          ),
          _BarButton(
            icon: widget.isFullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
            tooltip: widget.isFullscreen ? l.exitFullscreen : l.fullscreen,
            onPressed: widget.onFullscreen,
          ),
        ],
      ),
    );
    if (widget.isFullscreen) controls = SafeArea(top: false, child: controls);

    return Stack(
      fit: StackFit.expand,
      children: [
        // Tap target for the video itself (sibling of the bar, so taps on
        // the bar never reach it).
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              setState(() => _visible = !_visible);
              if (_visible) _scheduleHide();
            },
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: IgnorePointer(
            ignoring: !show,
            child: AnimatedOpacity(
              opacity: show ? 1 : 0,
              duration: const Duration(milliseconds: 180),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.transparent,
                      Colors.black.withValues(alpha: .7),
                    ],
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.only(top: 14), // gradient room
                  child: controls,
                ),
              ),
            ),
          ),
        ),
        // Seek-lock hint: spinner only — when it vanishes, seek is
        // unlocked. Kept at the top so it never covers the subtitles.
        if (scrubLocked && show)
          Positioned(
            left: 0,
            right: 0,
            top: widget.isFullscreen ? 16 : 12,
            child: IgnorePointer(
              child: Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: const Color(0x99000000),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 9, vertical: 9),
                    child: SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// (position, max) in ms for the seek bar: the drag wins while scrubbing.
  (double, double) _positionMs() {
    final v = _c.value;
    final durMs = v.duration.inMilliseconds;
    final maxMs = durMs > 0 ? durMs.toDouble() : 1.0;
    final posMs =
        (_drag.value ?? v.position.inMilliseconds.toDouble()).clamp(0.0, maxMs);
    return (posMs, maxMs);
  }

  static String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    final s = d.inSeconds.remainder(60);
    final mm = h > 0 ? m.toString().padLeft(2, '0') : '$m';
    return '${h > 0 ? '$h:' : ''}$mm:${s.toString().padLeft(2, '0')}';
  }
}

class _BarButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final Color color;
  final VoidCallback? onPressed; // null → disabled (dimmed)

  const _BarButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.color = Colors.white,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: onPressed,
      tooltip: tooltip,
      icon: Icon(icon),
      iconSize: 22,
      color: color,
      disabledColor: Colors.white30,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 36, height: 36),
      visualDensity: VisualDensity.compact,
    );
  }
}