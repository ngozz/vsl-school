import 'package:video_player/video_player.dart';

/// Closed captions that prefer English and fall back to Vietnamese.
///
/// Both files must come from the same source SRT (same cue count and order),
/// which is exactly how `tools/i18n/merge.dart` writes `data/srt_en/`. A
/// missing, empty, or out-of-sync English file falls back to Vietnamese only,
/// so the player never loses the existing captions. The two languages are
/// never shown together.
///
/// Parsing never throws: a malformed file yields no cues (video_player reads
/// [captions] inside `initialize()`, so a throw would fail the whole video).
class PreferredCaptionFile extends ClosedCaptionFile {
  final String vietnamese;
  final String? english;
  List<Caption>? _cache;

  PreferredCaptionFile(this.vietnamese, this.english);

  @override
  List<Caption> get captions {
    final cached = _cache;
    if (cached != null) return cached;

    final vi = _parse(vietnamese) ?? const <Caption>[];
    final enText = english;
    if (enText == null || enText.trim().isEmpty) return _cache = vi;

    final en = _parse(enText);
    if (en == null) return _cache = vi; // malformed English: Vietnamese only
    if (vi.isEmpty) return _cache = en;
    if (en.length != vi.length) return _cache = vi;

    return _cache = [
      for (var i = 0; i < vi.length; i++)
        Caption(
          number: vi[i].number,
          start: vi[i].start,
          end: vi[i].end,
          text: en[i].text.trim().isEmpty ? vi[i].text : en[i].text,
        ),
    ];
  }

  /// Parsed cues, or null when the SRT is malformed.
  static List<Caption>? _parse(String srt) {
    try {
      return SubRipCaptionFile(srt).captions;
    } catch (_) {
      return null;
    }
  }
}

/// The caption text at [position]: every cue covering it, one per line, in
/// start order.
///
/// video_player's own `value.caption` holds a single cue (it binary-searches
/// for one match), but some SRTs overlap on purpose. [sortedCues] must be
/// sorted by start time.
String captionTextAt(List<Caption> sortedCues, Duration position) => [
      for (final cue in sortedCues.takeWhile((cue) => cue.start <= position))
        if (position <= cue.end && cue.text.isNotEmpty) cue.text,
    ].join('\n');
