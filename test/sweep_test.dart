import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vsl_school/services/download_service.dart';

VideoEntry _e(String name, int size, [String sha = '']) =>
    VideoEntry(name: name, size: size, sha256: sha);

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('vsl_sweep_'));
  tearDown(() => dir.deleteSync(recursive: true));

  void video(String name, int size) =>
      File('${dir.path}/$name.mp4').writeAsBytesSync(List.filled(size, 0));
  void meta(String name, int size, [String sha = '']) =>
      File('${dir.path}/$name.meta').writeAsStringSync(
          jsonEncode({'name': name, 'size': size, 'sha256': sha}));
  Set<String> files() =>
      {for (final f in dir.listSync()) f.uri.pathSegments.last};

  test('a valid sidecar wins over the catalog', () async {
    video('A_01', 10);
    meta('A_01', 10, 'old');
    // The CDN has a different size now; the verified copy stays playable.
    final kept = await sweepDownloads(dir.path,
        catalog: {'A_01': _e('A_01', 99, 'new')}, bundled: const {});
    expect(kept.keys, ['A_01']);
    expect(kept['A_01']!.sha256, 'old');
    expect(files(), {'A_01.mp4', 'A_01.meta'});
  });

  test('a copy without sidecar is healed by an exact catalog size', () async {
    video('B_01', 12);
    video('B_02', 7);
    final kept = await sweepDownloads(dir.path,
        catalog: {'B_01': _e('B_01', 99)},
        bundled: {'B_01': _e('B_01', 12, 'b1'), 'B_02': _e('B_02', 7)});
    expect(kept.keys, unorderedEquals(['B_01', 'B_02']));
    expect(kept['B_01']!.sha256, 'b1'); // the bundled entry matched
    // The sidecar is written now.
    final m = jsonDecode(File('${dir.path}/B_01.meta').readAsStringSync());
    expect(m['size'], 12);
    expect(files(), {'B_01.mp4', 'B_01.meta', 'B_02.mp4', 'B_02.meta'});
  });

  test('broken copies, orphaned sidecars and junk are removed', () async {
    video('C_01', 5); // sidecar records another size, catalog too
    meta('C_01', 6);
    video('C_02', 5); // unknown to every catalog
    meta('C_03', 4); // sidecar without its video
    File('${dir.path}/C_04.mp4.part').writeAsStringSync('x');
    File('${dir.path}/notes.txt').writeAsStringSync('x');
    File('${dir.path}/C_05.meta').writeAsStringSync('{not json');
    final kept = await sweepDownloads(dir.path,
        catalog: {'C_01': _e('C_01', 9)}, bundled: const {});
    expect(kept, isEmpty);
    expect(files(), isEmpty);
  });

  test('an unknown size in the catalog never heals', () async {
    video('D_01', 0);
    final kept = await sweepDownloads(dir.path,
        catalog: {'D_01': _e('D_01', 0)}, bundled: const {});
    expect(kept, isEmpty);
    expect(files(), isEmpty);
  });

  test('a missing directory yields nothing', () async {
    final kept = await sweepDownloads('${dir.path}/nope',
        catalog: const {}, bundled: const {});
    expect(kept, isEmpty);
  });

  group('staging', () {
    late String staging;
    setUp(() {
      staging = '${dir.path}/.staging';
      Directory(staging).createSync();
    });
    void stagedMeta(String name, int size, String sha) =>
        File('$staging/$name.meta').writeAsStringSync(
            jsonEncode({'name': name, 'size': size, 'sha256': sha}));

    test('a verified replacement cut short is moved into place', () async {
      video('A_01', 5);
      meta('A_01', 5, 'old');
      File('$staging/A_01.mp4').writeAsBytesSync(List.filled(8, 1));
      stagedMeta('A_01', 8, 'new');
      // Killed between the two moves; same size, so only the sidecar tells.
      video('B_01', 6);
      meta('B_01', 6, 'old');
      stagedMeta('B_01', 6, 'new');
      final kept =
          await sweepDownloads(dir.path, catalog: const {}, bundled: const {});
      expect(kept['A_01']!.sha256, 'new');
      expect(File('${dir.path}/A_01.mp4').lengthSync(), 8);
      expect(kept['B_01']!.sha256, 'new');
      expect(Directory(staging).listSync(), isEmpty);
    });

    test('an unverified file is left to its task', () async {
      video('A_01', 5);
      meta('A_01', 5, 'old');
      File('$staging/A_01.mp4').writeAsBytesSync([1]);
      final kept =
          await sweepDownloads(dir.path, catalog: const {}, bundled: const {});
      expect(kept['A_01']!.sha256, 'old');
      expect(File('$staging/A_01.mp4').existsSync(), isTrue);
    });

    test('orphans go, files in flight or of this run stay', () {
      for (final n in ['old', 'busy', 'fresh']) {
        File('$staging/$n.mp4').writeAsBytesSync([1]);
      }
      for (final n in ['old', 'busy']) {
        File('$staging/$n.mp4').setLastModifiedSync(DateTime(2025));
      }
      clearStagedOrphans(dir.path,
          keep: (n) => n == 'busy', before: DateTime(2026));
      expect({
        for (final f in Directory(staging).listSync()) f.uri.pathSegments.last,
      }, {'busy.mp4', 'fresh.mp4'});
    });
  });

  test('manifestIsOlder compares timestamps only', () {
    const a = '2026-10-30T06:55:46Z', b = '2026-11-01T00:00:00Z';
    expect(manifestIsOlder(a, b), isTrue);
    expect(manifestIsOlder(b, a), isFalse);
    expect(manifestIsOlder(a, a), isFalse);
    expect(manifestIsOlder('', a), isFalse);
    expect(manifestIsOlder(a, ''), isFalse);
  });
}
