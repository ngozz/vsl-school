# VSL School — Trường học Ký hiệu Việt Nam

[English](README.md) | **Tiếng Việt**

[![Build](https://github.com/ngozz/vsl-school/actions/workflows/build.yml/badge.svg)](https://github.com/ngozz/vsl-school/actions/workflows/build.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Release](https://img.shields.io/github/v/release/ngozz/vsl-school?display_name=tag)](https://github.com/ngozz/vsl-school/releases)
<!-- F-Droid: [![F-Droid](https://img.shields.io/f-droid/v/com.ngozz.vsl_school.svg)](https://f-droid.org/packages/com.ngozz.vsl_school/) -->

Ứng dụng Flutter ưu tiên offline với các **bài giảng video** ký hiệu — Toán
và Tiếng Việt cho lớp 1–5, theo chương trình tiểu học quốc gia Việt Nam.
Chắt lọc từ ứng dụng bài giảng "App Khiem Thinh" thành một trình đọc nhẹ với
trình phát video riêng. Giao diện tiếng Việt hoặc tiếng Anh.

**Nguồn dữ liệu:** nội dung bài học, video và phụ đề từ Cổng thông tin Ngôn
ngữ ký hiệu quốc gia [qipedc.moet.gov.vn (App Khiem Thinh)](https://qipedc.moet.gov.vn/)
(Trung tâm Ký hiệu Việt Nam / Bộ Giáo dục và Đào tạo).

## Ngôn ngữ

- **Giao diện:** tiếng Việt hoặc tiếng Anh (Cài đặt → Ngôn ngữ; cũng được hỏi
  khi mở ứng dụng lần đầu).
- **Nội dung:** toàn bộ nội dung giảng dạy gốc là **tiếng Việt** — chương
  trình tiểu học quốc gia, tên bài, đề mục, phụ đề và các video. Tiêu đề, đề
  mục và phụ đề tiếng Anh là lớp dịch đi kèm, chỉ hiển thị ở chế độ tiếng
  Anh; chế độ tiếng Việt giữ nguyên thuần Việt.
- Tên môn học theo giao diện: **Toán** là *Math*, **Tiếng Việt** (môn học
  đọc/viết tiếng Việt) là *Literature* trong giao diện tiếng Anh.
- *Ghi chú về bản dịch:* phần tiếng Anh được dịch với sự hỗ trợ của AI và
  được người thật soát một phần. Một số câu vẫn có thể hơi gượng — rất mong
  nhận được sửa lỗi qua issues.

## Cài đặt

- **Android:** APK đã ký mới nhất tại
  [Releases](https://github.com/ngozz/vsl-school/releases)
  (`vsl-school-android.apk` — bản **lite**: bài học phát từ CDN và tải về
  trong ứng dụng để dùng offline). Release chỉ phát hành bản lite; bản full
  (kèm video) là bản build local — xem
  [Biến thể build](#biến-thể-build-flutter-flavor) bên dưới.
- **Web:** <https://ngozz.github.io/vsl-school/>
- **iOS** (IPA chưa ký): thêm vào SideStore/AltStore bằng nguồn bên dưới.

### Yêu cầu

- **Android 7.0 trở lên.** Từ Android 13, ứng dụng xin quyền thông báo vào
  lần đầu tải toàn bộ; thông báo tải hiển thị tiến độ trực tiếp và nút Huỷ.
- **iOS 15.0 trở lên.** Từ iOS 26, "Tải toàn bộ" còn hiện tiến độ dưới dạng
  Live Activity (khi cài bình thường qua SideStore/AltStore; không hoạt động
  trong LiveContainer).
- **Ứng dụng tường lửa / VPN** chặn ứng dụng chạy nền (ví dụ Rethink DNS) sẽ
  làm dừng tải ngay khi bạn rời ứng dụng. Hãy cho phép VSL School dùng mạng khi
  chạy nền trong ứng dụng đó.

## Ảnh minh họa

Giao diện tiếng Việt:

<p align="center">
  <a href="ss/1_vn.jpg"><img src="ss/1_vn.jpg" width="23%" alt="Onboarding — Chào mừng đến với VSL School"></a>&nbsp;<a href="ss/2_vn.jpg"><img src="ss/2_vn.jpg" width="23%" alt="Trang môn Toán — chọn lớp"></a>&nbsp;<a href="ss/3_vn.jpg"><img src="ss/3_vn.jpg" width="23%" alt="Trang môn Tiếng Việt"></a>&nbsp;<a href="ss/4_vn.jpg"><img src="ss/4_vn.jpg" width="23%" alt="Màn hình bài học — video và đề mục"></a>
</p>

Giao diện tiếng Anh:

<p align="center">
  <a href="ss/1.jpg"><img src="ss/1.jpg" width="23%" alt="Onboarding (English UI)"></a>&nbsp;<a href="ss/2.jpg"><img src="ss/2.jpg" width="23%" alt="Math lessons — grade filter (English UI)"></a>&nbsp;<a href="ss/3.jpg"><img src="ss/3.jpg" width="23%" alt="Literature lessons (English UI)"></a>&nbsp;<a href="ss/4.jpg"><img src="ss/4.jpg" width="23%" alt="Lesson player — English titles, outline and captions"></a>
</p>

*Chạm vào ảnh để xem kích thước đầy đủ.*

## Tính năng

- **Duyệt bài học** — chip chọn môn (Toán / Tiếng Việt, hoặc Math /
  Literature) + chip chọn lớp (Lớp 1–5 / Grade 1–5), danh sách bài kèm ảnh
  thu nhỏ video.
- **Màn hình bài học** — đề mục đồng bộ với video; chạm vào mục bất kỳ để
  nhảy đến phần đó.
- **Trình phát riêng** (`lib/widgets/lesson_video_player.dart`, dựa trên
  `video_player`) — phát H.264/AAC mp4, phụ đề SRT (tiếng Việt, hoặc tiếng
  Anh ở giao diện tiếng Anh) với nút CC, menu tốc độ (0.25×–1.5×), điều
  khiển ẩn/hiện khi chạm, toàn màn hình xử lý dọc/ngang.
- **Nội dung tiếng Anh** — tiêu đề, đề mục và phụ đề tiếng Anh; phụ đề đổi
  theo ngôn ngữ giao diện.
- **Cá nhân hóa** — ghi nhớ tốc độ phát, ba giao diện (tối / đen hoàn toàn
  AMOLED / sáng, Material 3 xanh lá), tải xuống kèm kiểm tra cập nhật.

## Cấu trúc dự án

```
vsl-school/
├── data/
│   ├── json/            # title.json (danh mục bài) + translate.json, exercises/, interactive/ (dành cho tương lai)
│   │   └── tablecontent/  # 150 đề mục bài học (ánh xạ đoạn + video)
│   ├── videos/          # 772 video bài học đã encode lại (H.264 mp4 + AAC)
│   ├── srt/             # 753 file phụ đề tiếng Việt (SRT)
│   ├── srt_en/          # 751 file phụ đề tiếng Anh (SRT)
│   └── thumbs/          # 150 ảnh thu nhỏ bài học (WebP)
├── lib/
│   ├── main.dart        # điểm vào app + theme Material You
│   ├── models/lesson.dart
│   ├── services/        # danh mục bài học, cài đặt, tải xuống, phụ đề
│   ├── screens/         # home (duyệt) + màn hình bài học
│   └── widgets/lesson_video_player.dart
├── ss/                  # ảnh chụp dùng trong README này (giao diện Việt + Anh)
├── tools/              # manifest media + deploy CDN (xem Cập nhật media), i18n
├── .github/workflows/   # CI build + release và checks (xem bên dưới)
└── icon.png             # nguồn icon launcher
```

Phần dữ liệu do tôi thực hiện: media gốc thời Unity (.webm) được encode lại
thành H.264/AAC mp4 để chạy đa nền tảng, phụ đề xuất ra SRT.

## Build

```bash
flutter pub get
flutter run                          # chạy trên thiết bị (flavor lite)
flutter build apk --release          # Android, lite (flavor mặc định; CI ký release)
flutter build apk --release --flavor full   # Android, kèm video (~3 GB)
flutter build web --release          # Web → build/web (luôn lite)
flutter build ios --no-codesign --flavor lite  # iOS (cần Xcode + macOS)
```

### Biến thể build (Flutter flavor)

`lite` là flavor mặc định (`default-flavor: lite`); `full` kèm thêm
`data/videos/` nên phát video không cần mạng. Flavor cũng điều khiển
`CdnConfig.useCdn` (`appFlavor != 'full'`), nên code và asset không thể lệch
nhau.

| Flavor | Media | Kích thước APK |
|---|---|---|
| `lite` (mặc định) | phát từ CDN, tải về trong ứng dụng | ~54 MB |
| `full` | kèm `data/videos/` | ~3 GB |

- **Release chỉ phát hành bản lite.** APK full ~3 GB là quá lớn cho GitHub
  Releases, nên CI chỉ chạy `flutter build apk --release --flavor lite` và
  IPA lite chưa ký. Bản full vẫn build local được:
  `flutter build apk --release --flavor full` (và
  `flutter build ios --no-codesign --flavor full` trên macOS). Nó cài cạnh
  bản lite được vì `full` thêm `.full` vào application ID (Android) / bundle
  ID (iOS). Bản full build local sẽ ký debug nếu chưa tạo
  `android/key.properties` như bên dưới.
- **Web luôn là lite** (flavor mặc định), nên asset video kèm sẵn bị loại
  tự động.

### Ký release Android

Keystore được tạo **một lần** và giữ mãi mãi: Android không cho cập nhật ứng
dụng đã cài nếu khóa ký thay đổi. Hãy sao lưu (ví dụ Google Drive) và không
bao giờ commit — `android/key.properties`, `*.jks` và `*.keystore` bị
git-ignore.

```powershell
# từ vsl-school/android/app
keytool -genkeypair -v -keystore vsl-school.jks -storetype PKCS12 `
  -keyalg RSA -keysize 2048 -validity 10000 -alias vsl-school
```

- Dùng **một mật khẩu** cho store và key (PKCS12 yêu cầu vậy).
- Mất keystore nghĩa là mọi người dùng phải gỡ cài đặt trước khi cập nhật.

Thêm bốn repository secrets (**Settings → Secrets and variables → Actions**):

| Secret | Giá trị |
|---|---|
| `ANDROID_KEYSTORE_BASE64` | kết quả PowerShell bên dưới |
| `ANDROID_STORE_PASSWORD` | mật khẩu keystore |
| `ANDROID_KEY_ALIAS` | `vsl-school` |
| `ANDROID_KEY_PASSWORD` | giống mật khẩu store |

```powershell
[Convert]::ToBase64String([IO.File]::ReadAllBytes("vsl-school.jks"))
```

CI giải mã vào `android/app/vsl-school.jks` và ghi `android/key.properties`
(`storeFile=vsl-school.jks`) trước khi `flutter build apk --release --flavor
lite`; thiếu secret thì APK được ký debug.

**Chuyển đổi một lần:** APK trước đây được ký debug nên Android không cho cài
bản ký release đè lên. Gỡ ứng dụng cũ một lần (điều này cũng xóa video đã tải
và cài đặt), rồi cài APK mới.

## CI/CD (GitHub Actions)

`.github/workflows/build.yml` build và publish tự động. Trigger:

| Trigger | Kết quả |
|---|---|
| Commit có **tin nhắn chứa `[build]`** | Build bản lite: Android APK + Web + iOS IPA chưa ký |
| **Thủ công** (`workflow_dispatch`) | Như trên, bất cứ lúc nào |
| Push khác lên `main`, hoặc pull request | Chỉ chạy **Checks** (`checks.yml`): analyze + test, không build hay release |

Mỗi lần build thành công **tạo một GitHub Release** (tag `build-<N>`,
tên `VSL School <phiên bản> (<N>)`) chứa:

- `vsl-school-android.apk` — bản lite, cài trực tiếp được (được ký release trong CI)
- `vsl-school-ios-unsigned.ipa` — chưa ký; ký lại hoặc dùng công cụ sideload
  (ví dụ AltStore, Sideloadly) để cài
- `vsl-school-web.zip` — bản web tĩnh

Bản web cũng được **triển khai lên GitHub Pages** tự động mỗi lần build
`main` (base path được ném vào lúc build nên chạy được dưới `/<repo>/`), tại
`https://ngozz.github.io/vsl-school/`.

**Đánh số phiên bản.** `pubspec.yaml` đặt hai số đầu của phiên bản
(`version: 1.1.0+1` nghĩa là 1.1; tự tăng khi cần lên 1.2 hay 2.0). CI đặt số
thứ ba bằng số `1.1.x` lớn nhất đã phát hành + 1 (về `.0` sau khi tăng hai số
đầu), và số build `<N>` bằng tag `build-<N>` lớn nhất + 1. Cả hai chỉ tăng khi
build thành công: push thường và build lỗi không làm tăng số, vì release chỉ
được tạo khi mọi job build đều đạt. APK, IPA và nguồn SideStore/AltStore
đều mang cùng `<phiên bản> (<N>)`, nhờ vậy SideStore/AltStore mới đề xuất cập
nhật được. GitHub Pages chỉ được triển khai sau khi release đã tạo xong, nên
nguồn không bao giờ trỏ tới IPA cũ hơn.

Muốn đưa lên Play Store hay F-Droid? Xem [PUBLISHING.md](PUBLISHING.md).

## iOS qua SideStore / AltStore

Bản iOS có thể thêm vào SideStore hoặc AltStore bằng nguồn này:

```
https://ngozz.github.io/vsl-school/altstore-source.json
```

Nó trỏ tới bản IPA chưa ký mới nhất; SideStore/AltStore ký khi cài (cùng cơ
chế với vsl-dictionary). File nằm ở `web/altstore-source.json` và được đẩy
lên Pages theo mỗi bản web — tăng `version`/`date` khi muốn SideStore thấy
bản cập nhật.

### Ghi chú setup repo

1. Bật **Actions → Settings → Pages → GitHub Pages** với nguồn là workflow
   (job `deploy-pages` tự cấu hình việc này).
2. APK Android được **ký release** trong CI từ bốn repository secrets:
   `ANDROID_KEYSTORE_BASE64` (base64 của `vsl-school.jks`),
   `ANDROID_STORE_PASSWORD`, `ANDROID_KEY_ALIAS` (`vsl-school`) và
   `ANDROID_KEY_PASSWORD`. Thiếu chúng bản build sẽ ký debug nên fork và chạy
   local vẫn hoạt động. Xem [Ký release Android](#ký-release-android).
3. Build iOS không cần setup thêm (không có cấu hình ký = IPA chưa ký trên
   macOS runner).
4. Media (~2,7 GB) làm repo nặng; cân nhắc [`git lfs`](https://git-lfs.com)
   cho `data/videos/*` nếu gặp giới hạn push — hoặc bỏ media khỏi git và
   phát từ CDN ở vòng sau. Lưu ý: máy build của F-Droid clone cả repo nên
   cần làm gọn trước khi gửi (xem [PUBLISHING.md](PUBLISHING.md)).

## Cập nhật media (CDN)

Video bài học, phụ đề và ảnh thu nhỏ được phục vụ từ một host Cloudflare Workers
static assets, <https://vsl-school-media.ngozz.workers.dev> (`CdnConfig.baseUrl` trong `lib/config.dart`), là bản
sao của `data/`. Sau khi thêm, xoá hoặc encode lại media:

1. Đặt file vào `data/videos/` (phụ đề trong `data/srt/` và `data/srt_en/`, ảnh thu nhỏ trong `data/thumbs/`). Video là MP4 H.264 có `+faststart`.
2. Chạy `.\tools\deploy_media.ps1` (PowerShell). Script tạo lại
   `data/json/videos.json` (kích thước + SHA-256), rồi tải `data/` lên bằng
   `npx wrangler deploy`; chỉ những file thay đổi mới được tải lên. Cài đặt
   một lần: Node.js và `npx wrangler login`.
3. Commit `data/` (gồm cả `data/json/videos.json`) để bản build sau dùng
   cùng manifest.

Media thay đổi không cần phát hành lại ứng dụng: ứng dụng đã cài sẽ tải
manifest mới khi mở, đề xuất cập nhật các video đã đổi và kiểm tra mọi file
tải về theo manifest đó. Giới hạn gói Free: 25 MiB mỗi file và 20.000 file
mỗi lần deploy.

## Ghi công dữ liệu

Nội dung bài học lấy từ cổng ngôn ngữ ký hiệu quốc gia
[App Khiem Thinh (qipedc.moet.gov.vn)](https://qipedc.moet.gov.vn/)
(Trung tâm Ký hiệu Việt Nam / Bộ Giáo dục và Đào tạo). Dự án này là trình đọc
dùng cá nhân, không phải sản phẩm gốc.

## Giấy phép

[MIT](LICENSE) — nội dung bài học thuộc về nhà xuất bản gốc của nó (xem ghi
công ở trên).
