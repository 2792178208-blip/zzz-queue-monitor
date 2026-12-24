// Program.cs · 入口：GUI 模式 / 命令行模式（--self-test · --once · --ocr-test · --bind-test · --mock-game · --ui-snapshot）

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace ZZZQueueMonitor;

public sealed class Options
{
    public bool SelfTest, Once, BindTest, BindSave, MockGame, UiSnapshot, Minimized, TestNotify, Restarted, Help, Version;
    public string? OutFile, Window, OcrTest, MockGamePath, SnapshotDir, OcrMode, Lang, ConfigDir, LogFile, TestImage;
    public int? Interval, SimulateCount;
    public string? CaptureTest, CaptureFile, Replay;

    public static Options Parse(string[] a)
    {
        var o = new Options();
        for (int i = 0; i < a.Length; i++)
        {
            string x = a[i];
            string? Next() => i + 1 < a.Length ? a[++i] : null;
            switch (x)
            {
                case "--self-test": o.SelfTest = true; break;
                case "--once": o.Once = true; break;
                case "--bind-test": o.BindTest = true; break;
                case "--bind-save": o.BindSave = true; break;
                case "--mock-game": o.MockGame = true; o.MockGamePath = Next(); break;
                case "--ui-snapshot": o.UiSnapshot = true; o.SnapshotDir = Next(); break;
                case "--minimized": o.Minimized = true; break;
                case "--test-notify": o.TestNotify = true; break;
                case "--restarted": o.Restarted = true; break;
                case "--help" or "-h": o.Help = true; break;
                case "--version": o.Version = true; break;
                case "--out": o.OutFile = Next(); break;
                case "-w" or "--window": o.Window = Next(); break;
                case "--ocr-test": o.OcrTest = Next(); break;
                case "--capture-test": o.CaptureTest = Next(); break;
                case "--capture-file": o.CaptureFile = Next(); break;
                case "--replay": o.Replay = Next(); break;
                case "--ocr": o.OcrMode = Next(); break;
                case "--lang": o.Lang = Next(); break;
                case "--config-dir": o.ConfigDir = Next(); break;
                case "--log-file": o.LogFile = Next(); break;
                case "--test-image": o.TestImage = Next(); break;
                case "-i" or "--interval": if (int.TryParse(Next(), out int iv)) o.Interval = iv; break;
                case "--simulate-count": if (int.TryParse(Next(), out int sc)) o.SimulateCount = sc; break;
                case "--bind-save-flag": o.BindSave = true; break;
            }
        }
        return o;
    }
}

public static class Program
{
    public const string Version = "1.2.5";
    public static bool SnapshotMode;
    const string WindowTitle = "云·绝区零 排队监控";

    [DllImport("kernel32.dll")] static extern bool AttachConsole(int pid);

    [STAThread]
    public static int Main(string[] args)
    {
        var o = Options.Parse(args);
        try
        {
            if (o.ConfigDir != null) Settings.ConfigDir = o.ConfigDir;
            Settings.Load();
            if (o.Interval.HasValue) Settings.SessionInterval = o.Interval;
            if (o.OcrMode != null) Settings.Current.OcrEngine = o.OcrMode;
            L10n.Init(o.Lang ?? Settings.Current.Language);
            Log.Configure(o.LogFile);

            bool cli = o.SelfTest || o.Once || o.OcrTest != null || o.BindTest || o.MockGame || o.UiSnapshot || o.Help || o.Version || o.CaptureTest != null || o.Replay != null;
            if (cli)
            {
                try { AttachConsole(-1); } catch { }
                try { Console.OutputEncoding = new UTF8Encoding(false); } catch { }
            }

            if (o.Help) { PrintHelp(); return 0; }
            if (o.Version) { Console.WriteLine("ZZZQueueMonitor " + Version); return 0; }
            if (o.SelfTest) return SelfTest.Run(o);
            if (o.OcrTest != null) return RunOcrTest(o);
            if (o.CaptureTest != null) return RunCaptureTest(o).GetAwaiter().GetResult();
            if (o.Once) return RunOnce(o).GetAwaiter().GetResult();
            if (o.Replay != null) return RunReplay(o).GetAwaiter().GetResult();
            if (o.BindTest) return RunBindTest(o).GetAwaiter().GetResult();
            if (o.MockGame) return RunMockGame(o);
            if (o.UiSnapshot) return RunUiSnapshot(o);

            // ===== GUI 模式 =====
            if (!o.Restarted)
            {
                bool createdNew;
                using var mutex = new Mutex(true, @"Local\ZZZQueueMonitor_SingleInstance", out createdNew);
                if (!createdNew)
                {
                    Win32.FocusProcessWindow(L10n.T(WindowTitle, WindowTitle));
                    return 0;
                }
            }
            Application.SetHighDpiMode(HighDpiMode.SystemAware);
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
            Application.ThreadException += (_, e) => { Log.Write("UI 异常: " + e.Exception); };
            AppDomain.CurrentDomain.UnhandledException += (_, e) => { Log.Write("未处理异常: " + e.ExceptionObject); };

            MainForm.AppIcon = LoadAppIcon();
            var form = new MainForm(o.Minimized);
            App.IsGui = true;
            App.Ui = SynchronizationContext.Current;
            form.Shown += (_, _) =>
            {
                if (!Settings.Current.Onboarded && !Settings.Current.HasBinding && Environment.GetEnvironmentVariable("ZZZ_NO_WIZARD") != "1")
                {
                    var t = new System.Windows.Forms.Timer { Interval = 350 };
                    t.Tick += (_, _) => { t.Stop(); t.Dispose(); form.OpenBinding(); };
                    t.Start();
                }
            };
            Application.Run(form);
            return 0;
        }
        catch (Exception ex)
        {
            try { Log.Write("致命错误: " + ex); } catch { }
            try { Console.Error.WriteLine(ex); } catch { }
            return 1;
        }
    }

    static Icon LoadAppIcon()
    {
        try
        {
            var raw = System.Reflection.Assembly.GetExecutingAssembly().GetManifestResourceStream("app.ico");
            if (raw != null) using (raw) return new Icon(raw);
        }
        catch { }
        try
        {
            var ico = Icon.ExtractAssociatedIcon(Environment.ProcessPath ?? "");
            if (ico != null) return ico;
        }
        catch { }
        return SystemIcons.Application;
    }

    static void PrintHelp()
    {
        string help = L10n.T(
@"云·绝区零 排队监控（Windows 版）v" + Version + @"
直接运行 = 托盘 + 主界面：后台识别排队窗口，快到号 / 进入游戏时提醒，不抢焦点

用法: ZZZQueueMonitor.exe [选项]
  --minimized            启动时只显示托盘图标（开机自启使用）
  --once                 检查一次后退出（无界面，配合 --out 便于排查）
  --window <关键字>      本次按标题/进程名匹配窗口（默认用绑定或「绝区零」）
  --ocr-test <图片>      对图片执行 OCR + 分类并打印逐条结果
  --ocr auto|winrt|tesseract  指定 OCR 引擎（auto：系统 OCR 优先，Tesseract 兜底）
  --self-test [--out 文件] [--test-image 图片] [--test-notify]
                         运行自检（环境 / 逻辑 / OCR / 抓图 / 设置）
  --bind-test [--bind-save]    列出应用窗口并跑一遍绑定检测
  --mock-game <图片>     打开一个显示该图片的模拟游戏窗口（测试用）
  --ui-snapshot <目录>   把主界面/设置/绑定/弹窗离屏渲染为 PNG
  --config-dir <目录>    指定配置目录（测试用）
  --log-file <文件>      指定日志文件名（写到默认日志目录，或绝对路径）
  --lang zh|en           界面语言
  -i, --interval <秒>    本次运行的识别间隔（不落盘）
  --simulate-count N     仅调试：伪造排队人数
  -h, --help             帮助
", @"ZZZ Cloud Queue Monitor (Windows) v" + Version + @"
Run directly = tray icon + dashboard: watches the Cloud ZZZ queue in the background and alerts you, never steals focus

Usage: ZZZQueueMonitor.exe [options]
  --minimized            Start hidden in the tray (used by auto-start)
  --once                 Run a single check and exit (headless; combine with --out)
  --window <keyword>     Match the game window by title / process name for this run
  --ocr-test <image>     OCR an image, classify it and print the parsed items
  --ocr auto|winrt|tesseract  Force an OCR engine
  --self-test [--out file] [--test-image image] [--test-notify]
                         Run the built-in self test
  --bind-test [--bind-save]    List app windows and run the binding detection once
  --mock-game <image>    Open a fake game window showing the image (testing)
  --ui-snapshot <dir>    Render dashboard/settings/binding/alert to PNG files
  --config-dir <dir>     Use a custom config directory (testing)
  --log-file <file>      Custom log file name or absolute path
  --lang zh|en           UI language
  -i, --interval <sec>   Override the check interval for this run
  --simulate-count N     Debug: fake the queue count
  -h, --help             Help");
        Console.WriteLine(help);
    }

    // ==================================================================
    // --capture-test：诊断抓图通道（PrintWindow / CopyFromScreen 分别尝试并落盘）
    // ==================================================================
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool PrintWindow(IntPtr hWnd, IntPtr hdc, uint flags);
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr hWnd, out Win32.RECT r);
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool GetClientRect(IntPtr hWnd, out Win32.RECT r);

    static string BmpStat(Bitmap? b)
    {
        if (b == null) return "null";
        int min = 255, max = 0; long sum = 0; int n = 0;
        for (int y = 0; y < b.Height; y += Math.Max(1, b.Height / 50))
            for (int x = 0; x < b.Width; x += Math.Max(1, b.Width / 50))
            {
                var c = b.GetPixel(x, y); int lum = (c.R * 30 + c.G * 59 + c.B * 11) / 100;
                if (lum < min) min = lum; if (lum > max) max = lum; sum += lum; n++;
            }
        return $"{b.Width}x{b.Height} min={min} max={max} avg={(n > 0 ? sum / n : 0)}";
    }

    static async Task<int> RunCaptureTest(Options o)
    {
        await Task.Yield();
        string outDir = Path.GetDirectoryName(Path.GetFullPath(o.CaptureTest!)) ?? ".";
        Directory.CreateDirectory(outDir);
        var s = Settings.Current;
        var win = Win32.FindGameWindow(s, o.Window);
        if (win == null) { Console.WriteLine("no window found"); return 1; }
        Console.WriteLine("window: " + win);
        GetWindowRect(win.Handle, out var wr); GetClientRect(win.Handle, out var cr);
        Console.WriteLine($"visible={win.IsVisible} iconic={win.IsMinimized} cloaked={win.IsCloaked} onScreen={win.IsOnScreen} wr={wr.Width}x{wr.Height} cr={cr.Width}x{cr.Height}");
        int w = wr.Width, h = wr.Height;
        if (w < 10 || h < 10) { Console.WriteLine("rect too small"); return 1; }
        foreach (uint flag in new uint[] { 2, 0, 1 })
        {
            try
            {
                using var bmp = new Bitmap(w, h, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
                bool ok;
                using (var g = Graphics.FromImage(bmp))
                {
                    g.Clear(Color.Magenta);
                    IntPtr hdc = g.GetHdc();
                    try { ok = PrintWindow(win.Handle, hdc, flag); } finally { g.ReleaseHdc(hdc); }
                }
                Console.WriteLine($"PrintWindow(flag={flag}): ok={ok} {BmpStat(bmp)}");
                bmp.Save(Path.Combine(outDir, $"pw_{flag}.png"), System.Drawing.Imaging.ImageFormat.Png);
            }
            catch (Exception ex) { Console.WriteLine($"PrintWindow(flag={flag}) ex: {ex.Message}"); }
        }
        try
        {
            using var bmp = new Bitmap(w, h, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(bmp))
                g.CopyFromScreen(win.Rect.Left, win.Rect.Top, 0, 0, new Size(w, h), CopyPixelOperation.SourceCopy);
            Console.WriteLine($"CopyFromScreen(window rect): {BmpStat(bmp)}");
            bmp.Save(Path.Combine(outDir, "screen.png"), System.Drawing.Imaging.ImageFormat.Png);
        }
        catch (Exception ex) { Console.WriteLine("CopyFromScreen ex: " + ex.Message); }
        try
        {
            using var bmp = Win32.CaptureWindow(win.Handle, false, out string err);
            Console.WriteLine($"CaptureWindow: {BmpStat(bmp)} err={err}");
            if (bmp != null) bmp.Save(Path.Combine(outDir, "captured.png"), System.Drawing.Imaging.ImageFormat.Png);
        }
        catch (Exception ex) { Console.WriteLine("CaptureWindow ex: " + ex.Message); }
        var sb = new StringBuilder();
        Console.Write(sb.ToString());
        return 0;
    }

    // ==================================================================
    // --ocr-test
    // ==================================================================
    static int RunOcrTest(Options o)
    {
        var sb = new StringBuilder();
        try
        {
            string path = o.OcrTest!;
            if (!File.Exists(path)) { sb.AppendLine("image not found: " + path); WriteOut(o, sb); return 1; }
            using var bmp = new Bitmap(path);
            var ocr = OcrService.Recognize(bmp, o.OcrMode);
            var state = Parser.Classify(ocr.Text);
            int? count = state == ScreenState.Queueing ? Parser.ExtractQueueCount(ocr.Items) : null;
            string? eta = state == ScreenState.Queueing ? Parser.ExtractQueueEta(ocr.Items) : null;
            sb.AppendLine($"image: {path} ({bmp.Width}x{bmp.Height})");
            sb.AppendLine($"provider: {ocr.Provider}  ms: {ocr.Ms}  error: {ocr.Error}");
            sb.AppendLine($"state: {state} ({state.Describe()})  count: {(count.HasValue ? count.ToString() : "nil")}  eta: {eta ?? "nil"}");
            sb.AppendLine("--- items ---");
            foreach (var it in ocr.Items) sb.AppendLine($"{it.Box}  {it.Text.Replace("\n", " ")}");
            sb.AppendLine("--- raw text ---");
            sb.AppendLine(ocr.Text);
        }
        catch (Exception ex) { sb.AppendLine("ocr-test failed: " + ex); }
        Console.Write(sb.ToString());
        WriteOut(o, sb);
        return 0;
    }

    // ==================================================================
    // --once
    // ==================================================================
    static async Task<int> RunOnce(Options o)
    {
        var sb = new StringBuilder();
        var engine = new MonitorEngine
        {
            OnceMode = true,
            WindowFilterOverride = o.Window,
            SimulateCount = o.SimulateCount,
            CaptureFileOverride = o.CaptureFile,
        };
        var logs = new List<string>();
        Action<string> handler = line => logs.Add(line);
        Log.EchoToConsole = false;
        Log.Configure(o.LogFile);
        Log.LineAppended += handler;
        try
        {
            await engine.TickAsync();
        }
        catch (Exception ex) { logs.Add("tick failed: " + ex); }
        finally { Log.LineAppended -= handler; }
        sb.AppendLine($"state: {engine.LastState} ({engine.LastState.Describe()})");
        sb.AppendLine($"count: {(engine.LastCount >= 0 ? engine.LastCount.ToString() : "nil")}");
        sb.AppendLine($"eta: {engine.LastEta ?? "nil"}");
        sb.AppendLine($"provider: {engine.LastOcrProvider}");
        sb.AppendLine($"status: {engine.LastStatus.Status}");
        sb.AppendLine($"detail: {engine.LastStatus.Detail}");
        sb.AppendLine($"alert: {(App.LastAlertTitle.Length > 0 ? App.LastAlertTitle : "-")}");
        sb.AppendLine("--- logs ---");
        foreach (var l in logs) sb.AppendLine(l);
        Console.Write(sb.ToString());
        WriteOut(o, sb);
        return 0;
    }

    // ==================================================================
    // --replay：按脚本依次喂入截图，跑完整状态机（验证 排队→消失提醒 / 临近提醒 / 加速 / 中止 / 休眠）
    // 用法: --replay "a.png,b.png,c.png" [--interval 5] [--window X] [--out file]
    // ==================================================================
    static async Task<int> RunReplay(Options o)
    {
        var sb = new StringBuilder();
        var files = o.Replay!.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).ToList();
        foreach (var f in files)
            if (!File.Exists(f)) { sb.AppendLine("missing replay image: " + f); Console.Write(sb.ToString()); WriteOut(o, sb); return 1; }
        Settings.SessionInterval = o.Interval ?? 5;
        var engine = new MonitorEngine
        {
            WindowFilterOverride = o.Window,
            CaptureSequence = files,
            MaxTicks = files.Count,
            SimulateCount = o.SimulateCount,
        };
        var logs = new List<string>();
        Action<string> handler = line => logs.Add(line);
        Log.LineAppended += handler;
        engine.StatusChanged += st => { };
        engine.Start();
        await engine.WaitAsync();
        Log.LineAppended -= handler;
        sb.AppendLine("replay ticks: " + engine.Ticks);
        sb.AppendLine("alerts:");
        lock (App.AlertHistory) foreach (var a in App.AlertHistory) sb.AppendLine("  " + a);
        sb.AppendLine($"last-status: {engine.LastStatus.Status}");
        sb.AppendLine($"last-count: {(engine.LastCount >= 0 ? engine.LastCount : -1)}  last-state: {engine.LastState}");
        sb.AppendLine($"dormant: {(engine.IsDormant ? "yes" : "no")}  final-interval: {engine.EffectiveInterval()}");
        sb.AppendLine("--- logs ---");
        foreach (var l in logs) sb.AppendLine(l);
        Console.Write(sb.ToString());
        WriteOut(o, sb);
        return 0;
    }

    // ==================================================================
    // --bind-test
    // ==================================================================
    static async Task<int> RunBindTest(Options o)
    {
        await Task.Yield();
        var sb = new StringBuilder();
        var s = Settings.Current;
        var list = BindingForm.EnumerateAppWindows();
        sb.AppendLine($"app windows: {list.Count}");
        foreach (var w in list)
            sb.AppendLine($"  - 「{w.Title}」 {w.ProcessName}.exe {w.Width}x{w.Height} pid={w.Pid} game={Win32.LooksLikeGame(w.Title, w.ProcessName)}");
        GameWindowInfo? target = null;
        if (!string.IsNullOrEmpty(o.Window))
            target = list.FirstOrDefault(w => (w.Title + " " + w.ProcessName).Contains(o.Window!, StringComparison.OrdinalIgnoreCase));
        target ??= list.FirstOrDefault(w => Win32.LooksLikeGame(w.Title, w.ProcessName));
        target ??= Win32.FindGameWindow(s, o.Window);
        if (target == null)
        {
            sb.AppendLine("no candidate window");
            Console.Write(sb.ToString());
            WriteOut(o, sb);
            return 1;
        }
        sb.AppendLine($"target: 「{target.Title}」 {target.ProcessName}.exe pid={target.Pid} {target.Width}x{target.Height} exe={target.ExePath}");
        var res = BindingForm.CaptureAndDetect(target);
        sb.AppendLine($"detect: ok={res.Ok} chars={res.Chars} state={res.State} error={res.Error}");
        sb.AppendLine($"preview: {res.Preview}");
        if (res.Ok && o.BindSave)
        {
            string name = target.Title.Length > 30 ? target.Title.Substring(0, 30) : target.Title;
            if (string.IsNullOrWhiteSpace(name)) name = target.ProcessName;
            s.SaveGameBinding(name, target.ProcessName, target.ExePath);
            sb.AppendLine($"saved binding: name={name} process={target.ProcessName} path={target.ExePath}");
        }
        Console.Write(sb.ToString());
        WriteOut(o, sb);
        return res.Ok ? 0 : 1;
    }

    // ==================================================================
    // --mock-game（测试用模拟游戏窗口）
    // ==================================================================
    static int RunMockGame(Options o)
    {
        Application.SetHighDpiMode(HighDpiMode.SystemAware);
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        string? path = o.MockGamePath;
        if (string.IsNullOrEmpty(path) || !File.Exists(path))
        {
            Console.WriteLine("mock-game: image not found: " + path);
            return 1;
        }
        using var img = new Bitmap(path);
        int cw = Math.Min(img.Width, 1100), ch = (int)((long)cw * img.Height / img.Width);
        var f = new Form
        {
            Text = "云·绝区零（模拟窗口）",
            ClientSize = new Size(cw, ch),
            StartPosition = FormStartPosition.Manual,
            Location = new Point(40, 40),
            BackColor = Color.Black,
            Icon = LoadAppIcon(),
            MinimizeBox = true, MaximizeBox = false,
        };
        var pic = new PictureBox { Dock = DockStyle.Fill, Image = img, SizeMode = PictureBoxSizeMode.StretchImage };
        f.Controls.Add(pic);
        f.KeyPreview = true;
        f.KeyDown += (_, e) => { if (e.KeyCode == Keys.Escape) f.Close(); };
        var timer = new System.Windows.Forms.Timer { Interval = 120000 };
        timer.Tick += (_, _) => { timer.Stop(); f.Close(); };   // 2 分钟自动关闭，避免测试残留
        timer.Start();
        Application.Run(f);
        return 0;
    }

    // ==================================================================
    // --ui-snapshot
    // ==================================================================
    static int RunUiSnapshot(Options o)
    {
        SnapshotMode = true;
        string dir = o.SnapshotDir ?? "snapshots";
        Directory.CreateDirectory(dir);
        Application.SetHighDpiMode(HighDpiMode.SystemAware);
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        MainForm.AppIcon = LoadAppIcon();
        App.IsGui = false;

        // 主界面
        var main = new MainForm(true);
        App.Ui = SynchronizationContext.Current;
        main.StartPosition = FormStartPosition.Manual;
        main.Location = new Point(20, 20);
        main.Show();
        App.Ui = SynchronizationContext.Current;
        main.SnapshotPopulate();
        Pump();
        SaveBitmap(main, Path.Combine(dir, "main.png"));
        main.Hide();

        // 设置
        using (var sf = new SettingsForm { StartPosition = FormStartPosition.Manual, Location = new Point(20, 20) })
        {
            sf.Show();
            Pump();
            SaveBitmap(sf, Path.Combine(dir, "settings.png"));
            sf.Close();
        }
        // 绑定
        using (var bf = new BindingForm { StartPosition = FormStartPosition.Manual, Location = new Point(20, 20) })
        {
            bf.Show();
            Pump();
            Pump();
            SaveBitmap(bf, Path.Combine(dir, "binding.png"));
            bf.Close();
        }
        // 弹窗
        using (var af = new AlertForm(L10n.T("云·绝区零 快排到了 ⏳", "ZZZ Cloud · Almost your turn ⏳"),
                                      L10n.T("前方仅剩 3 位，准备进游戏吧！", "Only 3 ahead — get ready!")))
        {
            af.StartPosition = FormStartPosition.Manual;
            af.Location = new Point(20, 20);
            af.Show();
            Pump();
            SaveBitmap(af, Path.Combine(dir, "alert.png"));
            af.Close();
        }
        Console.WriteLine("snapshots written to " + Path.GetFullPath(dir));
        try { main.ExitApp(); } catch { }
        return 0;
    }

    static void Pump()
    {
        for (int i = 0; i < 10; i++) { Application.DoEvents(); Thread.Sleep(40); }
    }

    static void SaveBitmap(Form f, string path)
    {
        try { f.PerformLayout(); f.Invalidate(true); f.Update(); } catch { }
        Pump();
        using var bmp = new Bitmap(f.Width, f.Height);
        f.DrawToBitmap(bmp, new Rectangle(0, 0, f.Width, f.Height));
        // Wine 的 WM_PRINT 会漏画一部分子控件（Label / 按钮等）：对「整块空白」的子控件区域，
        // 单独 DrawToBitmap 后补画回画布；已经画好的区域保持不动（避免重复绘制产生重影/选中框）。
        using (var g = Graphics.FromImage(bmp))
        {
            g.CompositingMode = System.Drawing.Drawing2D.CompositingMode.SourceCopy;
            OverlayMissing(g, f, 0, 0, bmp);
        }
        bmp.Save(path, System.Drawing.Imaging.ImageFormat.Png);
    }

    static bool RegionHasInk(Bitmap bmp, Rectangle r)
    {
        int x0 = Math.Max(0, r.Left), y0 = Math.Max(0, r.Top);
        int x1 = Math.Min(bmp.Width, r.Right), y1 = Math.Min(bmp.Height, r.Bottom);
        if (x1 - x0 < 1 || y1 - y0 < 1) return false;
        int min = 255, max = 0;
        int stepX = Math.Max(1, (x1 - x0) / 60), stepY = Math.Max(1, (y1 - y0) / 40);
        for (int y = y0; y < y1; y += stepY)
            for (int x = x0; x < x1; x += stepX)
            {
                var c = bmp.GetPixel(x, y);
                int lum = (c.R * 30 + c.G * 59 + c.B * 11) / 100;
                if (lum < min) min = lum;
                if (lum > max) max = lum;
            }
        return max - min >= 24;
    }

    static void OverlayMissing(Graphics g, Control parent, int offsetX, int offsetY, Bitmap canvas)
    {
        for (int i = parent.Controls.Count - 1; i >= 0; i--)
        {
            Control c = parent.Controls[i];
            if (!c.Visible || c.Width <= 0 || c.Height <= 0) continue;
            int x = offsetX + c.Left, y = offsetY + c.Top;
            if (c.Controls.Count > 0)
            {
                OverlayMissing(g, c, x, y, canvas);   // 容器本身通常已由 WM_PRINT 画好，只补里面的子控件
                continue;
            }
            var rect = new Rectangle(x, y, c.Width, c.Height);
            if (RegionHasInk(canvas, rect)) continue;   // 已经画出来了 → 不重复画
            try
            {
                using var cb = new Bitmap(c.Width, c.Height);
                c.DrawToBitmap(cb, new Rectangle(0, 0, c.Width, c.Height));
                var dst = Rectangle.Intersect(rect, new Rectangle(0, 0, canvas.Width, canvas.Height));
                if (dst.Width > 0 && dst.Height > 0)
                    g.DrawImage(cb, dst, dst.X - x, dst.Y - y, dst.Width, dst.Height, GraphicsUnit.Pixel);
            }
            catch { }
        }
    }

    public static void WriteOut(Options o, StringBuilder sb)
    {
        if (string.IsNullOrEmpty(o.OutFile)) return;
        try { File.WriteAllText(o.OutFile!, sb.ToString(), new UTF8Encoding(false)); } catch { }
    }
}

// ======================================================================
// --self-test
// ======================================================================
public static class SelfTest
{
    public static int Run(Options o)
    {
        var sb = new StringBuilder();
        bool ok = true;
        void P(string s = "") { sb.AppendLine(s); Console.WriteLine(s); }
        void Check(bool pass, string label) { if (!pass) ok = false; P($"  {(pass ? "PASS" : "FAIL")} {label}"); }

        P($"=== 云·绝区零 排队监控（Windows 版 v{Program.Version}）· 自检 ===");
        P();
        P("[1/6] 系统环境");
        try
        {
            P($"  系统: {RuntimeInformation.OSDescription} · {RuntimeInformation.OSArchitecture} · 进程 {RuntimeInformation.ProcessArchitecture}");
            P($"  .NET: {RuntimeInformation.FrameworkDescription}");
            Check(Environment.Is64BitProcess, "64 位进程");
            bool wine = Win32.IsWine;
            P($"  运行环境: {(wine ? "Wine/兼容层（系统 OCR 与 PrintWindow 抓图在兼容层下不可用，自动改用内置 Tesseract；抓图不参与判定）" : "原生 Windows")}");
        }
        catch (Exception ex) { Check(false, "系统环境读取失败: " + ex.Message); }

        P();
        P("[2/6] 纯逻辑自检（与 macOS 版同源用例 + 云·绝区零 3.4 真实文案）");
        int passCount = 0, failCount = 0;
        var captured = new List<string>();
        bool logicOk = LogicTests.Run(line => { captured.Add(line); if (line.TrimStart().StartsWith("PASS")) passCount++; else if (line.TrimStart().StartsWith("FAIL")) failCount++; });
        foreach (var line in captured) if (line.TrimStart().StartsWith("FAIL")) P(line);
        Check(logicOk, $"逻辑用例 {passCount} 项通过 / {failCount} 项失败");

        P();
        P("[3/6] OCR 通道");
        try
        {
            P($"  {OcrService.Summary}");
            bool win = WinRtOcr.IsAvailable;
            bool tess = TesseractOcr.IsAvailable;
            Check(win || tess, "至少有一种 OCR 引擎可用");
            string? imgPath = o.TestImage;
            if (imgPath == null)
            {
                foreach (var cand in new[] { Path.Combine(Environment.CurrentDirectory, "tests", "queue_screen.png"), Path.Combine(AppContext.BaseDirectory, "tests", "queue_screen.png") })
                    if (File.Exists(cand)) { imgPath = cand; break; }
            }
            if (imgPath != null && File.Exists(imgPath))
            {
                using var bmp = new Bitmap(imgPath);
                var ocr = OcrService.Recognize(bmp, o.OcrMode);
                var state = Parser.Classify(ocr.Text);
                int? count = state == ScreenState.Queueing ? Parser.ExtractQueueCount(ocr.Items) : null;
                string? eta = state == ScreenState.Queueing ? Parser.ExtractQueueEta(ocr.Items) : null;
                P($"  测试图: {imgPath}（{bmp.Width}×{bmp.Height}）· 引擎 {ocr.Provider} · {ocr.Ms}ms · {ocr.Items.Count} 条");
                foreach (var line in ocr.Text.Split('\n')) if (line.Trim().Length > 0) P("    | " + line.Trim());
                Check(state == ScreenState.Queueing, $"真实排队截图识别为「排队中」（得到 {state.Describe()}）");
                Check(count == 341, $"人数解析 = 341（得到 {(count.HasValue ? count.ToString() : "nil")}）");
                Check(eta == ">90 分钟", $"等待时间解析 = >90 分钟（得到 {eta ?? "nil"}）");
            }
            else P("  ⚠️ 找不到测试图 tests/queue_screen.png（可用 --test-image 指定），跳过真实截图识别");
        }
        catch (Exception ex) { Check(false, "OCR 通道异常: " + ex.Message); }

        P();
        P("[4/6] 截图与窗口通道");
        try
        {
            var s = Settings.Current;
            var win = Win32.FindGameWindow(s, o.Window);
            if (win != null)
            {
                bool isCloudZzzPc = win.Title.Contains("绝区零") && win.ProcessName.IndexOf("Zenless", StringComparison.OrdinalIgnoreCase) >= 0;
                if (isCloudZzzPc) P("  （识别到 Windows 版云·绝区零客户端：Zenless Zone Zero Cloud.exe）");
            }
            if (win != null)
            {
                P($"  目标窗口: {win}");
                using var bmp = Win32.CaptureWindow(win.Handle, false, out string err);
                if (Win32.IsWine)
                    P($"  {(bmp != null ? "PASS" : "⚠️")} 抓图：{(bmp != null ? $"成功（{bmp.Width}×{bmp.Height}）" : "Wine/兼容层下 PrintWindow 不可用（" + err + "），属环境限制，原生 Windows 不受影响")}");
                else
                    Check(bmp != null, $"PrintWindow / 屏幕抓取成功{(bmp != null ? $"（{bmp.Width}×{bmp.Height}）" : "：" + err)}");
                P($"  可见性: onScreen={win.IsOnScreen} · 进程无响应={Win32.IsProcessHung(win.Pid)}");
            }
            else P($"  ⚠️ 当前没有运行中的游戏窗口（游戏没开就正常；绑定={s.HasBinding}）。找到绑定游戏后此项会自动检查。");

            var apps = BindingForm.EnumerateAppWindows();
            P($"  ✅ 窗口枚举正常：当前桌面有 {apps.Count} 个带窗口的应用" + (apps.Count > 0 ? "（" + string.Join("，", apps.Take(4).Select(a => a.ProcessName)) + (apps.Count > 4 ? "…" : "") + "）" : "（桌面上没有其它打开的应用，属正常）"));
        }
        catch (Exception ex) { Check(false, "窗口通道异常: " + ex.Message); }

        P();
        P("[5/6] 提醒通道");
        try
        {
            var s = Settings.Current;
            P($"  提醒方式: {s.StyleDescription} · 提示音: {(s.SoundOn ? "开" : "关")}");
            if (o.TestNotify)
            {
                Notifier.Deliver("云·绝区零 排队监控 · 自检", "看到这条提醒说明提醒通道正常 ✅");
                P("  已通过当前提醒方式发送一条测试提醒（托盘气泡 / 弹窗）");
            }
            else P("  ➖ 跳过实际发送（加 --test-notify 可发送一条测试提醒）");
            Check(true, "提醒模块加载正常");
        }
        catch (Exception ex) { Check(false, "提醒通道异常: " + ex.Message); }

        P();
        P("[6/6] 设置与联动");
        try
        {
            var s = Settings.Current;
            P($"  配置目录: {Settings.ConfigDir}");
            P($"  识别间隔: {s.IntervalEffective}s · 临近提醒: {(s.NearAlertEnabled ? $"少于 {s.NearAlertCount} 位" : "关")} · 加速: {(s.FastEnabled ? $"少于 {s.FastThreshold} 位 → {s.FastInterval}s" : "关")}");
            P($"  后台守护: {(s.GuardEnabled ? "开" : "关")} · 跟随游戏: {(s.FollowGame ? "开" : "关")} · 防休眠: {(s.KeepAwake ? "开" : "关")}");
            P($"  游戏绑定: {(s.HasBinding ? $"{s.BoundGameName}（{s.BoundGameProcess}.exe）@ {s.BoundGamePath}" : "尚未绑定")}");
            P($"  开机自启注册表项: {(Win32.IsAutoStartOn() ? "已写入" : "未写入")}");
            P($"  日志: {Log.LogFile}");
        }
        catch (Exception ex) { Check(false, "设置读取异常: " + ex.Message); }

        P();
        P(ok ? "自检结果: 通过 ✅" : "自检结果: 存在问题 ❌");
        Program.WriteOut(o, sb);
        return ok ? 0 : 2;
    }

    static bool WindowsOcrSupportedProbe()
    {
        try { return WinRtOcr.IsAvailable; } catch { return false; }
    }
}
