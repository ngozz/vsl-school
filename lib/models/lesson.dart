/// Lesson data model.
///
/// Lesson id scheme: `{TOAN|TV}L{grade}KB{bai}` e.g. TOANL3KB01 — Toán,
/// grade 3, bài 1. A lesson is a sequence of video segments
/// (`{lesson}_{segNN}.mp4`) enumerated in `tablecontent/{lesson}.json`.
class Lesson {
  final String id; // e.g. TOANL3KB01
  final String title;
  final String titleEn; // English companion title (empty when missing)

  Lesson({required this.id, required this.title, this.titleEn = ''});

  Lesson withEnglish(String english) =>
      Lesson(id: id, title: title, titleEn: english.trim());

  static final _titleBreak = RegExp(r'\s*\n\s*');

  /// Title to show for the current interface language.
  ///
  /// Literature titles use a hard line break between the lesson topic and its
  /// word list ("Learning Rhymes:\nang, ăng, ..."). Keep the data as-is, but
  /// let the card wrap naturally instead of spending one of its three lines on
  /// that break.
  String displayTitle({required bool english}) {
    final text = english && titleEn.isNotEmpty ? titleEn : title;
    return text.replaceAll(_titleBreak, ' ').trim();
  }

  static Lesson fromMap(Map<String, dynamic> j) =>
      Lesson(id: j['_id'] as String, title: j['title'] as String);
}

/// Leading lesson id of a lesson or video name; groups: subject, grade, bài.
final RegExp lessonIdRegex = RegExp(r'^(TOAN|TV)L([1-5])KB(\d+)');

/// Lesson id for a video name ('TOANL1KB01_02' → 'TOANL1KB01'), else null.
String? lessonIdOf(String name) => lessonIdRegex.firstMatch(name)?.group(0);

/// One playing part of a lesson (one segment video + heading text).
class LessonSegment {
  final String content; // outline text
  final String contentEn; // English heading (empty when missing)
  final String level; // section numbering ("1")
  final String video; // e.g. TOANL3KB01_02

  LessonSegment({
    required this.content,
    this.contentEn = '',
    required this.level,
    required this.video,
  });

  LessonSegment withEnglish(String english) => LessonSegment(
        content: content,
        contentEn: english.trim(),
        level: level,
        video: video,
      );

  String displayContent({required bool english}) =>
      english && contentEn.isNotEmpty ? contentEn : content;

  static LessonSegment? fromJson(Map<String, dynamic> j) {
    final video = j['video'];
    if (video is! String || video.isEmpty) return null;
    return LessonSegment(
      content: (j['content'] as String?) ?? '',
      level: (j['level'] as String?) ?? '',
      video: video,
    );
  }
}

enum Subject { math, literature }

/// How the lesson screen lays out one outline row.
enum OutlineRole {
  /// A level-"0" row: heads a section (bold, no indent).
  section,

  /// A level-"1" row inside the section above it (indented).
  child,

  /// A level-"1" row outside any section.
  item,
}

/// Leading outline number ('4.', '2.1.', '2.1'); letters ('a.') are not
/// numbers here, so they always read as sub-items.
final RegExp _outlineNumber = RegExp(r'^\s*(\d+(?:\.\d+)+\.?|\d+[.)])(?=\s|$)');

/// Depth of a row's leading number ('4.' → 1, '2.1.' → 2), or 0 for none.
int _outlineDepth(String text) {
  final m = _outlineNumber.firstMatch(text);
  if (m == null) return 0;
  return RegExp(r'\d+').allMatches(m.group(1)!).length;
}

/// Layout role of every outline row.
///
/// The data marks section headers with level "0" but every other row with
/// level "1", including top-level ones after a section ("3." header, "a.",
/// "b.", then "4. Củng cố"). So a section runs from its header until a
/// level-"1" row numbered at the header's own depth or above, or the next
/// header. Numbering is read from the Vietnamese text, which always has it.
List<OutlineRole> outlineRoles(List<LessonSegment> rows) {
  final roles = <OutlineRole>[];
  int? section; // depth of the open section's header, null outside one
  for (final row in rows) {
    if (row.level == '0') {
      final depth = _outlineDepth(row.content);
      section = depth == 0 ? 1 : depth;
      roles.add(OutlineRole.section);
      continue;
    }
    final depth = _outlineDepth(row.content);
    if (section != null && depth != 0 && depth <= section) section = null;
    roles.add(section == null ? OutlineRole.item : OutlineRole.child);
  }
  return roles;
}
