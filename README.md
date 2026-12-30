# VCAM — Modern Virtual Camera Tweak (RootHide & Rootless Dopamine, iOS 15–26)

Dự án Theos Objective-C / Logos viết lại hoàn toàn từ đầu với kiến trúc module sạch, không chứa mã hay URL bên thứ ba, tương thích **Dopamine RootHide**, **Dopamine Rootless** và **iOS 15–26** (`arm64` / `arm64e`).

## Tính năng nổi bật

- **Hỗ trợ 3 nguồn phát linh hoạt**:
  - **Video cục bộ** (`AVAssetReader`, lặp mượt không chớp đen, tự đọc `preferredTransform` để sửa hướng video dọc/ngang).
  - **Ảnh tĩnh** (`CIImage` tự xử lý EXIF orientation, cache trực tiếp trong RAM).
  - **URL Stream** (`AVPlayer` + `AVPlayerItemVideoOutput`, hỗ trợ HLS `.m3u8` và video HTTP/HTTPS `.mp4`/`.mov`, tự lặp VOD và tự nối lại khi stall).
- **Tự động Xoay / Resize / Crop bằng GPU Metal (`CIContext`)**:
  - Tự khớp chính xác độ phân giải và định dạng pixel buffer mục tiêu (`32BGRA`, `420v`, `420f`, 10-bit HDR) thông qua cache `CVPixelBufferPool` đa kích thước.
  - Tự động xử lý xoay khung hình khi ứng dụng trả buffer cảm biến gốc (`W > H`) trên màn hình dọc — không cần xoay video thủ công bên ngoài.
  - Hỗ trợ tùy chỉnh thời gian thực: **Cắt vừa (Fill)** / **Vừa khung (Fit)** / **Kéo giãn (Stretch)**, xoay `Auto / 0° / 90° / 180° / 270°`, và lật `Auto / Off / Ngang / Dọc`.
- **Tương thích sâu iOS 15–26 & RootHide**:
  - Dùng `AVCaptureConnection.videoRotationAngle` và `AVSampleBufferDisplayLayer.sampleBufferRenderer` trên iOS 17–26 (có fallback cho iOS 15–16).
  - Chọn media qua `PHPickerViewController` (chạy ngoài tiến trình, không gây crash quyền TCC trong các app không khai báo `NSPhotoLibraryUsageDescription`).
  - Lưu cấu hình và tệp media trực tiếp trong sandbox ứng dụng (`Library/Application Support/VCAM/` + `NSUserDefaults`), hoạt động ổn định 100% dưới cơ chế ẩn đường dẫn `.jbroot` của RootHide.
- **Điều khiển từ PC qua Web (Wi-Fi LAN)**:
  - Máy chủ HTTP tích hợp sẵn (POSIX socket thuần, không cần thư viện ngoài, hoạt động offline trong mạng nội bộ).
  - Bật **Web điều khiển (LAN)** ngay trên iPhone để nhận địa chỉ (ví dụ `http://192.168.1.15:8899`), sau đó mở trên trình duyệt PC cùng mạng Wi-Fi để kéo thả Video/Ảnh lên iPhone và điều khiển xoay/cắt/lật theo thời gian thực.
  - Upload dạng binary streaming 64 KB ghi thẳng ra đĩa (không tràn RAM), tự giải phóng socket khi ứng dụng chạy nền.
- **Giao diện UIKit thuần, song ngữ Việt / Anh**:
  - Nút nổi kính mờ gọn nhẹ trên pass-through `UIWindow` riêng (không hook `UINavigationBar` / `UIViewController`, tương thích cả SwiftUI, UIKit, Metal/Unity, Flutter).
  - Chạm để mở bảng điều khiển (`UISheetPresentationController`), nhấn giữ để bật/tắt nhanh có rung phản hồi, tự làm mờ khi không chạm, hỗ trợ chạm đúp 3 ngón tay để mở lại nếu ẩn nút nổi.

---

## Cấu trúc dự án

```text
Vcam/
├── Makefile                        # Build cho cả RootHide (mặc định) và Rootless
├── control                         # Metadata gói Debian (.deb)
├── VCAM.plist                      # Filter tiêm vào ứng dụng UIKit
├── README.md
└── src/
    ├── Tweak.x                     # Điểm khởi chạy %ctor + lọc tiến trình an toàn
    ├── Core/
    │   ├── VCAMConfig.h / .m       # Quản lý cấu hình, nhập media, song ngữ VI/EN
    │   ├── VCAMSessionState.h / .m # Theo dõi trạng thái camera thread-safe (không dùng global rời rạc)
    │   ├── VCAMFrameProvider.h / .m# Metal CIContext pipeline + AVAssetReader / Image / AVPlayer Stream
    │   └── VCAMWebServer.h / .m    # Máy chủ HTTP LAN + giao diện Web upload Video/Ảnh & điều khiển từ PC
    ├── Hooks/
    │   ├── VCAMVideoHooks.x        # Hook AVCaptureSession, PreviewLayer, VideoDataOutput
    │   └── VCAMPhotoHooks.x        # Hook AVCapturePhotoOutput, AVCapturePhoto (+ fallback StillImageOutput)
    └── UI/
        └── VCAMFloatingUI.h / .m   # Pass-through UIWindow, nút nổi kéo thả & bảng điều khiển UIKit
```

---

## Hướng dẫn Build (.deb)

> Lưu ý: Theos cần chạy trên **macOS**, **Linux**, hoặc **Windows WSL2 (Ubuntu)** đã cài đặt [Theos](https://theos.dev/docs/installation) và iOS SDK (iOS 17.4 / 18.x / 26.x SDK trong `$THEOS/sdks/`).

### 1. Chuẩn bị Theos hỗ trợ RootHide (nếu chưa có)
- Khuyến nghị dùng bản Theos hỗ trợ `THEOS_PACKAGE_SCHEME=roothide` (từ `roothide/theos` hoặc Theos bản mới có scheme `roothide`).
- Đặt SDK mới nhất (ví dụ `iPhoneOS18.2.sdk` hoặc `iPhoneOS26.0.sdk`) vào `$THEOS/sdks/`.

### 2. Biên dịch gói cho **Dopamine RootHide** (mặc định)
```bash
make clean
make FINALPACKAGE=1 package
```
File `.deb` đầu ra nằm trong thư mục `packages/` với kiến trúc `iphoneos-arm64e` (tương thích RootHide / Sileo / Zebra).

### 3. Biên dịch gói cho **Dopamine Rootless** chuẩn
```bash
make clean
make SCHEME=rootless FINALPACKAGE=1 package
```
File `.deb` đầu ra nằm trong thư mục `packages/` với kiến trúc `iphoneos-arm64`.

### 4. Tùy chỉnh phiên bản SDK cụ thể (nếu cần)
```bash
make TARGET=iphone:clang:18.2:15.0 FINALPACKAGE=1 package
```

---

## Cài đặt & Sử dụng trên iPhone

1. Cài file `.deb` trong `packages/` bằng **Sileo** / **Zebra** (hoặc chuyển sang RootHide Patcher nếu dùng bản Rootless trên RootHide).
2. Respring thiết bị (hoặc bật app mục tiêu trong danh sách tiêm tweak của RootHide Manager).
3. Mở bất kỳ ứng dụng camera nào:
   - **Chạm nút nổi** góc màn hình để mở bảng điều khiển **VCAM** (chuyển đổi ngôn ngữ `VI ↔ EN` ngay trên thanh tiêu đề).
   - Chọn **Video**, **Ảnh tĩnh** hoặc nhập **URL Stream** (`.m3u8` / `.mp4`).
   - **Nhấn giữ nút nổi** để bật/tắt nhanh camera ảo mà không cần mở bảng điều khiển.
   - Nếu đã tắt hiển thị nút nổi, **chạm đúp bằng 3 ngón tay** vào màn hình để mở lại bảng điều khiển.
   - **Truyền Video/Ảnh từ PC**: Bật **Bật máy chủ Web (Wi-Fi LAN)** trong bảng điều khiển → lấy địa chỉ `http://192.168.x.x:8899` hiển thị ngay bên dưới (chạm để sao chép) → mở trên trình duyệt PC cùng mạng Wi-Fi để kéo thả Video/Ảnh và áp dụng tức thì lên camera ảo.
