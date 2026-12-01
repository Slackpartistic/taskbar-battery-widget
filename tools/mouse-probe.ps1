# Wireless mouse probe for VXE / ATK / Compx receivers (VID 373B and 3554), version 3 (sleep test).
# It lists the HID collections of those receivers (plus the names of other vendor-defined collections),
# listens to every vendor collection of them for 150 s, and sends only two read requests of the
# ATK NearLink "BITMOUSE" protocol, to the FF05:0001 collection (report id 0x08, 64-byte reports):
#   08 7D 72 02 00 01 07 01 00 ..   (GET battery level, command 7)
#   08 85 72 02 00 01 0F 01 00 ..   (GET charging state, command 15)
# every 10 s, to see what the receiver answers while the mouse falls asleep. Nothing else is sent:
# no DPI, lighting, settings or firmware commands exist in this script.
# Close the mouse's web/desktop software and Taskbar Battery Widget before running.

$code = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

public static class MouseProbe
{
    [StructLayout(LayoutKind.Sequential)] struct SP_DEVICE_INTERFACE_DATA { public int cbSize; public Guid g; public int Flags; public IntPtr Reserved; }
    [StructLayout(LayoutKind.Sequential)] struct HIDD_ATTRIBUTES { public int Size; public ushort Vid; public ushort Pid; public ushort Ver; }
    [StructLayout(LayoutKind.Sequential)] struct HIDP_CAPS {
        public ushort Usage; public ushort UsagePage; public ushort InLen; public ushort OutLen; public ushort FeatLen;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 17)] public ushort[] Reserved;
        public ushort NLink; public ushort NInBtn; public ushort NInVal; public ushort NInIdx;
        public ushort NOutBtn; public ushort NOutVal; public ushort NOutIdx; public ushort NFeatBtn; public ushort NFeatVal; public ushort NFeatIdx; }

    [DllImport("hid.dll")] static extern void HidD_GetHidGuid(out Guid g);
    [DllImport("hid.dll")] static extern bool HidD_GetAttributes(SafeFileHandle h, ref HIDD_ATTRIBUTES a);
    [DllImport("hid.dll")] static extern bool HidD_GetPreparsedData(SafeFileHandle h, out IntPtr p);
    [DllImport("hid.dll")] static extern bool HidD_FreePreparsedData(IntPtr p);
    [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr p, ref HIDP_CAPS c);
    [DllImport("hid.dll")] static extern int HidP_GetButtonCaps(int type, byte[] caps, ref ushort len, IntPtr p);
    [DllImport("hid.dll")] static extern int HidP_GetValueCaps(int type, byte[] caps, ref ushort len, IntPtr p);
    [DllImport("hid.dll", CharSet = CharSet.Unicode)] static extern bool HidD_GetProductString(SafeFileHandle h, StringBuilder b, int len);
    [DllImport("setupapi.dll")] static extern IntPtr SetupDiGetClassDevs(ref Guid g, IntPtr e, IntPtr w, uint f);
    [DllImport("setupapi.dll")] static extern bool SetupDiEnumDeviceInterfaces(IntPtr s, IntPtr d, ref Guid g, int i, ref SP_DEVICE_INTERFACE_DATA data);
    [DllImport("setupapi.dll", CharSet = CharSet.Unicode)] static extern bool SetupDiGetDeviceInterfaceDetail(IntPtr s, ref SP_DEVICE_INTERFACE_DATA d, IntPtr detail, int size, out int req, IntPtr info);
    [DllImport("setupapi.dll")] static extern bool SetupDiDestroyDeviceInfoList(IntPtr s);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern SafeFileHandle CreateFile(string n, uint a, uint s, IntPtr sa, uint c, uint f, IntPtr t);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool WriteFile(SafeFileHandle h, byte[] b, int n, out int written, IntPtr ovl);

    class Col { public string Path; public string Tag; public int Page; public int Vid; public int InLen; public int OutLen; public SortedSet<int> OutIds = new SortedSet<int>(); }

    static readonly StringBuilder Log = new StringBuilder();
    static readonly object Lk = new object();
    static void W(string s) { lock (Lk) { Log.AppendLine(s); Console.WriteLine(s); } }
    static string Hex(byte[] b, int n) { return BitConverter.ToString(b, 0, n).Replace("-", " "); }
    static bool Ours(int vid) { return vid == 0x373B || vid == 0x3554; }

    static List<string> Paths()
    {
        List<string> r = new List<string>();
        Guid g; HidD_GetHidGuid(out g);
        IntPtr set = SetupDiGetClassDevs(ref g, IntPtr.Zero, IntPtr.Zero, 0x12);
        for (int i = 0; ; i++)
        {
            SP_DEVICE_INTERFACE_DATA d = new SP_DEVICE_INTERFACE_DATA(); d.cbSize = Marshal.SizeOf(typeof(SP_DEVICE_INTERFACE_DATA));
            if (!SetupDiEnumDeviceInterfaces(set, IntPtr.Zero, ref g, i, ref d)) break;
            int req; SetupDiGetDeviceInterfaceDetail(set, ref d, IntPtr.Zero, 0, out req, IntPtr.Zero);
            IntPtr buf = Marshal.AllocHGlobal(req);
            Marshal.WriteInt32(buf, IntPtr.Size == 8 ? 8 : 6);
            if (SetupDiGetDeviceInterfaceDetail(set, ref d, buf, req, out req, IntPtr.Zero)) r.Add(Marshal.PtrToStringUni(new IntPtr(buf.ToInt64() + 4)));
            Marshal.FreeHGlobal(buf);
        }
        SetupDiDestroyDeviceInfoList(set);
        return r;
    }

    static SortedSet<int> Ids(IntPtr p, int type, int nBtn, int nVal)
    {
        SortedSet<int> ids = new SortedSet<int>();
        if (nBtn > 0) { byte[] b = new byte[72 * nBtn]; ushort n = (ushort)nBtn; HidP_GetButtonCaps(type, b, ref n, p); for (int i = 0; i < n; i++) ids.Add(b[i * 72 + 2]); }
        if (nVal > 0) { byte[] b = new byte[72 * nVal]; ushort n = (ushort)nVal; HidP_GetValueCaps(type, b, ref n, p); for (int i = 0; i < n; i++) ids.Add(b[i * 72 + 2]); }
        return ids;
    }

    static string Fmt(SortedSet<int> ids)
    {
        List<string> s = new List<string>(); foreach (int id in ids) s.Add("0x" + id.ToString("X2"));
        return s.Count == 0 ? "-" : string.Join(",", s.ToArray());
    }

    static string Mi(string path)
    {
        string p = path.ToLowerInvariant(); int i = p.IndexOf("&mi_");
        return i < 0 ? "--" : p.Substring(i + 4, 2);
    }

    // The only two packets this probe can send: BITMOUSE GET battery (7) and GET charging (15).
    // [0]=report 0x08 [1]=sum of bytes 2.. [2]=0x72 [3]=param len 2 [4]=sequence [5]=target mouse [6]=command [7]=reply len 1
    static byte[] Packet(int cmd, int len)
    {
        if (cmd != 0x07 && cmd != 0x0F) throw new ArgumentException("not a whitelisted command");
        byte[] b = new byte[len];
        b[0] = 0x08; b[2] = 0x72; b[3] = 0x02; b[5] = 0x01; b[6] = (byte)cmd; b[7] = 0x01;
        int sum = 0; for (int i = 2; i < len; i++) sum += b[i];
        b[1] = (byte)sum;
        return b;
    }

    static string Send(Col c, int kind)
    {
        SafeFileHandle w = CreateFile(c.Path, 0x40000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (w.IsInvalid) return "open for writing failed, error " + Marshal.GetLastWin32Error();
        byte[] q = Packet(kind, c.OutLen);
        int n = 0; int err = 0;
        Task<bool> t = Task.Run(() => { bool ok = WriteFile(w, q, q.Length, out n, IntPtr.Zero); if (!ok) err = Marshal.GetLastWin32Error(); return ok; });
        string r = !t.Wait(2000) ? "write timed out" : (t.Result ? "sent " + Hex(q, q.Length) : "write failed, error " + err);
        w.Dispose();
        return r;
    }

    public static int ListenSeconds = 150;
    static readonly int[] QueryAt = { 3, 13, 23, 33, 43, 53, 63, 73, 83, 93, 103, 113, 123, 133, 143 };

    static void Listen(Col c, DateTime start, DateTime end)
    {
        SafeFileHandle h = CreateFile(c.Path, 0x80000000, 3, IntPtr.Zero, 3, 0x40000000, IntPtr.Zero);
        if (h.IsInvalid) { W("  [" + c.Tag + "] open for reading failed, error " + Marshal.GetLastWin32Error()); return; }
        int count = 0;
        using (FileStream fs = new FileStream(h, FileAccess.Read, c.InLen, true))
        {
            byte[] buf = new byte[c.InLen];
            while (DateTime.UtcNow < end)
            {
                try
                {
                    Task<int> t = fs.ReadAsync(buf, 0, buf.Length);
                    int ms = (int)Math.Max(1, (end - DateTime.UtcNow).TotalMilliseconds);
                    if (!t.Wait(ms)) break;
                    count++;
                    if (count <= 200) W(string.Format("    +{0:0.0}s [{1}] {2}", (DateTime.UtcNow - start).TotalSeconds, c.Tag, Hex(buf, t.Result)));
                }
                catch (Exception ex) { W("  [" + c.Tag + "] read error: " + ex.GetBaseException().Message); break; }
            }
        }
        W("  [" + c.Tag + "] heard " + count + " reports");
    }

    public static string Run()
    {
        List<Col> listen = new List<Col>();
        int k = 0;
        W("== HID collections ==");
        foreach (string path in Paths())
        {
            SafeFileHandle q = CreateFile(path, 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
            if (q.IsInvalid) continue;
            HIDD_ATTRIBUTES a = new HIDD_ATTRIBUTES(); a.Size = Marshal.SizeOf(typeof(HIDD_ATTRIBUTES)); HidD_GetAttributes(q, ref a);
            IntPtr p; HIDP_CAPS c = new HIDP_CAPS();
            SortedSet<int> inIds = new SortedSet<int>(), outIds = new SortedSet<int>(), featIds = new SortedSet<int>();
            if (HidD_GetPreparsedData(q, out p))
            {
                HidP_GetCaps(p, ref c);
                inIds = Ids(p, 0, c.NInBtn, c.NInVal); outIds = Ids(p, 1, c.NOutBtn, c.NOutVal); featIds = Ids(p, 2, c.NFeatBtn, c.NFeatVal);
                HidD_FreePreparsedData(p);
            }
            StringBuilder name = new StringBuilder(128); HidD_GetProductString(q, name, 256);
            q.Dispose();
            bool vendor = c.UsagePage >= 0xFF00;
            if (!Ours(a.Vid) && !vendor) continue;
            string tag = "c" + (++k);
            W(string.Format("{0} {1:X4}:{2:X4} mi_{3} page {4:X4} usage {5:X4} in {6} out {7} feat {8} ids in={9} out={10} feat={11} \"{12}\"",
                tag, a.Vid, a.Pid, Mi(path), c.UsagePage, c.Usage, c.InLen, c.OutLen, c.FeatLen, Fmt(inIds), Fmt(outIds), Fmt(featIds), name));
            if (Ours(a.Vid) && vendor && c.InLen > 0)
            {
                Col col = new Col(); col.Path = path; col.Tag = tag; col.InLen = c.InLen; col.OutLen = c.OutLen; col.OutIds = outIds; col.Page = c.UsagePage; col.Vid = a.Vid;
                listen.Add(col);
            }
        }
        if (listen.Count == 0) { W("No vendor collection of a 373B/3554 receiver found. Is the dongle plugged in?"); return Log.ToString(); }

        Console.WriteLine();
        Console.WriteLine("LISTENING " + ListenSeconds + "s on " + listen.Count + " collection(s). Do NOT touch the mouse or keyboard until it finishes (about 2.5 minutes).");
        Console.WriteLine("Around the middle, plug the mouse's charging cable in, wait 5 s, unplug it.");
        W("== listening ==");
        DateTime start = DateTime.UtcNow, end = start.AddSeconds(ListenSeconds);
        List<Thread> threads = new List<Thread>();
        foreach (Col col in listen) { Col cc = col; Thread th = new Thread(() => Listen(cc, start, end)); th.IsBackground = true; th.Start(); threads.Add(th); }
        foreach (int at in QueryAt)
        {
            DateTime when = start.AddSeconds(at);
            while (DateTime.UtcNow < when) Thread.Sleep(50);
            foreach (Col col in listen)
            {
                if (col.Vid == 0x373B && col.Page == 0xFF05 && col.OutIds.Contains(0x08) && col.OutLen >= 64)
                {
                    W(string.Format("    +{0:0.0}s [{1}] GET battery: {2}", (DateTime.UtcNow - start).TotalSeconds, col.Tag, Send(col, 0x07)));
                    Thread.Sleep(800);
                    W(string.Format("    +{0:0.0}s [{1}] GET charging: {2}", (DateTime.UtcNow - start).TotalSeconds, col.Tag, Send(col, 0x0F)));
                }
            }
        }
        foreach (Thread th in threads) th.Join(TimeSpan.FromSeconds(ListenSeconds + 5));
        return Log.ToString();
    }
}
'@

Add-Type -TypeDefinition $code
Write-Host "Mouse probe. It only sends two read requests (battery level and charging). Sleep test: after you press Enter below, leave the mouse and keyboard alone until it finishes." -ForegroundColor Cyan
Read-Host "Press Enter, then take your hands off the mouse and keyboard" | Out-Null
$out = [MouseProbe]::Run()
$file = Join-Path ([Environment]::GetFolderPath('Desktop')) 'mouse-probe.txt'
$out | Set-Content -Path $file -Encoding UTF8
Write-Host ""
Write-Host "Saved $file - send it back in the thread." -ForegroundColor Green
Read-Host "Press Enter to close" | Out-Null
