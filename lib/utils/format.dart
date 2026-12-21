/// Human-readable size for the download UI: '0 MB', '37 MB', '2.7 GB'.
String formatBytes(int b) {
  if (b <= 0) return '0 MB';
  final mb = b / 1048576;
  if (mb >= 1024) return '${(mb / 1024).toStringAsFixed(1)} GB';
  return '${mb.round()} MB';
}

/// Drops a leading UTF-8 BOM. Manifests are written by PowerShell, which may
/// prepend one, and a BOM would also make the first SRT cue unparseable.
String stripBom(String s) => s.startsWith('\ufeff') ? s.substring(1) : s;
