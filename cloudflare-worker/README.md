# VCAM Cloud Relay (Cloudflare Workers + R2)

Server trung gian siêu nhẹ miễn phí trên **Cloudflare Workers + R2** (10 GB lưu trữ miễn phí, băng thông tải ra miễn phí không giới hạn, không ngủ đông, tốc độ cực nhanh tại Việt Nam).

## Hướng dẫn Deploy miễn phí trong 2 phút

### Bước 1: Tạo tài khoản Cloudflare & bật R2 Free Tier
1. Đăng nhập https://dash.cloudflare.com → vào mục **R2 Object Storage** → bấm bật gói **Free (0đ / 10 GB mỗi tháng)**.

### Bước 2: Deploy từ máy tính (đã có Node.js)
Mở PowerShell ngay trong thư mục `c:\AI\ANTI\Vcam\cloudflare-worker`:

```powershell
npx wrangler login
npx wrangler r2 bucket create vcam-media
npx wrangler deploy
```

Sau khi chạy xong, terminal sẽ in ra link server Online của bạn, ví dụ:
`https://vcam-cloud-relay.<ten-cua-ban>.workers.dev`

### Bước 3: Sử dụng cho từng khách hàng
1. **Trên iPhone khách**: Mở bảng điều khiển **VCAM** → ở mục **Nguồn phát ảo** chọn tab **`Online`** *(mặc định)*:
   - Nhập **URL Server Cloudflare** (`https://vcam-cloud-relay.<ten-cua-ban>.workers.dev`).
   - Nhập **Mã máy (Device ID)** riêng cho từng khách (ví dụ `khach1`, `khach2`, `khach3`).
2. **Trên trình duyệt PC của khách (không cần cài `.exe`, không cần Python, không đụng 3uTools)**:
   - Mở link `https://vcam-cloud-relay.<ten-cua-ban>.workers.dev`.
   - Gõ đúng **Mã máy** (ví dụ `khach1`) → bấm **Kết nối** → kéo thả Video hoặc Ảnh vào là iPhone tự tải qua 3G/4G/Wi-Fi và fake camera trong 2–3 giây!
