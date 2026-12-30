#!/usr/bin/env python3
"""
VCAM USB-to-Web Bridge (Zero External Dependencies)
Connects PC browser (http://127.0.0.1:8899) directly to VCAMWebServer on a USB-connected iPhone
via Apple's usbmuxd (included with iTunes / 3uTools / Apple Mobile Device Service on Windows,
and built-in on macOS / Linux usbmuxd).

Works even when iPhone is on 3G/4G/5G or Wi-Fi is OFF — zero mobile data used!
"""

import html
import os
import plistlib
import socket
import struct
import sys
import threading
import time
import webbrowser

LOCAL_HOST = "127.0.0.1"
LOCAL_PORT = 8899
REMOTE_PORT_START = 8899
REMOTE_PORT_END = 8908

USBMUX_WINDOWS_ADDR = ("127.0.0.1", 27015)
USBMUX_UNIX_PATH = "/var/run/usbmuxd"

_tag_lock = threading.Lock()
_tag_counter = 0

_cache_lock = threading.Lock()
_cached_device_id = None
_cached_remote_port = REMOTE_PORT_START


def next_tag() -> int:
    global _tag_counter
    with _tag_lock:
        _tag_counter += 1
        return _tag_counter


def open_usbmux_socket(timeout: float = 5.0) -> socket.socket:
    if sys.platform == "win32":
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(timeout)
        s.connect(USBMUX_WINDOWS_ADDR)
        return s
    else:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(timeout)
        s.connect(USBMUX_UNIX_PATH)
        return s


def recv_exact(sock: socket.socket, n: int) -> bytes:
    chunks = []
    remaining = n
    while remaining > 0:
        data = sock.recv(remaining)
        if not data:
            raise ConnectionError("Unexpected EOF from usbmuxd")
        chunks.append(data)
        remaining -= len(data)
    return b"".join(chunks)


def send_plist_packet(sock: socket.socket, payload: dict) -> int:
    tag = next_tag()
    body = plistlib.dumps(payload, fmt=plistlib.FMT_XML)
    header = struct.pack("<IIII", 16 + len(body), 1, 8, tag)
    sock.sendall(header + body)
    return tag


def recv_plist_packet(sock: socket.socket) -> dict:
    raw_header = recv_exact(sock, 16)
    length, _version, _msg_type, _tag = struct.unpack("<IIII", raw_header)
    body = recv_exact(sock, length - 16)
    return plistlib.loads(body)


def list_usb_devices() -> list:
    """Returns list of dicts: [{'id': int, 'serial': str}] for USB-connected iPhones."""
    s = open_usbmux_socket(timeout=3.0)
    try:
        send_plist_packet(
            s,
            {
                "MessageType": "ListDevices",
                "ClientVersionString": "VCAM-USB-Bridge-2.1",
                "ProgName": "VCAM-USB-Bridge",
                "kLibUSBMuxVersion": 3,
            },
        )
        resp = recv_plist_packet(s)
        devices = []
        for entry in resp.get("DeviceList", []):
            props = entry.get("Properties", {})
            if props.get("ConnectionType") == "USB":
                devices.append(
                    {
                        "id": entry.get("DeviceID"),
                        "serial": props.get("SerialNumber", ""),
                    }
                )
        return devices
    finally:
        s.close()


def connect_usb_port(device_id: int, remote_port: int, timeout: float = 3.0) -> socket.socket:
    """Opens a raw TCP tunnel to `remote_port` on the iPhone via usbmuxd."""
    s = open_usbmux_socket(timeout=timeout)
    try:
        send_plist_packet(
            s,
            {
                "MessageType": "Connect",
                "ClientVersionString": "VCAM-USB-Bridge-2.1",
                "ProgName": "VCAM-USB-Bridge",
                "kLibUSBMuxVersion": 3,
                "DeviceID": device_id,
                "PortNumber": socket.htons(remote_port),
            },
        )
        resp = recv_plist_packet(s)
        if resp.get("MessageType") == "Result" and resp.get("Number") == 0:
            s.settimeout(None)
            return s
        err_num = resp.get("Number", -1)
        s.close()
        raise ConnectionRefusedError(f"usbmuxd connect refused (code={err_num})")
    except Exception:
        try:
            s.close()
        except Exception:
            pass
        raise


def open_vcam_tunnel():
    """
    Finds the connected USB iPhone and connects to the active VCAMWebServer port (8899..8908).
    Returns (usb_socket, None) on success, or (None, status_reason) on failure.
    """
    global _cached_device_id, _cached_remote_port

    with _cache_lock:
        c_dev = _cached_device_id
        c_port = _cached_remote_port

    # Fast path: reuse last working device & port
    if c_dev is not None:
        try:
            return connect_usb_port(c_dev, c_port, timeout=1.5), None
        except Exception:
            pass

    # Query usbmuxd for currently connected USB iPhones
    try:
        devices = list_usb_devices()
    except Exception as exc:
        return None, ("usbmuxd_missing", str(exc))

    if not devices:
        with _cache_lock:
            _cached_device_id = None
        return None, ("no_device", "Không tìm thấy iPhone qua cáp USB")

    for dev in devices:
        dev_id = dev["id"]
        for port in range(REMOTE_PORT_START, REMOTE_PORT_END + 1):
            try:
                sock = connect_usb_port(dev_id, port, timeout=1.2)
                with _cache_lock:
                    _cached_device_id = dev_id
                    _cached_remote_port = port
                return sock, None
            except Exception:
                continue

    return None, ("vcam_off", f"Đã nhận iPhone USB ({devices[0]['serial'][:10]}...), nhưng VCAM Web Server chưa bật")


def send_friendly_waiting_page(client_sock: socket.socket, reason_code: str, detail: str) -> None:
    if reason_code == "usbmuxd_missing":
        title = "Chưa tìm thấy dịch vụ Apple USB (usbmuxd)"
        steps = (
            "<li>Đảm bảo máy đã cài <b>3uTools</b> hoặc <b>iTunes</b> (Apple Mobile Device Service đang chạy).</li>"
            "<li>Thử mở 3uTools một lần để kích hoạt dịch vụ USB rồi tải lại trang này.</li>"
        )
    elif reason_code == "no_device":
        title = "Chưa kết nối iPhone qua cáp USB"
        steps = (
            "<li>Cắm cáp Lightning/USB nối iPhone với PC và bấm <b>Tin cậy (Trust)</b> trên iPhone.</li>"
            "<li>Trang này sẽ tự động tải lại mỗi 3 giây ngay khi nhận cáp.</li>"
        )
    else:
        title = "Đã nhận iPhone qua cáp USB — Hãy bật Web Server trong VCAM"
        steps = (
            "<li>Mở ứng dụng có camera trên iPhone (để ứng dụng ở màn hình chính).</li>"
            "<li>Chạm nút nổi <b>VCAM</b> → gạt bật <b>Bật máy chủ Web (Wi-Fi LAN)</b>.</li>"
            "<li>Không cần Wi-Fi (dùng 3G/4G vẫn chạy bình thường) — trang sẽ tự kết nối sau 3 giây!</li>"
        )

    body = f"""<!DOCTYPE html><html lang="vi"><head><meta charset="utf-8">
<meta http-equiv="refresh" content="3">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>VCAM USB Bridge</title>
<style>
body{{margin:0;background:#0b0f17;color:#eef2f7;font-family:-apple-system,Segoe UI,Roboto,sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;padding:20px;}}
.card{{max-width:520px;background:#141b27;border:1px solid #243044;border-radius:16px;padding:24px 26px;}}
h1{{margin:0 0 12px;font-size:18px;color:#60a5fa;}}
ul{{margin:0 0 14px;padding-left:20px;line-height:1.7;color:#cbd5e1;font-size:14px;}}
.sub{{font-size:12px;color:#64748b;word-break:break-word;}}
</style></head><body><div class="card">
<h1>🔌 {html.escape(title)}</h1>
<ul>{steps}</ul>
<div class="sub">Trạng thái: {html.escape(detail)} • Tự kiểm tra lại mỗi 3 giây...</div>
</div></body></html>""".encode("utf-8")

    header = (
        "HTTP/1.1 503 Service Unavailable\r\n"
        "Content-Type: text/html; charset=utf-8\r\n"
        f"Content-Length: {len(body)}\r\n"
        "Cache-Control: no-store\r\n"
        "Connection: close\r\n\r\n"
    ).encode("utf-8")
    try:
        # Drain initial request bytes politely before replying
        client_sock.settimeout(0.3)
        try:
            client_sock.recv(4096)
        except Exception:
            pass
        client_sock.sendall(header + body)
    except Exception:
        pass


def pipe_sockets(src: socket.socket, dst: socket.socket) -> None:
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except Exception:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except Exception:
            pass


def handle_client(client_sock: socket.socket) -> None:
    usb_sock = None
    try:
        usb_sock, err = open_vcam_tunnel()
        if not usb_sock:
            code, msg = err
            send_friendly_waiting_page(client_sock, code, msg)
            return

        t1 = threading.Thread(target=pipe_sockets, args=(client_sock, usb_sock), daemon=True)
        t2 = threading.Thread(target=pipe_sockets, args=(usb_sock, client_sock), daemon=True)
        t1.start()
        t2.start()
        t1.join()
        t2.join()
    finally:
        try:
            client_sock.close()
        except Exception:
            pass
        if usb_sock:
            try:
                usb_sock.close()
            except Exception:
                pass


def main() -> None:
    port = LOCAL_PORT
    if len(sys.argv) > 1:
        try:
            port = int(sys.argv[1])
        except ValueError:
            pass

    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        server.bind((LOCAL_HOST, port))
    except OSError as exc:
        print(f"[LỖI] Không thể mở cổng {port} trên PC: {exc}")
        print("Có thể cửa sổ VCAM USB Bridge khác đang chạy sẵn.")
        sys.exit(1)

    server.listen(32)
    url = f"http://{LOCAL_HOST}:{port}"

    print("============================================================")
    print("  VCAM USB-to-Web Bridge (Truyền Video/Ảnh qua cáp USB)")
    print("============================================================")
    print(f"  Địa chỉ Web trên PC : {url}")
    print("  Cách dùng:")
    print("   1. Cắm cáp USB nối iPhone với PC (dùng 3G/4G thoải mái)")
    print("   2. Trên iPhone, mở app Camera -> chạm nút VCAM -> bật Web Server")
    print(f"   3. Trình duyệt PC tự mở {url} để kéo thả Video/Ảnh")
    print("  Nhấn Ctrl+C hoặc đóng cửa sổ này để dừng.")
    print("============================================================\n")

    # Quick initial USB status check
    try:
        devs = list_usb_devices()
        if devs:
            print(f"[OK] Đã phát hiện {len(devs)} iPhone qua cáp USB (Serial: {devs[0]['serial']})")
        else:
            print("[CHỜ] Chưa thấy iPhone cắm cáp USB — hãy cắm cáp và bấm Tin cậy (Trust).")
    except Exception as exc:
        print(f"[CẢNH BÁO] Chưa kết nối được usbmuxd ({exc}). Hãy đảm bảo 3uTools/iTunes đã cài.")

    # Auto-open PC default browser after a tiny delay
    threading.Timer(0.6, lambda: webbrowser.open(url)).start()

    try:
        while True:
            client_sock, _addr = server.accept()
            threading.Thread(target=handle_client, args=(client_sock,), daemon=True).start()
    except KeyboardInterrupt:
        print("\nĐã dừng VCAM USB Bridge.")
    finally:
        server.close()


if __name__ == "__main__":
    main()
