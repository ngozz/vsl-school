// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Vietnamese (`vi`).
class AppLocalizationsVi extends AppLocalizations {
  AppLocalizationsVi([String locale = 'vi']) : super(locale);

  @override
  String get appTitle => 'VSL School';

  @override
  String get appWindowTitle => 'VSL School — Bài giảng Ký hiệu Việt Nam';

  @override
  String get settingsTooltip => 'Cài đặt';

  @override
  String loadError(String error) {
    return 'Lỗi tải dữ liệu:\n$error';
  }

  @override
  String get cdnUnavailable =>
      'Hiện không tải xuống được. Hãy khởi động lại ứng dụng rồi thử lại.';

  @override
  String get settingsTitle => 'Cài đặt';

  @override
  String get settingsTheme => 'Giao diện';

  @override
  String get themeDark => 'Tối';

  @override
  String get themeBlack => 'Đen';

  @override
  String get themeLight => 'Sáng';

  @override
  String get settingsLanguage => 'Ngôn ngữ';

  @override
  String get languageVietnamese => 'Tiếng Việt';

  @override
  String get languageEnglish => 'English';

  @override
  String get rememberSpeed => 'Ghi nhớ tốc độ phát';

  @override
  String get rememberSpeedHint => 'Áp dụng tốc độ đã chọn cho video kế tiếp';

  @override
  String get autoPlayNext => 'Tự động phát phần tiếp theo';

  @override
  String get autoPlayNextHint =>
      'Khi một phần kết thúc, chuyển ngay sang phần sau';

  @override
  String get settingsDownloads => 'Tải xuống & cập nhật';

  @override
  String downloadedSummary(
    int lessons,
    int lessonsTotal,
    int videos,
    String size,
  ) {
    return 'Đã tải: $lessons/$lessonsTotal bài ($videos video, $size)';
  }

  @override
  String get checkUpdates => 'Kiểm tra cập nhật khi mở ứng dụng';

  @override
  String get checkUpdatesOff =>
      'Tắt = app hoàn toàn ngoại tuyến sau khi đã tải';

  @override
  String get downloadAll => 'Tải toàn bộ nội dung';

  @override
  String get checkNow => 'Kiểm tra cập nhật';

  @override
  String get deleteDownloaded => 'Xoá dữ liệu đã tải';

  @override
  String get replayIntro => 'Xem lại hướng dẫn';

  @override
  String lessonCount(int count) {
    return 'Số bài học: $count';
  }

  @override
  String get dataCredit =>
      'Nội dung bài học từ “App Khiem Thinh” (qipedc.moet.gov.vn).';

  @override
  String get allDownloaded => 'Toàn bộ nội dung đã được tải về máy.';

  @override
  String get mobileDataDeclined => 'Sẽ không tải bằng dữ liệu di động.';

  @override
  String downloadStarted(int count) {
    return 'Đã bắt đầu tải $count video…';
  }

  @override
  String downloadAllInterrupted(int count) {
    return 'Tải toàn bộ bị gián đoạn — còn $count video. Tiếp tục?';
  }

  @override
  String get resume => 'Tiếp tục';

  @override
  String deletedVideos(int count) {
    return 'Đã xoá $count video.';
  }

  @override
  String updateCheckFailed(String error) {
    return 'Không thể kiểm tra: $error';
  }

  @override
  String get upToDate => 'Nội dung đã là bản mới nhất.';

  @override
  String get subjectMath => 'Toán';

  @override
  String get subjectLiterature => 'Tiếng Việt';

  @override
  String get subjectMathShort => 'Số';

  @override
  String get subjectLiteratureShort => 'TV';

  @override
  String gradeChip(int grade) {
    return 'Lớp $grade';
  }

  @override
  String get hasUpdate => 'Có bản cập nhật';

  @override
  String get lessonDownloaded => 'Bài học đã được tải về máy.';

  @override
  String get lessonEmpty => 'Bài học chưa có nội dung';

  @override
  String get downloadedBadge => 'Đã tải về máy';

  @override
  String get cancelDownload => 'Huỷ tải';

  @override
  String get downloadLesson => 'Tải bài này về máy';

  @override
  String tilePartlyDownloaded(int done, int total) {
    return 'Đã tải $done/$total video';
  }

  @override
  String bannerDeleting(int done, int total) {
    return 'Đang xoá $done/$total video…';
  }

  @override
  String get bannerCanceling => 'Đang huỷ tải…';

  @override
  String bannerDownloading(int done, int total) {
    return 'Đang tải $done/$total video…';
  }

  @override
  String get cancel => 'Huỷ';

  @override
  String get deleteTitle => 'Xoá dữ liệu đã tải';

  @override
  String deleteBody(int count, String size) {
    return 'Xoá $count video đã tải (~$size)? Video sẽ phát trực tuyến từ CDN.';
  }

  @override
  String get delete => 'Xoá';

  @override
  String get batchTitle => 'Tải xuống nội dung';

  @override
  String batchBody(int count, String size) {
    return 'Sẽ tải $count video (~$size).\nNên dùng Wi-Fi. Tiếp tục?';
  }

  @override
  String get later => 'Để sau';

  @override
  String get download => 'Tải';

  @override
  String get noWifiTitle => 'Không thấy Wi-Fi';

  @override
  String noWifiBody(String size) {
    return 'Thiết bị đang dùng dữ liệu di động. Tiếp tục tải (~$size)?';
  }

  @override
  String get continueLabel => 'Tiếp tục';

  @override
  String get offline => 'Không có kết nối mạng. Hãy kết nối rồi thử lại.';

  @override
  String get lessonDownloadTitle => 'Đang tải bài học';

  @override
  String lessonProgress(
    int done,
    int total,
    String doneSize,
    String totalSize,
  ) {
    return '$done/$total video — $doneSize / $totalSize';
  }

  @override
  String lessonDownloadFailed(int count) {
    return 'Không tải được $count video. Kiểm tra kết nối rồi thử lại.';
  }

  @override
  String get retry => 'Thử lại';

  @override
  String get close => 'Đóng';

  @override
  String get updateTitle => 'Có bản cập nhật nội dung';

  @override
  String updateChanged(int count) {
    return '$count video thay đổi';
  }

  @override
  String updateRemoved(int count) {
    return '$count video bỏ';
  }

  @override
  String updateMore(int count) {
    return '… và $count bài khác';
  }

  @override
  String updateLessonLine(String lesson, String detail) {
    return '$lesson: $detail';
  }

  @override
  String get updateOtherGroup => 'Khác';

  @override
  String updateTotal(int files, String size) {
    return 'Tổng: $files video (~$size). Cập nhật để dùng bản mới nhất.';
  }

  @override
  String get update => 'Cập nhật';

  @override
  String updateStarted(int count) {
    return 'Đang tải lại $count video cập nhật…';
  }

  @override
  String get replay => 'Phát lại';

  @override
  String get pause => 'Tạm dừng';

  @override
  String get play => 'Phát';

  @override
  String get subtitles => 'Phụ đề';

  @override
  String get playbackSpeed => 'Tốc độ phát';

  @override
  String get exitFullscreen => 'Thu nhỏ';

  @override
  String get fullscreen => 'Toàn màn hình';

  @override
  String get nextPart => 'Phần tiếp theo';

  @override
  String get videoError => 'Không phát được video này.';

  @override
  String get onboardingSkip => 'Bỏ qua';

  @override
  String get onboardingNext => 'Tiếp tục';

  @override
  String get onboardingStart => 'Bắt đầu';

  @override
  String get languageTitle => 'Chọn ngôn ngữ';

  @override
  String get languageSubtitle =>
      'Bạn có thể đổi lại bất cứ lúc nào trong Cài đặt.';

  @override
  String get introWelcomeTitle => 'Chào mừng đến với VSL School';

  @override
  String get introWelcomeBody =>
      'Bài giảng Ký hiệu Việt Nam cho Toán và Tiếng Việt, lớp 1–5, kèm video và phụ đề.';

  @override
  String get introOfflineTitle => 'Dùng offline hoàn toàn';

  @override
  String get introOfflineBody =>
      'Vào Cài đặt → “Tải toàn bộ nội dung” (~2,6 GB) để tải mọi bài học về máy. Sau đó tắt “Kiểm tra cập nhật khi mở ứng dụng” — khi đó app không cần mạng nữa.';

  @override
  String get introFullBody =>
      'Mọi bài học đã có sẵn trong ứng dụng. Bạn không cần tải thêm và cũng không cần mạng.';

  @override
  String get introWebTitle => 'Xem trực tuyến';

  @override
  String get introWebBody =>
      'Bài học phát trực tiếp trên web nên cần có kết nối mạng. Ứng dụng Android và iOS có thể tải bài học về máy để học offline.';

  @override
  String get introSourceTitle => 'Nguồn dữ liệu';

  @override
  String get introSourceBody =>
      'Nội dung, video và phụ đề từ cổng Ký hiệu Việt Nam quốc gia: “App Khiem Thinh” (qipedc.moet.gov.vn) — Trung tâm Ký hiệu Việt Nam / Bộ Giáo dục và Đào tạo. Ứng dụng dùng làm cá nhân, không phải tác phẩm gốc. Chúc học tốt!';

  @override
  String get notifChannelName => 'Tải video';

  @override
  String get notifRunningTitle => 'Đang tải video';

  @override
  String get notifCompleteTitle => 'Đã tải xong';

  @override
  String notifCompleteBody(int count) {
    return 'Đã tải $count video về máy';
  }

  @override
  String get notifErrorTitle => 'Một số video chưa tải được';

  @override
  String notifErrorBody(int failed, int total) {
    return '$failed/$total video tải không thành công';
  }

  @override
  String appVersion(String version, String build) {
    return 'Phiên bản $version ($build)';
  }

  @override
  String get backgroundStallHint =>
      'Tải xuống có vẻ bị dừng khi ứng dụng chạy nền. Nếu bạn dùng ứng dụng tường lửa/VPN (như Rethink DNS), hãy cho phép ứng dụng này dùng mạng khi chạy nền.';
}
