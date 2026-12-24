// Win32.cs · Windows 平台接口：窗口枚举 / 截图 / 进程状态 / 电源 / 自启动

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace ZZZQueueMonitor;

public sealed class GameWindowInfo
{
    public IntPtr Handle;
    public uint Pid;
    public string Title = "";
    public string ProcessName = "";
    public string ExePath = "";
    public Rectangle Rect;
    public bool IsVisible;
    public bool IsMinimized;
    public bool IsCloaked;
    public int Width => Rect.Width;
    public int Height => Rect.Height;
    public bool IsOnScreen => IsVisible && !IsMinimized && !IsCloaked && Width > 0 && Height > 0;
    public override string ToString() => $"「{Title}」 {ProcessName}.exe pid={Pid} {Width}×{Height} onScreen={IsOnScreen}";
}

public static class Win32
{
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; public int Width => Right - Left; public int Height => Bottom - Top; }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X, Y; }

    delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr hWnd, StringBuilder sb, int max);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr hWnd, StringBuilder sb, int max);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr hWnd, out RECT r);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr hWnd, ref POINT p);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] static extern IntPtr GetWindowLongPtr(IntPtr hWnd, int idx);
    [DllImport("user32.dll")] static extern bool PrintWindow(IntPtr hWnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int cmd);
    [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr hWnd);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr hwnd, int attr, out int val, int size);
    [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool SetDllDirectory(string dir);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr LoadLibrary(string path);

    const int GWL_EXSTYLE = -20;
    const int WS_EX_TOOLWINDOW = 0x00000080;
    const int WS_EX_APPWINDOW = 0x00040000;
    const int DWMWA_CLOAKED = 14;

    public const uint ES_CONTINUOUS = 0x80000000;
    public const uint ES_SYSTEM_REQUIRED = 0x00000001;
    public const uint ES_DISPLAY_REQUIRED = 0x00000002;

    // ===== 窗口信息 =====
    public static bool IsWindowCloaked(IntPtr hWnd)
    {
        try { return DwmGetWindowAttribute(hWnd, DWMWA_CLOAKED, out int cloaked, 4) == 0 && cloaked != 0; }
        catch { return false; }
    }

    public static string GetWindowTitle(IntPtr hWnd)
    {
        try
        {
            var sb = new StringBuilder(512);
            int n = GetWindowTextW(hWnd, sb, sb.Capacity);
            return n > 0 ? sb.ToString() : "";
        }
        catch { return ""; }
    }

    public static string GetWindowClass(IntPtr hWnd)
    {
        try
        {
            var sb = new StringBuilder(256);
            int n = GetClassNameW(hWnd, sb, sb.Capacity);
            return n > 0 ? sb.ToString() : "";
        }
        catch { return ""; }
    }

    static readonly Dictionary<uint, (string Name, string Path)> ProcCache = new();
    static readonly object ProcGate = new();

    public static (string Name, string Path) GetProcessInfo(uint pid)
    {
        lock (ProcGate)
        {
            if (ProcCache.TryGetValue(pid, out var cached)) return cached;
        }
        string name = "", path = "";
        try
        {
            using var p = Process.GetProcessById((int)pid);
            name = p.ProcessName;
            try { path = p.MainModule?.FileName ?? ""; } catch { path = ""; }
        }
        catch { }
        var info = (name, path);
        lock (ProcGate) { if (ProcCache.Count > 400) ProcCache.Clear(); ProcCache[pid] = info; }
        return info;
    }

    public static GameWindowInfo? DescribeWindow(IntPtr hWnd)
    {
        if (hWnd == IntPtr.Zero || !IsWindow(hWnd)) return null;
        string title = GetWindowTitle(hWnd);
        if (title.Length == 0) return null;
        GetWindowThreadProcessId(hWnd, out uint pid);
        if (pid == 0) return null;
        var (name, path) = GetProcessInfo(pid);
        if (name.Length == 0) return null;
        if (!GetWindowRect(hWnd, out RECT rect)) return null;
        long ex = GetWindowLongPtr(hWnd, GWL_EXSTYLE).ToInt64();
        bool tool = (ex & WS_EX_TOOLWINDOW) != 0 && (ex & WS_EX_APPWINDOW) == 0;
        if (tool) return null;
        return new GameWindowInfo
        {
            Handle = hWnd,
            Pid = pid,
            Title = title,
            ProcessName = name,
            ExePath = path,
            Rect = new Rectangle(rect.Left, rect.Top, rect.Width, rect.Height),
            IsVisible = IsWindowVisible(hWnd),
            IsMinimized = IsIconic(hWnd),
            IsCloaked = IsWindowCloaked(hWnd),
        };
    }

    public static List<GameWindowInfo> ListWindows(bool visibleOnly = false)
    {
        var list = new List<GameWindowInfo>();
        EnumWindows((h, _) =>
        {
            var info = DescribeWindow(h);
            if (info != null && (!visibleOnly || info.IsVisible) && info.Width >= 60 && info.Height >= 40)
                list.Add(info);
            return true;
        }, IntPtr.Zero);
        return list;
    }

    static readonly string[] GameKeywords = { "绝区零", "絕區零", "zzz", "zenless", "云·绝区零", "cloudzzz", "云游戏" };

    public static bool LooksLikeGame(string title, string processName)
    {
        string hay = (title + " " + processName).ToLowerInvariant();
        foreach (var k in GameKeywords) if (hay.Contains(k)) return true;
        return false;
    }

    static int BindingScore(GameWindowInfo w, Settings s)
    {
        int score = 0;
        string boundProc = Path.GetFileNameWithoutExtension(s.BoundGameProcess);
        if (s.HasBinding)
        {
            if (!string.IsNullOrEmpty(boundProc) && string.Equals(w.ProcessName, boundProc, StringComparison.OrdinalIgnoreCase)) score += 100;
            if (!string.IsNullOrEmpty(s.BoundGamePath) && !string.IsNullOrEmpty(w.ExePath) &&
                string.Equals(w.ExePath, s.BoundGamePath, StringComparison.OrdinalIgnoreCase)) score += 60;
        }
        if (LooksLikeGame(w.Title, w.ProcessName)) score += 20;
        return score;
    }

    /// <summary>
    /// 找「游戏窗口」：绑定优先（进程名 / 路径），其次标题或进程名含绝区零关键词；同类取面积最大的可见窗口。
    /// filterOverride 非空时按标题 / 进程名包含匹配（命令行 --window 用）。
    /// </summary>
    public static GameWindowInfo? FindGameWindow(Settings s, string? filterOverride = null)
    {
        uint selfPid = (uint)Environment.ProcessId;
        GameWindowInfo? best = null;
        int bestScore = int.MinValue;
        long bestArea = -1;
        foreach (var w in ListWindows(visibleOnly: true))
        {
            if (w.Pid == selfPid) continue;
            int score;
            if (!string.IsNullOrEmpty(filterOverride))
            {
                string hay = (w.Title + " " + w.ProcessName).ToLowerInvariant();
                if (!hay.Contains(filterOverride.ToLowerInvariant())) continue;
                score = 50;
            }
            else
            {
                score = BindingScore(w, s);
                if (score < 20) continue;
            }
            long area = (long)w.Width * w.Height;
            if (score > bestScore || (score == bestScore && area > bestArea))
            {
                best = w; bestScore = score; bestArea = area;
            }
        }
        return best;
    }

    public static bool IsWindowOnScreen(IntPtr hWnd)
    {
        if (hWnd == IntPtr.Zero || !IsWindow(hWnd)) return false;
        return IsWindowVisible(hWnd) && !IsIconic(hWnd) && !IsWindowCloaked(hWnd);
    }

    /// <summary>进程是否被绑定（用「是否响应」近似：无响应 ≈ 游戏已卡死/被系统冻结）。</summary>
    public static bool IsProcessHung(uint pid)
    {
        try
        {
            using var p = Process.GetProcessById((int)pid);
            return p.HasExited == false && !p.Responding;
        }
        catch { return false; }
    }

    public static bool IsGameProcessRunning(Settings s)
    {
        var names = new List<string>();
        if (!string.IsNullOrEmpty(s.BoundGameProcess)) names.Add(Path.GetFileNameWithoutExtension(s.BoundGameProcess));
        if (!string.IsNullOrEmpty(s.BoundGamePath)) names.Add(Path.GetFileNameWithoutExtension(s.BoundGamePath));
        if (names.Count == 0) return false;
        foreach (var n in names)
        {
            try
            {
                var ps = Process.GetProcessesByName(n);
                if (ps.Length == 0) continue;
                bool any = false;
                foreach (var p in ps)
                {
                    bool ok = true;
                    if (!string.IsNullOrEmpty(s.BoundGamePath))
                    {
                        try { ok = string.IsNullOrEmpty(p.MainModule?.FileName) || string.Equals(p.MainModule!.FileName, s.BoundGamePath, StringComparison.OrdinalIgnoreCase); }
                        catch { ok = true; }
                    }
                    if (ok) any = true;
                    p.Dispose();
                }
                if (any) return true;
            }
            catch { }
        }
        return false;
    }

    public static List<GameWindowInfo> WindowsOfProcess(uint pid)
    {
        var res = new List<GameWindowInfo>();
        EnumWindows((h, _) =>
        {
            GetWindowThreadProcessId(h, out uint p);
            if (p == pid)
            {
                var info = DescribeWindow(h);
                if (info != null) res.Add(info);
            }
            return true;
        }, IntPtr.Zero);
        return res;
    }

    public static bool FocusProcessWindow(string title)
    {
        IntPtr found = IntPtr.Zero;
        EnumWindows((h, _) =>
        {
            if (IsWindowVisible(h) && GetWindowTitle(h) == title) { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        if (found == IntPtr.Zero) return false;
        ShowWindow(found, 9);
        SetForegroundWindow(found);
        return true;
    }

    public static void SetDllSearchDir(string dir) => SetDllDirectory(dir);
    public static IntPtr LoadLibraryRaw(string path) => LoadLibrary(path);

    [DllImport("kernel32.dll")] static extern IntPtr GetModuleHandleW([MarshalAs(UnmanagedType.LPWStr)] string name);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi)] static extern IntPtr GetProcAddress(IntPtr module, string proc);

    /// <summary>是否运行在 Wine / CrossOver 兼容层下（用于区分测试环境限制与真实 Windows 行为）。</summary>
    public static bool IsWine
    {
        get
        {
            try { return GetProcAddress(GetModuleHandleW("ntdll.dll"), "wine_get_version") != IntPtr.Zero; }
            catch { return false; }
        }
    }

    // ===== 空闲休眠 =====
    public static void KeepSystemAwake(bool on)
    {
        try { SetThreadExecutionState(on ? (ES_CONTINUOUS | ES_SYSTEM_REQUIRED) : ES_CONTINUOUS); } catch { }
    }

    // ===== 开机自启（HKCU\Software\Microsoft\Windows\CurrentVersion\Run） =====
    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    const string RunName = "ZZZQueueMonitor";

    public static void SetAutoStart(bool on, string? exePath = null)
    {
        try
        {
            using var key = Microsoft.Win32.Registry.CurrentUser.CreateSubKey(RunKey);
            if (key == null) return;
            if (on)
            {
                string exe = exePath ?? Environment.ProcessPath ?? Process.GetCurrentProcess().MainModule?.FileName ?? "";
                if (exe.Length == 0) return;
                key.SetValue(RunName, $"\"{exe}\" --minimized");
            }
            else key.DeleteValue(RunName, throwOnMissingValue: false);
        }
        catch { }
    }

    public static bool IsAutoStartOn()
    {
        try
        {
            using var key = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(RunKey);
            return key?.GetValue(RunName) != null;
        }
        catch { return false; }
    }

    // ===== 截图 =====
    static bool LooksBlank(Bitmap bmp)
    {
        int min = 255, max = 0;
        int stepX = Math.Max(1, bmp.Width / 40), stepY = Math.Max(1, bmp.Height / 40);
        for (int y = 0; y < bmp.Height; y += stepY)
            for (int x = 0; x < bmp.Width; x += stepX)
            {
                var c = bmp.GetPixel(x, y);
                int lum = (c.R * 30 + c.G * 59 + c.B * 11) / 100;
                if (lum < min) min = lum;
                if (lum > max) max = lum;
            }
        return max - min < 10;
    }

    /// <summary>
    /// 抓取指定窗口：PrintWindow(PW_RENDERFULLCONTENT) 优先（被遮挡也能抓），失败/全黑则退化为屏幕抓取，
    /// 再裁剪到客户区，最后按模式缩放到 OCR 友好尺寸。
    /// </summary>
    public static Bitmap? CaptureWindow(IntPtr hWnd, bool highRes, out string error)
    {
        error = "";
        try
        {
            if (!IsWindow(hWnd)) { error = "window gone"; return null; }
            if (!GetWindowRect(hWnd, out RECT wr)) { error = "GetWindowRect failed"; return null; }
            int w = wr.Width, h = wr.Height;
            if (w < 50 || h < 50) { error = $"window too small {w}x{h}"; return null; }

            Bitmap? full = null;
            // 1) PrintWindow 支持完整内容渲染
            var attempt = new Bitmap(w, h, PixelFormat.Format32bppArgb);
            bool got = false;
            try
            {
                using (var g = Graphics.FromImage(attempt))
                {
                    IntPtr hdc = g.GetHdc();
                    try { got = PrintWindow(hWnd, hdc, 2); } finally { g.ReleaseHdc(hdc); }
                }
                if (got && !LooksBlank(attempt)) full = attempt;
            }
            catch { got = false; }
            if (full == null)
            {
                // 有些窗口 flag=2 失败，退回 flag=0
                try
                {
                    using var g = Graphics.FromImage(attempt);
                    IntPtr hdc = g.GetHdc();
                    bool ok0;
                    try { ok0 = PrintWindow(hWnd, hdc, 0); } finally { g.ReleaseHdc(hdc); }
                    if (ok0 && !LooksBlank(attempt)) full = attempt;
                }
                catch { }
            }
            if (full == null && IsWindowVisible(hWnd) && !IsIconic(hWnd))
            {
                // 2) 屏幕抓取（窗口可见时）
                try
                {
                    var rect = Rectangle.Intersect(new Rectangle(wr.Left, wr.Top, w, h), SystemInformation.VirtualScreen);
                    if (rect.Width > 20 && rect.Height > 20)
                    {
                        var scr = new Bitmap(w, h, PixelFormat.Format32bppArgb);
                        using (var g = Graphics.FromImage(scr))
                        {
                            g.CopyFromScreen(rect.Left, rect.Top, rect.Left - wr.Left, rect.Top - wr.Top, rect.Size, CopyPixelOperation.SourceCopy);
                        }
                        if (!LooksBlank(scr)) full = scr; else scr.Dispose();
                    }
                }
                catch { }
            }
            if (full == null) { attempt.Dispose(); error = "PrintWindow/screen capture failed or blank"; return null; }
            if (!ReferenceEquals(full, attempt)) attempt.Dispose();

            // 3) 裁剪到客户区（去掉标题栏与边框）
            Bitmap cropped = full;
            try
            {
                if (GetClientRect(hWnd, out RECT cr) && cr.Width > 40 && cr.Height > 40)
                {
                    var pt = new POINT { X = 0, Y = 0 };
                    if (ClientToScreen(hWnd, ref pt))
                    {
                        int ox = pt.X - wr.Left, oy = pt.Y - wr.Top;
                        if (ox >= 0 && oy >= 0 && ox + cr.Width <= full.Width && oy + cr.Height <= full.Height)
                        {
                            var rect = new Rectangle(ox, oy, cr.Width, cr.Height);
                            cropped = full.Clone(rect, full.PixelFormat);
                        }
                    }
                }
            }
            catch { cropped = full; }
            if (!ReferenceEquals(cropped, full)) full.Dispose();

            // 4) 按 OCR 友好尺寸缩放（与 macOS 版相同上限：普通 1920×1280，确认阶段 2560×1600）
            int maxW = highRes ? 2560 : 1920, maxH = highRes ? 1600 : 1280;
            double scale = Math.Min(2.0, Math.Min((double)maxW / cropped.Width, (double)maxH / cropped.Height));
            if (Math.Abs(scale - 1.0) > 0.02)
            {
                int nw = Math.Max(2, (int)Math.Round(cropped.Width * scale));
                int nh = Math.Max(2, (int)Math.Round(cropped.Height * scale));
                var resized = new Bitmap(nw, nh, PixelFormat.Format32bppArgb);
                using (var g = Graphics.FromImage(resized))
                {
                    g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
                    g.PixelOffsetMode = System.Drawing.Drawing2D.PixelOffsetMode.HighQuality;
                    g.DrawImage(cropped, 0, 0, nw, nh);
                }
                cropped.Dispose();
                cropped = resized;
            }
            return cropped;
        }
        catch (Exception ex)
        {
            error = ex.Message;
            return null;
        }
    }
}
