import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart'
    show VideoCreationOptions, VideoEvent, VideoEventType, VideoPlayerPlatform, VideoViewOptions;
import 'package:vsl_school/l10n/app_localizations.dart';
import 'package:vsl_school/main.dart' show App;
import 'package:vsl_school/widgets/lesson_video_player.dart';

class _FakePlatform extends VideoPlayerPlatform {
  final List<VideoCreationOptions> created = [];
  final Map<int, StreamController<VideoEvent>> events = {};
  final List<Duration> seeks = [];
  bool fail = false; // the next players report an error
  bool stall = false; // the next players never get ready

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    created.add(options);
    final id = created.length;
    final c = events[id] = StreamController<VideoEvent>();
    if (stall) return id;
    if (fail) {
      c.addError(PlatformException(code: 'x', message: 'broken'));
    } else {
      c.add(VideoEvent(
          eventType: VideoEventType.initialized,
          duration: const Duration(seconds: 100),
          size: const Size(1920, 1080)));
    }
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => events[playerId]!.stream;
  @override
  Future<void> seekTo(int playerId, Duration position) async =>
      seeks.add(position);
  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;
  @override
  Future<void> play(int playerId) async {}
  @override
  Future<void> pause(int playerId) async {}
  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}
  @override
  Future<void> setPreventsDisplaySleepDuringVideoPlayback(
      int playerId, bool prevents) async {}
  @override
  Future<void> dispose(int playerId) async {}
  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const SizedBox.expand();
}

void main() {
  late _FakePlatform platform;

  setUp(() {
    rootBundle.clear(); // futures cached by an earlier test never complete
    SharedPreferences.setMockInitialValues({});
    platform = _FakePlatform();
    VideoPlayerPlatform.instance = platform;
  });

  Future<void> show(WidgetTester tester, String name,
      {int token = 0, VoidCallback? onNext}) async {
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: LessonVideoPlayer(
          videoAsset: 'data/videos/$name.mp4',
          captionAsset: 'data/srt/$name.srt',
          restartToken: token,
          onNext: onNext,
        ),
      ),
    ));
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      // Captions are looked up in the real asset bundle.
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  final views = find.byType(VideoPlayer, skipOffstage: false);

  testWidgets('only one view of the video exists, in and out of fullscreen',
      (tester) async {
    await show(tester, 'none_1');
    await settle(tester);
    expect(views, findsOneWidget);
    await tester.tap(find.byIcon(Icons.fullscreen));
    await settle(tester);
    expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);
    expect(views, findsOneWidget);
    // The next part while in fullscreen.
    await show(tester, 'none_2');
    await settle(tester);
    expect(platform.created, hasLength(2));
    expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);
    expect(views, findsOneWidget);
    await tester.tap(find.byIcon(Icons.fullscreen_exit));
    await settle(tester);
    await settle(tester); // the route has faded out
    expect(find.byIcon(Icons.fullscreen), findsOneWidget);
    expect(views, findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a drag seeks once, on release; the label follows it',
      (tester) async {
    await show(tester, 'none_1');
    await settle(tester);
    final options = platform.created.single.videoPlayerOptions!;
    expect(options.backBufferDurationMs, 600000);
    final bar = tester.getRect(find.byType(Slider));
    final drag = await tester.startGesture(bar.centerLeft + const Offset(14, 0));
    for (var i = 0; i < 5; i++) {
      await drag.moveBy(Offset(bar.width / 10, 0));
      await tester.pump();
    }
    expect(platform.seeks, isEmpty);
    expect(find.text('0:00 / 1:40'), findsNothing);
    await drag.up();
    await settle(tester);
    expect(platform.seeks, hasLength(1));
    expect(platform.seeks.single, greaterThan(const Duration(seconds: 20)));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('running out during a drag does not go on to the next part',
      (tester) async {
    App.settings.setAutoPlayNext(true);
    addTearDown(() => App.settings.setAutoPlayNext(false));
    var next = 0;
    await show(tester, 'none_1', onNext: () => next++);
    await settle(tester);
    final bar = tester.getRect(find.byType(Slider));
    final drag = await tester.startGesture(bar.centerLeft + const Offset(14, 0));
    await drag.moveBy(Offset(bar.width / 3, 0));
    platform.events[1]!.add(VideoEvent(eventType: VideoEventType.completed));
    await settle(tester);
    expect(next, 0);
    await drag.up();
    await settle(tester);
    expect(next, 0);
    expect(find.byIcon(Icons.pause), findsOneWidget); // plays on
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a failed video is loaded again by its row, without the error',
      (tester) async {
    platform.fail = true;
    await show(tester, 'none_1');
    await settle(tester);
    expect(find.byIcon(Icons.error_outline), findsOneWidget);
    platform
      ..fail = false
      ..stall = true;
    await show(tester, 'none_1', token: 1);
    await settle(tester);
    expect(platform.created, hasLength(2));
    expect(find.byIcon(Icons.error_outline), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
