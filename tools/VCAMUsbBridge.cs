using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Xml.Linq;

namespace VCAMUsbBridge
{
    internal class UsbDeviceInfo
    {
        public int DeviceID;
        public string SerialNumber;
    }

    internal static class Program
    {
        private const string LocalHost = "127.0.0.1";
        private const int DefaultLocalPort = 8899;
        private const int RemotePortStart = 8899;
        private const int RemotePortEnd = 8908;
        private const int UsbmuxPort = 27015;

        private static int _tagCounter = 0;
        private static readonly object _cacheLock = new object();
        private static int _cachedDeviceId = -1;
        private static int _cachedRemotePort = RemotePortStart;

        private static void Main(string[] args)
        {
            try
            {
                Console.OutputEncoding = Encoding.UTF8;
            }
            catch { }

            int localPort = DefaultLocalPort;
            if (args.Length > 0)
            {
                int parsed;
                if (int.TryParse(args[0], out parsed) && parsed > 0 && parsed < 65536)
                {
                    localPort = parsed;
                }
            }

            Console.Title = string.Format("VCAM USB-to-Web Bridge (http://{0}:{1})", LocalHost, localPort);

            Socket listener = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
            try
            {
                listener.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                listener.Bind(new IPEndPoint(IPAddress.Parse(LocalHost), localPort));
                listener.Listen(32);
            }
            catch (Exception ex)
            {
                Console.WriteLine(string.Format("[LOI] Khong the mo cong {0} tren PC: {1}", localPort, ex.Message));
                Console.WriteLine("Co the mot cua so VCAM_USB_Bridge khac dang chay san.");
                Console.WriteLine("Nhan phim bat ky de dong...");
                Console.ReadKey();
                return;
            }

            string url = string.Format("http://{0}:{1}", LocalHost, localPort);
            Console.WriteLine("============================================================");
            Console.WriteLine("  VCAM USB-to-Web Bridge (Truyen Video/Anh qua cap USB)");
            Console.WriteLine("============================================================");
            Console.WriteLine("  Dia chi Web tren PC : " + url);
            Console.WriteLine("  Cach dung:");
            Console.WriteLine("   1. Cam cap USB noi iPhone voi PC (dung 3G/4G thoai mai)");
            Console.WriteLine("   2. Tren iPhone, mo app Camera -> cham nut VCAM -> bat Web Server");
            Console.WriteLine("   3. Trinh duyet PC tu mo " + url + " de keo tha Video/Anh");
            Console.WriteLine("  Giu cua so nay mo khi su dung. Dong cua so de dung.");
            Console.WriteLine("============================================================\n");

            try
            {
                List<UsbDeviceInfo> devs = ListUsbDevices();
                if (devs.Count > 0)
                {
                    Console.WriteLine(string.Format("[OK] Da phat hien {0} iPhone qua cap USB (Serial: {1})", devs.Count, devs[0].SerialNumber));
                }
                else
                {
                    Console.WriteLine("[CHO] Chua thay iPhone cam cap USB - hay cam cap va bam Tin cay (Trust).");
                }
            }
            catch (Exception ex)
            {
                Console.WriteLine("[CANH BAO] Chua ket noi duoc Apple USB Service (usbmuxd): " + ex.Message);
                Console.WriteLine("           Hay dam bao may da cai 3uTools hoac iTunes.");
            }

            // Open default browser cleanly on background thread
            ThreadPool.QueueUserWorkItem(delegate
            {
                Thread.Sleep(500);
                try
                {
                    Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
                }
                catch { }
            });

            while (true)
            {
                try
                {
                    Socket client = listener.Accept();
                    Thread worker = new Thread(delegate() { HandleClient(client); });
                    worker.IsBackground = true;
                    worker.Start();
                }
                catch
                {
                    break;
                }
            }
        }

        private static Socket OpenUsbmuxSocket(int timeoutMs)
        {
            Socket s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
            s.ReceiveTimeout = timeoutMs;
            s.SendTimeout = timeoutMs;
            IAsyncResult ar = s.BeginConnect(IPAddress.Loopback, UsbmuxPort, null, null);
            if (!ar.AsyncWaitHandle.WaitOne(timeoutMs, true))
            {
                try { s.Close(); } catch { }
                throw new SocketException((int)SocketError.TimedOut);
            }
            s.EndConnect(ar);
            return s;
        }

        private static void SendAll(Socket s, byte[] data, int offset, int length)
        {
            int sent = 0;
            while (sent < length)
            {
                int n = s.Send(data, offset + sent, length - sent, SocketFlags.None);
                if (n <= 0) throw new IOException("Socket closed while sending");
                sent += n;
            }
        }

        private static byte[] RecvExact(Socket s, int count)
        {
            byte[] buf = new byte[count];
            int read = 0;
            while (read < count)
            {
                int n = s.Receive(buf, read, count - read, SocketFlags.None);
                if (n <= 0) throw new IOException("Unexpected EOF from usbmuxd");
                read += n;
            }
            return buf;
        }

        private static void SendPlistPacket(Socket s, string plistXml)
        {
            byte[] body = Encoding.UTF8.GetBytes(plistXml);
            uint totalLen = (uint)(16 + body.Length);
            uint tag = (uint)Interlocked.Increment(ref _tagCounter);

            byte[] packet = new byte[totalLen];
            Buffer.BlockCopy(BitConverter.GetBytes(totalLen), 0, packet, 0, 4);
            Buffer.BlockCopy(BitConverter.GetBytes((uint)1), 0, packet, 4, 4); // version = 1 (plist)
            Buffer.BlockCopy(BitConverter.GetBytes((uint)8), 0, packet, 8, 4); // msgType = 8 (plist)
            Buffer.BlockCopy(BitConverter.GetBytes(tag), 0, packet, 12, 4);
            Buffer.BlockCopy(body, 0, packet, 16, body.Length);

            SendAll(s, packet, 0, packet.Length);
        }

        private static XDocument RecvPlistPacket(Socket s)
        {
            byte[] hdr = RecvExact(s, 16);
            uint totalLen = BitConverter.ToUInt32(hdr, 0);
            if (totalLen < 16 || totalLen > 4 * 1024 * 1024)
            {
                throw new IOException("Invalid usbmuxd packet length");
            }
            byte[] body = RecvExact(s, (int)(totalLen - 16));
            string xml = Encoding.UTF8.GetString(body);
            return XDocument.Parse(xml);
        }

        private static Dictionary<string, XElement> ParsePlistDict(XElement dictElem)
        {
            Dictionary<string, XElement> map = new Dictionary<string, XElement>(StringComparer.Ordinal);
            if (dictElem == null) return map;

            string currentKey = null;
            foreach (XElement child in dictElem.Elements())
            {
                if (child.Name.LocalName == "key")
                {
                    currentKey = child.Value;
                }
                else if (currentKey != null)
                {
                    map[currentKey] = child;
                    currentKey = null;
                }
            }
            return map;
        }

        private static List<UsbDeviceInfo> ListUsbDevices()
        {
            List<UsbDeviceInfo> result = new List<UsbDeviceInfo>();
            using (Socket s = OpenUsbmuxSocket(3000))
            {
                string req =
                    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" +
                    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">" +
                    "<plist version=\"1.0\"><dict>" +
                    "<key>ClientVersionString</key><string>VCAM-USB-Bridge-2.1</string>" +
                    "<key>MessageType</key><string>ListDevices</string>" +
                    "<key>ProgName</key><string>VCAM-USB-Bridge</string>" +
                    "<key>kLibUSBMuxVersion</key><integer>3</integer>" +
                    "</dict></plist>";

                SendPlistPacket(s, req);
                XDocument doc = RecvPlistPacket(s);

                XElement rootDict = doc.Root != null ? doc.Root.Element("dict") : null;
                Dictionary<string, XElement> rootMap = ParsePlistDict(rootDict);
                XElement devArray;
                if (rootMap.TryGetValue("DeviceList", out devArray) && devArray != null)
                {
                    foreach (XElement devDict in devArray.Elements("dict"))
                    {
                        Dictionary<string, XElement> dMap = ParsePlistDict(devDict);
                        XElement propsElem;
                        if (!dMap.TryGetValue("Properties", out propsElem)) continue;
                        Dictionary<string, XElement> pMap = ParsePlistDict(propsElem);

                        XElement connType;
                        if (!pMap.TryGetValue("ConnectionType", out connType) || connType.Value != "USB") continue;

                        XElement idElem;
                        int devId = 0;
                        if (dMap.TryGetValue("DeviceID", out idElem))
                        {
                            int.TryParse(idElem.Value, out devId);
                        }
                        XElement serialElem;
                        string serial = pMap.TryGetValue("SerialNumber", out serialElem) ? serialElem.Value : "";
                        if (devId > 0)
                        {
                            result.Add(new UsbDeviceInfo { DeviceID = devId, SerialNumber = serial });
                        }
                    }
                }
            }
            return result;
        }

        private static Socket ConnectUsbPort(int deviceId, int remotePort, int timeoutMs)
        {
            Socket s = OpenUsbmuxSocket(timeoutMs);
            try
            {
                ushort netPort = (ushort)IPAddress.HostToNetworkOrder((short)remotePort);
                string req = string.Format(
                    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" +
                    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">" +
                    "<plist version=\"1.0\"><dict>" +
                    "<key>ClientVersionString</key><string>VCAM-USB-Bridge-2.1</string>" +
                    "<key>DeviceID</key><integer>{0}</integer>" +
                    "<key>MessageType</key><string>Connect</string>" +
                    "<key>PortNumber</key><integer>{1}</integer>" +
                    "<key>ProgName</key><string>VCAM-USB-Bridge</string>" +
                    "<key>kLibUSBMuxVersion</key><integer>3</integer>" +
                    "</dict></plist>",
                    deviceId, netPort);

                SendPlistPacket(s, req);
                XDocument doc = RecvPlistPacket(s);

                XElement rootDict = doc.Root != null ? doc.Root.Element("dict") : null;
                Dictionary<string, XElement> map = ParsePlistDict(rootDict);
                XElement msgType, numElem;
                if (map.TryGetValue("MessageType", out msgType) && msgType.Value == "Result" &&
                    map.TryGetValue("Number", out numElem) && numElem.Value == "0")
                {
                    s.ReceiveTimeout = 0;
                    s.SendTimeout = 0;
                    return s;
                }
                s.Close();
                throw new SocketException((int)SocketError.ConnectionRefused);
            }
            catch
            {
                try { s.Close(); } catch { }
                throw;
            }
        }

        private static Socket OpenVcamTunnel(out string errCode, out string errDetail)
        {
            errCode = null;
            errDetail = null;

            int cachedDev, cachedPort;
            lock (_cacheLock)
            {
                cachedDev = _cachedDeviceId;
                cachedPort = _cachedRemotePort;
            }

            if (cachedDev > 0)
            {
                try
                {
                    return ConnectUsbPort(cachedDev, cachedPort, 1500);
                }
                catch { }
            }

            List<UsbDeviceInfo> devs;
            try
            {
                devs = ListUsbDevices();
            }
            catch (Exception ex)
            {
                errCode = "usbmuxd_missing";
                errDetail = ex.Message;
                return null;
            }

            if (devs.Count == 0)
            {
                lock (_cacheLock) { _cachedDeviceId = -1; }
                errCode = "no_device";
                errDetail = "Không tìm thấy iPhone qua cáp USB";
                return null;
            }

            foreach (UsbDeviceInfo dev in devs)
            {
                for (int p = RemotePortStart; p <= RemotePortEnd; p++)
                {
                    try
                    {
                        Socket s = ConnectUsbPort(dev.DeviceID, p, 1200);
                        lock (_cacheLock)
                        {
                            _cachedDeviceId = dev.DeviceID;
                            _cachedRemotePort = p;
                        }
                        return s;
                    }
                    catch { }
                }
            }

            string shortSn = devs[0].SerialNumber.Length > 10 ? devs[0].SerialNumber.Substring(0, 10) + "..." : devs[0].SerialNumber;
            errCode = "vcam_off";
            errDetail = string.Format("Đã nhận iPhone USB ({0}), nhưng VCAM Web Server chưa bật", shortSn);
            return null;
        }

        private static string HtmlEscape(string s)
        {
            if (string.IsNullOrEmpty(s)) return "";
            return s.Replace("&", "&amp;").Replace("<", "&lt;").Replace(">", "&gt;").Replace("\"", "&quot;");
        }

        private static void SendFriendlyWaitingPage(Socket client, string code, string detail)
        {
            string title;
            string steps;
            if (code == "usbmuxd_missing")
            {
                title = "Chưa tìm thấy dịch vụ Apple USB (usbmuxd)";
                steps =
                    "<li>Đảm bảo máy tính đã cài <b>3uTools</b> hoặc <b>iTunes</b> (Apple Mobile Device Service đang chạy).</li>" +
                    "<li>Thử mở 3uTools một lần để kích hoạt dịch vụ USB rồi tải lại trang này.</li>";
            }
            else if (code == "no_device")
            {
                title = "Chưa kết nối iPhone qua cáp USB";
                steps =
                    "<li>Cắm cáp Lightning/USB nối iPhone với PC và bấm <b>Tin cậy (Trust)</b> trên iPhone.</li>" +
                    "<li>Trang này sẽ tự động tải lại mỗi 3 giây ngay khi nhận cáp.</li>";
            }
            else
            {
                title = "Đã nhận iPhone qua cáp USB — Hãy bật Web Server trong VCAM";
                steps =
                    "<li>Mở ứng dụng có camera trên iPhone (để ứng dụng ở màn hình chính).</li>" +
                    "<li>Chạm nút nổi <b>VCAM</b> → gạt bật <b>Bật máy chủ Web</b>.</li>" +
                    "<li>Không cần Wi-Fi (dùng 3G/4G vẫn chạy bình thường) — trang sẽ tự kết nối sau 3 giây!</li>";
            }

            string html =
                "<!DOCTYPE html><html lang=\"vi\"><head><meta charset=\"utf-8\">" +
                "<meta http-equiv=\"refresh\" content=\"3\">" +
                "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" +
                "<title>VCAM USB Bridge</title>" +
                "<style>" +
                "body{margin:0;background:#0b0f17;color:#eef2f7;font-family:-apple-system,Segoe UI,Roboto,sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;padding:20px;}" +
                ".card{max-width:520px;background:#141b27;border:1px solid #243044;border-radius:16px;padding:24px 26px;}" +
                "h1{margin:0 0 12px;font-size:18px;color:#60a5fa;}" +
                "ul{margin:0 0 14px;padding-left:20px;line-height:1.7;color:#cbd5e1;font-size:14px;}" +
                ".sub{font-size:12px;color:#64748b;word-break:break-word;}" +
                "</style></head><body><div class=\"card\">" +
                "<h1>" + HtmlEscape(title) + "</h1>" +
                "<ul>" + steps + "</ul>" +
                "<div class=\"sub\">Trạng thái: " + HtmlEscape(detail) + " • Tự kiểm tra lại mỗi 3 giây...</div>" +
                "</div></body></html>";

            byte[] body = Encoding.UTF8.GetBytes(html);
            string header = string.Format(
                "HTTP/1.1 503 Service Unavailable\r\n" +
                "Content-Type: text/html; charset=utf-8\r\n" +
                "Content-Length: {0}\r\n" +
                "Cache-Control: no-store\r\n" +
                "Connection: close\r\n\r\n",
                body.Length);
            byte[] headerBytes = Encoding.UTF8.GetBytes(header);

            try
            {
                client.ReceiveTimeout = 300;
                try
                {
                    byte[] drain = new byte[4096];
                    client.Receive(drain);
                }
                catch { }
                SendAll(client, headerBytes, 0, headerBytes.Length);
                SendAll(client, body, 0, body.Length);
            }
            catch { }
        }

        private static void PipeSockets(Socket src, Socket dst)
        {
            byte[] buf = new byte[65536];
            try
            {
                while (true)
                {
                    int n = src.Receive(buf, 0, buf.Length, SocketFlags.None);
                    if (n <= 0) break;
                    SendAll(dst, buf, 0, n);
                }
            }
            catch { }
            finally
            {
                try { dst.Shutdown(SocketShutdown.Send); } catch { }
            }
        }

        private static void HandleClient(Socket client)
        {
            Socket usb = null;
            try
            {
                string errCode, errDetail;
                usb = OpenVcamTunnel(out errCode, out errDetail);
                if (usb == null)
                {
                    SendFriendlyWaitingPage(client, errCode, errDetail);
                    return;
                }

                Socket cRef = client;
                Socket uRef = usb;
                Thread t1 = new Thread(delegate() { PipeSockets(cRef, uRef); });
                Thread t2 = new Thread(delegate() { PipeSockets(uRef, cRef); });
                t1.IsBackground = true;
                t2.IsBackground = true;
                t1.Start();
                t2.Start();
                t1.Join();
                t2.Join();
            }
            finally
            {
                try { client.Close(); } catch { }
                if (usb != null)
                {
                    try { usb.Close(); } catch { }
                }
            }
        }
    }
}
