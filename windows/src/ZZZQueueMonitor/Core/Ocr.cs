// Ocr.cs · OCR 双引擎：Windows 系统 OCR（WinRT，首选）+ 内置 Tesseract（兜底 / 无中文语言包 / Wine 环境）

using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace ZZZQueueMonitor;

public sealed class OcrOutcome
{
    public string Text = "";
    public List<OcrItem> Items = new();
    public string Provider = "none";
    public string Error = "";
    public long Ms;
    /// <summary>高置信度（conf ≥ 65）的文字字符数：用于判断本次二值化是否读到了东西，以及双通道择优。</summary>
    public int GoodChars;
}

// ======================================================================
// Windows 系统 OCR（Windows.Media.Ocr）
// ======================================================================
public static class WinRtOcr
{
    public static volatile bool KnownUnavailable;
    static readonly object Gate = new();
    static object? engine;          // Windows.Media.Ocr.OcrEngine（object 保存，避免初始化失败影响类型加载）
    static int state;               // 0 未初始化 1 可用 2 不可用

    static bool Init()
    {
        if (state == 1) return true;
        if (state == 2) return false;
        lock (Gate)
        {
            if (state != 0) return state == 1;
            try
            {
                var available = Windows.Media.Ocr.OcrEngine.AvailableRecognizerLanguages;
                Windows.Globalization.Language? pick = null;
                foreach (var l in available)
                {
                    if (l.LanguageTag.StartsWith("zh", StringComparison.OrdinalIgnoreCase)) { pick = l; break; }
                }
                Windows.Media.Ocr.OcrEngine? eng = null;
                if (pick != null) eng = Windows.Media.Ocr.OcrEngine.TryCreateFromLanguage(pick);
                if (eng == null)
                {
                    foreach (var tag in new[] { "zh-Hans-CN", "zh-Hans", "zh-CN" })
                    {
                        try
                        {
                            eng = Windows.Media.Ocr.OcrEngine.TryCreateFromLanguage(new Windows.Globalization.Language(tag));
                            if (eng != null) break;
                        }
                        catch { }
                    }
                }
                if (eng == null) eng = Windows.Media.Ocr.OcrEngine.TryCreateFromUserProfileLanguages();
                if (eng == null) { state = 2; KnownUnavailable = true; return false; }
                engine = eng;
                state = 1;
                return true;
            }
            catch
            {
                state = 2;
                KnownUnavailable = true;
                return false;
            }
        }
    }

    public static bool IsAvailable
    {
        get { try { return Init(); } catch { return false; } }
    }

    static Bitmap Prepare(Bitmap src, out double scale)
    {
        double maxDim = 2600;
        try { maxDim = Windows.Media.Ocr.OcrEngine.MaxImageDimension; } catch { }
        if (maxDim < 600) maxDim = 2600;
        int w = src.Width, h = src.Height;
        double s = 1.0;
        if (Math.Max(w, h) > maxDim) s = maxDim / Math.Max(w, h);
        else if (w < 1500) s = Math.Min(1.6, 1800.0 / w);
        scale = s;
        if (Math.Abs(s - 1.0) < 0.02) return Clone32(src);
        int nw = Math.Max(2, (int)Math.Round(w * s)), nh = Math.Max(2, (int)Math.Round(h * s));
        var dst = new Bitmap(nw, nh, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(dst))
        {
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.DrawImage(src, 0, 0, nw, nh);
        }
        return dst;
    }

    static Bitmap Clone32(Bitmap src)
    {
        if (src.PixelFormat == PixelFormat.Format32bppArgb) return new Bitmap(src);
        var dst = new Bitmap(src.Width, src.Height, PixelFormat.Format32bppArgb);
        using var g = Graphics.FromImage(dst);
        g.DrawImage(src, 0, 0, src.Width, src.Height);
        return dst;
    }

    public static OcrOutcome Recognize(Bitmap src)
    {
        var sw = System.Diagnostics.Stopwatch.StartNew();
        var outcome = new OcrOutcome { Provider = "winrt" };
        if (!Init() || engine == null) { outcome.Error = "winrt unavailable"; return outcome; }

        using var work = Prepare(src, out _);
        byte[] png;
        using (var ms = new MemoryStream())
        {
            work.Save(ms, ImageFormat.Png);
            png = ms.ToArray();
        }

        var ras = new Windows.Storage.Streams.InMemoryRandomAccessStream();
        try
        {
            using (var outStream = ras.GetOutputStreamAt(0))
            using (var dw = new Windows.Storage.Streams.DataWriter(outStream))
            {
                dw.WriteBytes(png);
                dw.StoreAsync().AsTask().GetAwaiter().GetResult();
                dw.FlushAsync().AsTask().GetAwaiter().GetResult();
                dw.DetachStream();
            }
            var decoder = Windows.Graphics.Imaging.BitmapDecoder.CreateAsync(ras).AsTask().GetAwaiter().GetResult();
            using var sb = decoder.GetSoftwareBitmapAsync(Windows.Graphics.Imaging.BitmapPixelFormat.Bgra8,
                Windows.Graphics.Imaging.BitmapAlphaMode.Premultiplied).AsTask().GetAwaiter().GetResult();
            var eng = (Windows.Media.Ocr.OcrEngine)engine;
            var result = eng.RecognizeAsync(sb).AsTask().GetAwaiter().GetResult();

            var lines = new List<string>();
            int W = work.Width, H = work.Height;
            foreach (var line in result.Lines)
            {
                double minX = double.MaxValue, minY = double.MaxValue, maxX = double.MinValue, maxY = double.MinValue;
                foreach (var word in line.Words)
                {
                    var r = word.BoundingRect;
                    minX = Math.Min(minX, r.X); minY = Math.Min(minY, r.Y);
                    maxX = Math.Max(maxX, r.X + r.Width); maxY = Math.Max(maxY, r.Y + r.Height);
                }
                if (minX > maxX) continue;
                string text = line.Text?.Trim() ?? "";
                if (text.Length == 0) continue;
                lines.Add(text);
                outcome.Items.Add(Parser.NormalizeItem(text, minX, minY, maxX - minX, maxY - minY, W, H));
            }
            outcome.Text = string.Join("\n", lines);
        }
        finally
        {
            try { ras.Dispose(); } catch { }
        }
        outcome.Ms = sw.ElapsedMilliseconds;
        return outcome;
    }
}

// ======================================================================
// 内置 Tesseract（P/Invoke 直连 C API，原生 dll 与中文模型从 exe 内嵌资源释放）
// ======================================================================
public static class TesseractOcr
{
    const string TesseractDll = "tesseract50.dll";
    const string LeptonicaDll = "leptonica-1.82.0.dll";

    [DllImport(TesseractDll, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr TessBaseAPICreate();
    [DllImport(TesseractDll, CallingConvention = CallingConvention.Cdecl)] static extern int TessBaseAPIInit3(IntPtr h, [MarshalAs(UnmanagedType.LPUTF8Str)] string? datapath, [MarshalAs(UnmanagedType.LPUTF8Str)] string lang);
    [DllImport(TesseractDll, CallingConvention = CallingConvention.Cdecl)] static extern int TessBaseAPISetVariable(IntPtr h, [MarshalAs(UnmanagedType.LPUTF8Str)] string name, [MarshalAs(UnmanagedType.LPUTF8Str)] string value);
    [DllImport(TesseractDll, CallingConvention = CallingConvention.Cdecl)] static extern void TessBaseAPISetImage(IntPtr h, byte[] data, int w, int hgt, int bpp, int bpl);
    [DllImport(TesseractDll, CallingConvention = CallingConvention.Cdecl)] static extern void TessBaseAPISetPageSegMode(IntPtr h, int mode);
    [DllImport(TesseractDll, CallingConvention = CallingConvention.Cdecl)] static extern int TessBaseAPIRecognize(IntPtr h, IntPtr monitor);
    [DllImport(TesseractDll, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr TessBaseAPIGetTsvText(IntPtr h, int page);
    [DllImport(TesseractDll, CallingConvention = CallingConvention.Cdecl)] static extern void TessDeleteText(IntPtr p);
    [DllImport(TesseractDll, CallingConvention = CallingConvention.Cdecl)] static extern void TessBaseAPIEnd(IntPtr h);
    [DllImport(TesseractDll, CallingConvention = CallingConvention.Cdecl)] static extern void TessBaseAPIDelete(IntPtr h);

    static readonly object Gate = new();
    static IntPtr handle = IntPtr.Zero;
    static string runtimeDir = "";
    static bool prepared;
    static int state;   // 0 未初始化 1 可用 2 不可用
    static string lastError = "";

    public static string RuntimeDir
    {
        get
        {
            if (runtimeDir.Length > 0) return runtimeDir;
            string baseDir = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (string.IsNullOrEmpty(baseDir)) baseDir = Path.GetTempPath();
            runtimeDir = Path.Combine(baseDir, "ZZZQueueMonitor", "runtime");
            return runtimeDir;
        }
    }

    static void ExtractResource(Assembly asm, string resName, string destPath, long expectSize)
    {
        try
        {
            if (File.Exists(destPath) && new FileInfo(destPath).Length == expectSize) return;
            using var s = asm.GetManifestResourceStream(resName);
            if (s == null) throw new Exception("missing resource " + resName);
            Directory.CreateDirectory(Path.GetDirectoryName(destPath)!);
            string tmp = destPath + ".tmp";
            using (var fs = File.Create(tmp)) s.CopyTo(fs);
            if (File.Exists(destPath)) File.Delete(destPath);
            File.Move(tmp, destPath);
        }
        catch (Exception ex)
        {
            lastError = "extract " + resName + ": " + ex.Message;
            throw;
        }
    }

    static void Prepare()
    {
        if (prepared) return;
        lock (Gate)
        {
            if (prepared) return;
            var asm = typeof(TesseractOcr).Assembly;
            string dir = RuntimeDir;
            Directory.CreateDirectory(dir);
            Directory.CreateDirectory(Path.Combine(dir, "tessdata"));
            string lep = Path.Combine(dir, LeptonicaDll);
            string tes = Path.Combine(dir, TesseractDll);
            string trn = Path.Combine(dir, "tessdata", "chi_sim.traineddata");
            ExtractResource(asm, "tess.leptonica.dll", lep, 4168192);
            ExtractResource(asm, "tess.tesseract50.dll", tes, 2788352);
            ExtractResource(asm, "tess.chi_sim.traineddata", trn, 2469156);

            Win32.SetDllSearchDir(dir);
            NativeLibrary.SetDllImportResolver(typeof(TesseractOcr).Assembly, (name, assembly, searchPath) =>
            {
                string fname = name;
                if (fname.Equals(TesseractDll, StringComparison.OrdinalIgnoreCase)) return NativeLibrary.Load(Path.Combine(RuntimeDir, TesseractDll));
                if (fname.Equals(LeptonicaDll, StringComparison.OrdinalIgnoreCase)) return NativeLibrary.Load(Path.Combine(RuntimeDir, LeptonicaDll));
                return IntPtr.Zero;
            });
            NativeLibrary.Load(lep);
            NativeLibrary.Load(tes);

            IntPtr h = TessBaseAPICreate();
            if (h == IntPtr.Zero) throw new Exception("TessBaseAPICreate failed");
            int rc = TessBaseAPIInit3(h, Path.Combine(dir, "tessdata"), "chi_sim");
            if (rc != 0)
            {
                TessBaseAPIDelete(h);
                throw new Exception("TessBaseAPIInit3 rc=" + rc);
            }
            TessBaseAPISetVariable(h, "user_defined_dpi", "96");
            TessBaseAPISetVariable(h, "preserve_interword_spaces", "1");
            handle = h;
            prepared = true;
        }
    }

    public static bool IsAvailable
    {
        get
        {
            if (state == 1) return true;
            if (state == 2) return false;
            try
            {
                lock (Gate)
                {
                    if (state != 0) return state == 1;
                    try { Prepare(); state = 1; }
                    catch (Exception ex) { lastError = ex.Message; state = 2; }
                }
            }
            catch (Exception ex) { lastError = ex.Message; state = 2; }
            return state == 1;
        }
    }

    public static string LastError => lastError;

    /// <summary>
    /// 预处理：灰度化 → Otsu 二值化 → 深底则反相为白底黑字。
    /// luminance=false：取 R/G/B 最小通道（把金色/彩色字压暗，适合深色底 + 亮色字的排队界面）；
    /// luminance=false 读不到东西时（如大面积模糊插画 / 黄色高亮字），再用 true（标准亮度）重试。
    /// </summary>
    static byte[] Preprocess(Bitmap src, out int w, out int h, bool luminance = false, int mode = 0)
    {
        w = src.Width; h = src.Height;
        using var bmp = (src.PixelFormat == PixelFormat.Format32bppArgb) ? new Bitmap(src) : src.Clone(new Rectangle(0, 0, w, h), PixelFormat.Format32bppArgb);
        var data = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        int stride = data.Stride;
        var raw = new byte[stride * h];
        Marshal.Copy(data.Scan0, raw, 0, raw.Length);
        bmp.UnlockBits(data);

        var gray = new byte[w * h];
        var hist = new int[256];
        for (int y = 0; y < h; y++)
        {
            int row = y * stride;
            for (int x = 0; x < w; x++)
            {
                int i = row + x * 4;
                int b = raw[i], g = raw[i + 1], r = raw[i + 2];
                int v = luminance ? ((r * 299 + g * 587 + b * 114) / 1000) : Math.Min(r, Math.Min(g, b));
                gray[y * w + x] = (byte)v;
                hist[v]++;
            }
        }
        if (mode == 2)
        {
            // 本地对比度通道：适合「深色/复杂插画背景 + 亮色小字」（如 Windows 版客户端的启动器界面）。
            // 用最大通道表示亮度（亮字≈白），再减去局部均值（盒式模糊），只保留比周围亮的笔画 → 黑字白底。
            var bright = new byte[w * h];
            for (int y = 0; y < h; y++)
            {
                int row = y * stride;
                for (int x = 0; x < w; x++)
                {
                    int i = row + x * 4;
                    bright[y * w + x] = (byte)Math.Max(raw[i + 2], Math.Max(raw[i + 1], raw[i]));
                }
            }
            int rad = 16;
            var integ = new long[(w + 1) * (h + 1)];
            for (int y = 0; y < h; y++)
            {
                long rowSum = 0;
                for (int x = 0; x < w; x++)
                {
                    rowSum += bright[y * w + x];
                    integ[(y + 1) * (w + 1) + x + 1] = integ[y * (w + 1) + x + 1] + rowSum;
                }
            }
            var outp = new byte[w * h];
            for (int y = 0; y < h; y++)
            {
                int y0 = Math.Max(0, y - rad), y1 = Math.Min(h - 1, y + rad);
                for (int x = 0; x < w; x++)
                {
                    int x0 = Math.Max(0, x - rad), x1 = Math.Min(w - 1, x + rad);
                    long sumBox = integ[(y1 + 1) * (w + 1) + x1 + 1] - integ[y0 * (w + 1) + x1 + 1] - integ[(y1 + 1) * (w + 1) + x0] + integ[y0 * (w + 1) + x0];
                    int area = (x1 - x0 + 1) * (y1 - y0 + 1);
                    int bg = (int)(sumBox / area);
                    int diff = bright[y * w + x] - bg;
                    outp[y * w + x] = diff > 24 ? (byte)0 : (byte)255;
                }
            }
            return outp;
        }
        long sum = 0;
        for (int i = 0; i < 256; i++) sum += (long)i * hist[i];
        long sumB = 0; int wB = 0; double best = -1; int thr = 128;
        int total = w * h;
        for (int i = 0; i < 256; i++)
        {
            wB += hist[i];
            if (wB == 0) continue;
            int wF = total - wB;
            if (wF == 0) break;
            sumB += (long)i * hist[i];
            double mB = (double)sumB / wB, mF = (double)(sum - sumB) / wF;
            double between = (double)wB * wF * (mB - mF) * (mB - mF);
            if (between > best) { best = between; thr = i; }
        }
        int black = 0;
        for (int i = 0; i < gray.Length; i++)
        {
            bool isDark = gray[i] <= thr;
            gray[i] = isDark ? (byte)0 : (byte)255;
            if (isDark) black++;
        }
        if (black > total * 0.55)   // 深色主题：反相成白底黑字
            for (int i = 0; i < gray.Length; i++) gray[i] = (byte)(255 - gray[i]);
        return gray;
    }

    static Bitmap MaybeDownscale(Bitmap src, out bool owns)
    {
        owns = false;
        int w = src.Width, h = src.Height;
        int maxW = 2800;
        if (w <= maxW) return src;
        double s = (double)maxW / w;
        int nw = maxW, nh = Math.Max(2, (int)Math.Round(h * s));
        var dst = new Bitmap(nw, nh, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(dst))
        {
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.DrawImage(src, 0, 0, nw, nh);
        }
        owns = true;
        return dst;
    }

    static OcrOutcome RecognizePass(Bitmap src, bool luminance, int mode = 0)
    {
        var outcome = new OcrOutcome { Provider = "tesseract" };
        lock (Gate)
        {
            var work = MaybeDownscale(src, out bool owns);
            try
            {
                var bytes = Preprocess(work, out int w, out int h, luminance, mode);
                TessBaseAPISetPageSegMode(handle, 11);   // PSM_SPARSE_TEXT：适合游戏 UI 的稀疏文字
                TessBaseAPISetImage(handle, bytes, w, h, 1, w);
                int rc = TessBaseAPIRecognize(handle, IntPtr.Zero);
                if (rc != 0) { outcome.Error = "recognize rc=" + rc; return outcome; }
                IntPtr p = TessBaseAPIGetTsvText(handle, 0);
                if (p != IntPtr.Zero)
                {
                    string tsv = Marshal.PtrToStringUTF8(p) ?? "";
                    TessDeleteText(p);
                    ParseTsv(tsv, w, h, outcome);
                }
            }
            finally
            {
                if (owns) work.Dispose();
            }
        }
        return outcome;
    }

    /// <summary>识别质量评分：高置信字数 + 语义奖励（判出状态 / 找到排队信号 / 解析出人数 / 命中启动器关键词）。</summary>
    static int Quality(OcrOutcome o)
    {
        if (o.Error.Length > 0) return -1;
        int q = o.GoodChars;
        if (Parser.Classify(o.Text) != ScreenState.Unreadable) q += 15;
        if (Parser.QueueSignal(o.Text)) q += 30;
        if (Parser.ExtractQueueCount(o.Items) != null) q += 25;
        if (Parser.ContainsAny(o.Text, Parser.LauncherKeywords)) q += 10;
        return q;
    }

    /// <summary>
    /// 最多三遍识别并择优：主通道（最小通道，沿用原行为）→ 亮度通道（深底反白）→ 本地对比度通道（复杂插画背景上的亮色小字）。
    /// 主通道得分够高（正常排队/浅色界面）只跑一遍；读不到东西时才继续尝试其它通道。
    /// </summary>
    public static OcrOutcome Recognize(Bitmap src)
    {
        var sw = System.Diagnostics.Stopwatch.StartNew();
        if (!IsAvailable)
            return new OcrOutcome { Provider = "tesseract", Error = "tesseract unavailable: " + lastError };
        var best = RecognizePass(src, luminance: false);
        int bestQ = Quality(best);
        if (best.Error.Length == 0 && bestQ < 45 && src.Width >= 600)
        {
            try
            {
                var second = RecognizePass(src, luminance: true);
                int q2 = Quality(second);
                if (q2 > bestQ) { best = second; bestQ = q2; }
            }
            catch { }
        }
        if (best.Error.Length == 0 && bestQ < 45 && src.Width >= 600)
        {
            try
            {
                var third = RecognizePass(src, luminance: false, mode: 2);
                int q3 = Quality(third);
                if (q3 > bestQ) { best = third; bestQ = q3; }
            }
            catch { }
        }
        best.Ms = sw.ElapsedMilliseconds;
        return best;
    }

    static bool IsAsciiWordChar(char c) => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');

    /// <summary>解析 Tesseract TSV（词级）→ 按行合并为 OcrItem（包围盒归一化，原点左下）。</summary>
    public static void ParseTsv(string tsv, int w, int h, OcrOutcome outcome)
    {
        var order = new List<string>();
        var groups = new Dictionary<string, List<(string Text, int L, int T, int W, int H, float Conf)>>();
        foreach (var rawLine in tsv.Split('\n'))
        {
            var line = rawLine.TrimEnd('\r');
            if (line.Length == 0) continue;
            var cols = line.Split('\t');
            if (cols.Length < 12) continue;
            if (!int.TryParse(cols[0], out int level) || level != 5) continue;
            if (!float.TryParse(cols[10], NumberStyles.Float, CultureInfo.InvariantCulture, out float conf)) continue;
            if (conf < 0) continue;
            string txt = cols[11].Trim();
            if (txt.Length == 0) continue;
            if (!int.TryParse(cols[6], out int left) || !int.TryParse(cols[7], out int top) ||
                !int.TryParse(cols[8], out int ww) || !int.TryParse(cols[9], out int hh)) continue;
            string key = cols[2] + "/" + cols[3] + "/" + cols[4];
            if (!groups.TryGetValue(key, out var list))
            {
                list = new List<(string, int, int, int, int, float)>();
                groups[key] = list;
                order.Add(key);
            }
            list.Add((txt, left, top, ww, hh, conf));
        }

        var lines = new List<string>();
        foreach (var key in order)
        {
            var words = groups[key];
            words.Sort((a, b) => a.L.CompareTo(b.L));
            var sb = new StringBuilder();
            int minL = int.MaxValue, minT = int.MaxValue, maxR = int.MinValue, maxB = int.MinValue;
            float lineConf = float.MaxValue;
            foreach (var wd in words)
            {
                if (wd.Conf < lineConf) lineConf = wd.Conf;
                if (sb.Length > 0)
                {
                    char prev = sb[sb.Length - 1], cur = wd.Text[0];
                    if (IsAsciiWordChar(prev) && IsAsciiWordChar(cur)) sb.Append(' ');
                }
                sb.Append(wd.Text);
                minL = Math.Min(minL, wd.L); minT = Math.Min(minT, wd.T);
                maxR = Math.Max(maxR, wd.L + wd.W); maxB = Math.Max(maxB, wd.T + wd.H);
            }
            string text = sb.ToString().Trim();
            if (text.Length == 0) continue;
            lines.Add(text);
            if (lineConf >= 65f) outcome.GoodChars += text.Replace(" ", "").Length;
            outcome.Items.Add(Parser.NormalizeItem(text, minL, minT, maxR - minL, maxB - minT, w, h));
        }
        outcome.Text = string.Join("\n", lines);
    }
}

// ======================================================================
// OCR 统一入口：按设置选择引擎，失败自动降级
// ======================================================================
public static class OcrService
{
    static readonly object InitGate = new();
    static bool prewarmed;

    public static string Summary
    {
        get
        {
            string win = WinRtOcr.IsAvailable ? L10n.T("Windows 系统 OCR 可用", "Windows OCR available") : L10n.T("Windows 系统 OCR 不可用", "Windows OCR unavailable");
            string tes = TesseractOcr.IsAvailable ? L10n.T("内置 Tesseract 可用", "built-in Tesseract available") : L10n.T("内置 Tesseract 不可用（", "built-in Tesseract unavailable (") + TesseractOcr.LastError + ")";
            return win + " · " + tes;
        }
    }

    public static void Prewarm()
    {
        if (prewarmed) return;
        lock (InitGate)
        {
            if (prewarmed) return;
            prewarmed = true;
        }
        try
        {
            Task.Run(() =>
            {
                try
                {
                    using var tiny = new Bitmap(64, 24, PixelFormat.Format32bppArgb);
                    using (var g = Graphics.FromImage(tiny)) g.Clear(Color.White);
                    if (WinRtOcr.IsAvailable) { try { WinRtOcr.Recognize(tiny); } catch { } }
                    if (TesseractOcr.IsAvailable) { try { TesseractOcr.Recognize(tiny); } catch { } }
                }
                catch { }
            });
        }
        catch { }
    }

    public static OcrOutcome Recognize(Bitmap bmp, string? modeOverride = null)
    {
        string mode = modeOverride ?? Settings.Current.OcrEngine;
        string errs = "";
        if (mode == "winrt" || mode == "auto")
        {
            if (mode == "winrt" || !WinRtOcr.KnownUnavailable)
            {
                try
                {
                    var o = WinRtOcr.Recognize(bmp);
                    if (o.Text.Trim().Length > 0 || mode == "winrt") return o;
                    errs += "winrt: empty; ";
                }
                catch (Exception ex)
                {
                    WinRtOcr.KnownUnavailable = true;
                    errs += "winrt: " + ex.GetType().Name + "; ";
                }
            }
        }
        try
        {
            var t = TesseractOcr.Recognize(bmp);
            if (errs.Length > 0) t.Error = (errs + " " + t.Error).Trim();
            return t;
        }
        catch (Exception ex)
        {
            return new OcrOutcome { Provider = "none", Error = errs + "tess: " + ex.Message };
        }
    }
}
