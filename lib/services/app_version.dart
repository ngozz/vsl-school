import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// The app's version name and build number, as set by the build
/// (`--build-name` / `--build-number`; version.json on web). Loaded once.
class AppVersion {
  AppVersion._();

  static PackageInfo? _info;
  static Future<PackageInfo?>? _loading;

  /// The loaded info; null until [load] is done, or when it failed.
  static PackageInfo? get info => _info;

  /// Loads the info once (later calls share the result); null on failure.
  static Future<PackageInfo?> load() => _loading ??= _load();

  static Future<PackageInfo?> _load() async {
    try {
      final info = await PackageInfo.fromPlatform();
      return _info = info.version.isEmpty ? null : info;
    } catch (e) {
      debugPrint('[VERSION] $e');
      return null;
    }
  }
}
