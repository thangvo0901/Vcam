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
        private static readonly int[] CandidateLocalPorts = new int[] { 8899, 18899, 18900, 18901 };
        private const int RemotePortStart = 8899;
        private const int RemotePortEnd = 8902; // Keep probe range small to stay polite to 3uTools/usbmuxd
        private const int UsbmuxPort = 27015;

        private static int _tagCounter = 0;

        // Serializes device/port discovery so browser bursts never flood AppleMobileDeviceService (3uTools coexistence)
        private static readonly object _probeLock = new object();
        private static int _cachedDeviceId = -1;
        private static int _cachedRemotePort = RemotePortStart;
        private static long _lastFailUtcTicks = 0;
        private static string _lastFailCode = null;
        private static string _lastFailDetail = null;

        // Limit simultaneous USB tunnels to 2 so 3uTools/iTunes always have ample usbmuxd headroom
        private static readonly Semaphore _usbTunnelSlots = new Semaphore(2, 2);

        private static void Main(string[] args)
        {
            try { Console.OutputEncoding = Encoding.UTF8; } catch { }

            int localPort = 0;
            Socket listener = null;

            if (args.Length > 0)
            {
                int customPort;
                if (int.TryParse(args[0], out customPort) && customPort > 0 && customPort < 65536)
                {
                    listener = TryBindLocalPort(customPort);
                    if (listener != null) localPort = customPort;
                }
            }

            if (listener == null)
            {
                foreach (int candidate in CandidateLocalPorts)
                {
                    listener = TryBindLocalPort(candidate);
                    if (listener != null)
                    {
                        localPort = candidate;
                        break;
                    }
                }
            }

            if (listener == null)
            {
                Console.WriteLine("[LOI] Khong the mo cong cuc bo tren PC (8899 / 18899..18901 deu ban).");
                Console.WriteLine("Nhan phim bat ky de dong...");
                Console.ReadKey();
                return;
            }

            string url = string.Format("http://{0}:{1}", LocalHost, localPort);
            Console.Title = string.Format("VCAM USB Bridge - 3uTools Safe ({0})", url);

            Console.WriteLine("============================================================");
            Console.WriteLine("  VCAM USB-to-Web Bridge (Che do chay song song voi 3uTools)");
            Console.WriteLine("============================================================");
            Console.WriteLine("  Dia chi Web tren PC : " + url);
            Console.WriteLine("  Che do an toan USB  : Toi da 2 luong USB, chong spam usbmuxd");
            Console.WriteLine("  Cach dung:");
            Console.WriteLine("   1. Cam cap USB (co the mo 3uTools cung luc binh thuong)");
            Console.WriteLine("   2. Tren iPhone: mo app Camera -> cham nut VCAM -> bat Web Server");
            Console.WriteLine("   3. Mo trinh duyet PC vao " + url + " de keo tha Video/Anh");
            Console.WriteLine("  Giu cua so nay mo khi su dung. Dong cua so de dung.");
            Console.WriteLine("============================================================\n");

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

        private static Socket TryBindLocalPort(int port)
        {
            Socket s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
            try
            {
                s.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, false);
                s.Bind(new IPEndPoint(IPAddress.Parse(LocalHost), port));
                s.Listen(32);
                return s;
            }
            catch
            {
                try { s.Close(); } catch { }
                return null;
            }
        }

        private static Socket OpenUsbmuxSocket(int timeoutMs)
        {
            Socket s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
            s.NoDelay = true;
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
            Buffer.BlockCopy(BitConverter.GetBytes((uint)1), 0, packet, 4, 4);
            Buffer.BlockCopy(BitConverter.GetBytes((uint)8), 0, packet, 8, 4);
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
            return XDocument.Parse(Encoding.UTF8.GetString(body));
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
            using (Socket s = OpenUsbmuxSocket(2500))
            {
                string req =
                    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" +
                    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">" +
                    "<plist version=\"1.0\"><dict>" +
                    "<key>ClientVersionString</key><string>VCAM-USB-Bridge-2.1.1</string>" +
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
                    "<key>ClientVersionString</key><string>VCAM-USB-Bridge-2.1.1</string>" +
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

            // Fast path: reuse known device + port without locking/probing
            int cachedDev, cachedPort;
            lock (_probeLock)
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

            // Single-flight serialized discovery with 2.5s cooldown to avoid hammering AppleMobileDeviceService
            lock (_probeLock)
            {
                long nowTicks = DateTime.UtcNow.Ticks;
                if (_lastFailCode != null && (nowTicks - _lastFailUtcTicks) < TimeSpan.FromSeconds(2.5).Ticks)
                {
                    errCode = _lastFailCode;
                    errDetail = _lastFailDetail;
                    return null;
                }

                // Re-try cached once inside lock in case another thread just refreshed it
                if (_cachedDeviceId > 0)
                {
                    try
                    {
                        Socket retrySock = ConnectUsbPort(_cachedDeviceId, _cachedRemotePort, 1200);
                        _lastFailCode = null;
                        return retrySock;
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
                    _lastFailUtcTicks = DateTime.UtcNow.Ticks;
                    _lastFailCode = errCode = "usbmuxd_missing";
                    _lastFailDetail = errDetail = ex.Message;
                    return null;
                }

                if (devs.Count == 0)
                {
                    _cachedDeviceId = -1;
                    _lastFailUtcTicks = DateTime.UtcNow.Ticks;
                    _lastFailCode = errCode = "no_device";
                    _lastFailDetail = errDetail = "Không tìm thấy iPhone qua cáp USB";
                    return null;
                }

                foreach (UsbDeviceInfo dev in devs)
                {
                    for (int p = RemotePortStart; p <= RemotePortEnd; p++)
                    {
                        try
                        {
                            Socket s = ConnectUsbPort(dev.DeviceID, p, 1000);
                            _cachedDeviceId = dev.DeviceID;
                            _cachedRemotePort = p;
                            _lastFailCode = null;
                            return s;
                        }
                        catch { }
                    }
                }

                string shortSn = devs[0].SerialNumber.Length > 10 ? devs[0].SerialNumber.Substring(0, 10) + "..." : devs[0].SerialNumber;
                _lastFailUtcTicks = DateTime.UtcNow.Ticks;
                _lastFailCode = errCode = "vcam_off";
                _lastFailDetail = errDetail = string.Format("Đã nhận iPhone USB ({0}), nhưng VCAM Web Server chưa bật", shortSn);
                return null;
            }
        }

        private static string HtmlEscape(string s)
        {
            if (string.IsNullOrEmpty(s)) return "";
            return s.Replace("&", "&amp;").Replace("<", "&lt;").Replace(">", "&gt;").Replace("\"", "&quot;");
        }

        private static void SendSimpleResponse(Socket client, string statusLine, string contentType, byte[] body)
        {
            int len = body != null ? body.Length : 0;
            string header = string.Format(
                "HTTP/1.1 {0}\r\n" +
                "Content-Type: {1}\r\n" +
                "Content-Length: {2}\r\n" +
                "Cache-Control: no-store\r\n" +
                "Connection: close\r\n\r\n",
                statusLine, contentType, len);
            byte[] headerBytes = Encoding.UTF8.GetBytes(header);
            try
            {
                SendAll(client, headerBytes, 0, headerBytes.Length);
                if (len > 0) SendAll(client, body, 0, len);
            }
            catch { }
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
                    "<li>Trang này sẽ tự động tải lại mỗi 4 giây ngay khi nhận cáp.</li>";
            }
            else
            {
                title = "Đã nhận iPhone qua cáp USB — Hãy bật Web Server trong VCAM";
                steps =
                    "<li>Mở ứng dụng có camera trên iPhone (để ứng dụng ở màn hình chính).</li>" +
                    "<li>Chạm nút nổi <b>VCAM</b> → gạt bật <b>Bật máy chủ Web</b>.</li>" +
                    "<li>Chạy song song bình thường với 3uTools & không tốn 3G/4G — tự kết nối sau 4 giây!</li>";
            }

            string html =
                "<!DOCTYPE html><html lang=\"vi\"><head><meta charset=\"utf-8\">" +
                "<meta http-equiv=\"refresh\" content=\"4\">" +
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
                "<div class=\"sub\">Trạng thái: " + HtmlEscape(detail) + " • Tự kiểm tra lại mỗi 4 giây...</div>" +
                "</div></body></html>";

            SendSimpleResponse(client, "503 Service Unavailable", "text/html; charset=utf-8", Encoding.UTF8.GetBytes(html));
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
            bool slotAcquired = false;
            try
            {
                // Peek first packet from browser before opening any USB tunnel:
                // - Ignore idle speculative browser sockets that send 0 bytes
                // - Answer /favicon.ico locally without ever touching usbmuxd!
                client.ReceiveTimeout = 5000;
                byte[] initialBuf = new byte[16384];
                int initialRead = 0;
                try
                {
                    initialRead = client.Receive(initialBuf, 0, initialBuf.Length, SocketFlags.None);
                }
                catch
                {
                    return;
                }
                if (initialRead <= 0) return;
                client.ReceiveTimeout = 0;

                string peekStr = Encoding.ASCII.GetString(initialBuf, 0, Math.Min(initialRead, 128));
                if (peekStr.StartsWith("GET /favicon.ico ", StringComparison.OrdinalIgnoreCase))
                {
                    SendSimpleResponse(client, "204 No Content", "image/x-icon", null);
                    return;
                }

                // Wait politely for a USB tunnel slot so we never starve 3uTools
                slotAcquired = _usbTunnelSlots.WaitOne(8000);
                if (!slotAcquired)
                {
                    SendSimpleResponse(client, "503 Service Unavailable", "text/plain; charset=utf-8", Encoding.UTF8.GetBytes("USB busy, please retry"));
                    return;
                }

                string errCode, errDetail;
                usb = OpenVcamTunnel(out errCode, out errDetail);
                if (usb == null)
                {
                    SendFriendlyWaitingPage(client, errCode, errDetail);
                    return;
                }

                // Forward the initial HTTP bytes we already read
                SendAll(usb, initialBuf, 0, initialRead);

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
            catch { }
            finally
            {
                try { client.Close(); } catch { }
                if (usb != null)
                {
                    try { usb.Close(); } catch { }
                }
                if (slotAcquired)
                {
                    try { _usbTunnelSlots.Release(); } catch { }
                }
            }
        }
    }
}
