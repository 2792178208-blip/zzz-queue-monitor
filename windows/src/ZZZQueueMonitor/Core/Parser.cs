// Parser.cs · 纯逻辑层（无任何平台依赖，Windows 应用与 macOS 上的单元测试共用）
// 逐条移植自 macOS 版 zzz_monitor.swift 的「关键词与状态」段，行为保持一致。

using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace ZZZQueueMonitor;

public enum AppLang { Zh, En }

/// <summary>轻量本地化：字符串直接写中英两版。优先级：ZZZ_LANG 环境变量 &gt; 设置 &gt; 系统语言。</summary>
public static class L10n
{
    public static AppLang Current { get; set; } = AppLang.Zh;

    public static string T(string zh, string en) => Current == AppLang.Zh ? zh : en;

    public static void Init(string? mode)
    {
        var env = Environment.GetEnvironmentVariable("ZZZ_LANG");
        if (env == "zh" || env == "en") mode = env;
        if (mode == "zh") { Current = AppLang.Zh; return; }
        if (mode == "en") { Current = AppLang.En; return; }
        Current = CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "zh" ? AppLang.Zh : AppLang.En;
    }
}

public enum ScreenState { Queueing, QueueAborted, LauncherHome, Game, Unreadable }

public static class StateText
{
    public static string Describe(this ScreenState s) => s switch
    {
        ScreenState.Queueing => L10n.T("排队中", "Queueing"),
        ScreenState.QueueAborted => L10n.T("排队已中止", "Queue aborted"),
        ScreenState.LauncherHome => L10n.T("启动器主页", "Launcher home"),
        ScreenState.Game => L10n.T("游戏画面", "Game screen"),
        _ => L10n.T("无可读文字", "No readable text"),
    };
}

/// <summary>单条 OCR 结果及归一化包围盒（原点左下，与 macOS 版 Vision 坐标系一致）。</summary>
public struct OcrBox
{
    public float X, Y, W, H;
    public OcrBox(float x, float y, float w, float h) { X = x; Y = y; W = w; H = h; }
    public float MinX => X;
    public float MaxX => X + W;
    public float MinY => Y;
    public float MaxY => Y + H;
    public override string ToString() => $"[{X:F3},{Y:F3},{W:F3},{H:F3}]";
}

public sealed class OcrItem
{
    public string Text { get; }
    public OcrBox Box { get; }
    public OcrItem(string text, OcrBox box) { Text = text; Box = box; }
    public OcrItem(string text, float x, float y, float w, float h) : this(text, new OcrBox(x, y, w, h)) { }
}

public enum QueueGoneAlertKind { LoginScreen, NetworkPrompt, Changed }

public enum QueueAbortReason { Aborted, UserExit, OtherDevice, Full }

public sealed class QueueGoneAlert
{
    public QueueGoneAlertKind Kind { get; init; }
    public string? Hit { get; init; }
    public override string ToString() => Kind == QueueGoneAlertKind.NetworkPrompt ? $"NetworkPrompt({Hit})" : Kind.ToString();
}

public enum GuardEvent { None, Invisible, Suspended }

public enum WatchdogAction { None, Launch, Quit }

public static class Parser
{
    // —— 排队弹窗强/弱特征 ——
    public static readonly string[] QueueKeywords = { "排队中", "排队人数", "退出排队", "取消排队", "正在排队",
        "排队等待", "排队队列", "等候中", "前方排队", "队列准备中" };
    public static readonly string[] QueueWeakKeywords = { "排队", "队列", "等候", "前方" };

    public static readonly (string Pattern, int Score)[] QueueCountPatterns =
    {
        (@"前方\s*排队人数[^\d\n]{0,4}(\d{1,7})", 100),
        (@"前方\s*(\d{1,7})\s*(?:人|位|名)?\s*(?:在排|排队|等待|等候)", 96),
        (@"排队人数[^\d\n]{0,4}(\d{1,7})", 92),
        (@"正排在\s*第?\s*(\d{1,7})", 94),
        (@"已排到\s*(\d{1,7})\s*位", 90),
        (@"前方\s*(\d{1,7})\s*(?:人|位|名)", 88),
        (@"(?:排队|队列)[^\d\n]{0,3}(\d{1,7})\s*(?:人|位|名)", 70),
        (@"(\d{1,7})\s*(?:人|位|名)\s*(?:在排|排队|等待|等候)", 60),
    };

    public static readonly string[] PayRowKeywords = { "邦邦点", "畅玩卡", "典藏计划", "画质", "画面", "开通",
        "购买", "充值", "立即开通", "秒速开玩" };

    public static readonly string[] GameStrongKeywords = { "点击进入游戏", "点击进入", "点击登录", "切换账号", "健康游戏忠告",
        "米哈游通行证", "扫码登录", "点击屏幕", "点击任意处", "立即登录", "退出登录",
        "手机号注册", "短信验证码", "登出账号", "选择服务器", "选择账号",
        "欢迎回来", "验证码登录",
        // Windows 版客户端（云·绝区零 PC，Qt 登录页）的真实锚点：输入手机号 / 账号密码 / 保留登录记录
        "输入手机号", "账号密码", "保留登录记录" };
    public static readonly string[] LauncherKeywords = { "开始游戏", "畅玩卡", "典藏计划", "邦邦点", "免费时长", "全端支持", "充值", "立即开通" };
    public static readonly string[] LoginKeywords = { "登录", "登入", "适龄提示" };
    public static readonly string[] NetworkKeywords = { "网络异常", "网络连接失败", "网络连接超时", "网络错误", "网络不稳定",
        "连接失败", "连接已断开", "连接超时", "重新连接",
        "登录超时", "排队失败", "排队已失效", "请检查网络", "无法连接",
        "网络不佳", "网络较差", "网络连接中断", "连接中断", "与服务器断开",
        "重新登录", "掉线", "网络不可用", "网络请求失败", "服务器繁忙",
        "网络不给力", "网络差", "网络中断", "网络波动", "链接中断", "服务器连接中断", "服务器出现异常", "服务异常",
        "登录失效", "登录已失效", "当前网络异常", "当前网络状态不佳", "网络环境较差" };
    public static readonly string[] QueueAbortKeywords = { "排队已中止", "排队中止", "排队已终止", "队列已中止",
        "排队人数爆满", "快速队列排队人数已满", "当前队列异常", "队列异常", "账号已在其他设备开始排队", "已退出排队",
        "当前队列排队等待时间过长", "云游戏排队异常" };

    static readonly string[] EtaContext = { "约等", "预计", "约", "等待", "剩余", "还需", "大约" };
    static readonly string[] EtaAdWords = { "不限时长", "剩余免费", "时长卡", "畅玩卡" };
    static readonly string[] EtaUnits = { "分钟", "小时", "秒", "元", "点", "%" };

    // —— 正则辅助 ——
    public static List<string[]> RegexGroups(string pattern, string text, int count = 1)
    {
        var res = new List<string[]>();
        if (string.IsNullOrEmpty(text)) return res;
        MatchCollection ms;
        try { ms = Regex.Matches(text, pattern, RegexOptions.CultureInvariant); }
        catch (ArgumentException) { return res; }
        foreach (Match m in ms)
        {
            var g = new string[count];
            for (int i = 1; i <= count; i++)
                g[i - 1] = (i < m.Groups.Count && m.Groups[i].Success) ? m.Groups[i].Value : "";
            res.Add(g);
        }
        return res;
    }

    public static List<int> RegexInts(string pattern, string text)
    {
        var res = new List<int>();
        foreach (var g in RegexGroups(pattern, text, 1))
        {
            var digits = new string(g[0].Where(c => c >= '0' && c <= '9').ToArray());
            if (digits.Length == 0) continue;
            if (int.TryParse(digits, NumberStyles.None, CultureInfo.InvariantCulture, out int v)) res.Add(v);
        }
        return res;
    }

    public static bool ContainsAny(string text, string[] words) => words.Any(text.Contains);

    public static bool QueueSignal(string text)
    {
        if (ContainsAny(text, QueueKeywords)) return true;
        foreach (var (pattern, score) in QueueCountPatterns)
            if (score >= 70 && RegexInts(pattern, text).Count > 0) return true;
        if (!ContainsAny(text, QueueWeakKeywords)) return false;
        string[] ctx = { "人数", "分钟", "预计", "等待", "时长" };
        return ContainsAny(text, ctx);
    }

    public static string? NetworkPrompt(string text)
    {
        foreach (var k in NetworkKeywords) if (text.Contains(k)) return k;
        return null;
    }


    /// <summary>
    /// 是否处于「登录 / 进入游戏」页面（云·绝区零 Windows 版客户端打开后先显示米哈游登录页：输入手机号 / 验证码 / 进入游戏 / 账号密码 / TapTap；
    /// macOS 版登录页则是「点击进入游戏 / 切换账号」）。这类画面虽然归为 Game 状态，但并不是「已经在游戏里」，
    /// 不能因此让监控休眠，否则随后排队时不会提醒。
    /// </summary>
    static readonly string[] LoginPageKeywords = { "登录", "登入", "验证码", "扫码", "账号密码", "输入手机号",
        "点击进入游戏", "点击进入", "点击任意处", "点击屏幕", "切换账号", "欢迎回来", "保留登录记录", "选择服务器", "点击登录", "TapTap" };

    public static bool LoginPageSignal(string text) => ContainsAny(text, LoginPageKeywords);

    public static bool QueueAbortSignal(string text)
    {
        if (ContainsAny(text, QueueAbortKeywords)) return true;
        if (text.Contains("游戏启动失败") && (text.Contains("后台排队") || text.Contains("设备息屏") || text.Contains("请重新开启游戏"))) return true;
        return text.Contains("后台排队") && text.Contains("网络断开");
    }

    /// <summary>排队中止的具体原因（决定提醒标题与文案；来自云·绝区零 3.4 客户端文案）。</summary>
    public static QueueAbortReason QueueAbortReasonOf(string text)
    {
        if (text.Contains("已退出排队")) return QueueAbortReason.UserExit;
        if (text.Contains("其他设备")) return QueueAbortReason.OtherDevice;
        if (text.Contains("爆满") || text.Contains("人数已满") || text.Contains("等待时间过长")) return QueueAbortReason.Full;
        return QueueAbortReason.Aborted;
    }

    public static QueueGoneAlert QueueGoneKind(bool strongGame, string? networkHit)
    {
        if (strongGame) return new QueueGoneAlert { Kind = QueueGoneAlertKind.LoginScreen };
        if (!string.IsNullOrEmpty(networkHit)) return new QueueGoneAlert { Kind = QueueGoneAlertKind.NetworkPrompt, Hit = networkHit };
        return new QueueGoneAlert { Kind = QueueGoneAlertKind.Changed };
    }

    /// <summary>排队页面消失判定：第一次看到非排队画面 → 复检；读不到文字需 4 秒确认，其余 1 秒。</summary>
    public static (bool Start, bool Fire) QueueGoneDecision(bool seenQueue, bool notified, ScreenState state,
        DateTime? since, DateTime now)
    {
        if (!seenQueue || notified || state == ScreenState.Queueing || state == ScreenState.QueueAborted) return (false, false);
        if (since == null) return (true, false);
        double need = state == ScreenState.Unreadable ? 4.0 : 1.0;
        return (false, (now - since.Value).TotalSeconds >= need);
    }

    public static int CjkCount(string s) => s.Count(c => c >= 0x4E00 && c <= 0x9FFF);

    public static ScreenState Classify(string text)
    {
        if (QueueAbortSignal(text)) return ScreenState.QueueAborted;
        if (QueueSignal(text)) return ScreenState.Queueing;
        if (ContainsAny(text, GameStrongKeywords)) return ScreenState.Game;
        if (ContainsAny(text, LauncherKeywords)) return ScreenState.LauncherHome;
        if (ContainsAny(text, LoginKeywords) || CjkCount(text) >= 3) return ScreenState.Game;
        return ScreenState.Unreadable;
    }

    public static bool SameRow(OcrBox a, OcrBox b)
    {
        float overlap = Math.Min(a.MaxY, b.MaxY) - Math.Max(a.MinY, b.MinY);
        return overlap > Math.Max(Math.Max(a.H, b.H), 0.0001f) * 0.35f;
    }

    public static List<string> RowTexts(IReadOnlyList<OcrItem> items, OcrBox box)
    {
        var res = new List<string>();
        foreach (var it in items) if (SameRow(it.Box, box)) res.Add(it.Text);
        return res;
    }

    public static int? BareNumber(string s)
    {
        var digits = new string(s.Where(c => c >= '0' && c <= '9').ToArray());
        if (digits.Length == 0 || digits.Length > 7) return null;
        if (s.Length - digits.Length > 4) return null;
        if (EtaUnits.Any(s.Contains)) return null;
        return int.TryParse(digits, NumberStyles.None, CultureInfo.InvariantCulture, out int v) ? v : null;
    }

    public static bool IsQueueLabel(string s)
    {
        string[] labels = { "排队", "队列", "前方", "人数" };
        return labels.Any(s.Contains);
    }

    /// <summary>几何提取「前方排队人数」：文本多模式打分 + 付费行降权 + 标签/数值分行的几何兜底。</summary>
    public static int? ExtractQueueCount(IReadOnlyList<OcrItem> items)
    {
        var cand = new List<(int Value, int Score)>();
        foreach (var it in items)
        {
            var row = RowTexts(items, it.Box);
            bool payRow = row.Any(line => PayRowKeywords.Any(line.Contains));
            bool idRow = it.Text.Contains("通行证") || it.Text.Contains("账号");

            foreach (var (pattern, score) in QueueCountPatterns)
            {
                foreach (var v in RegexInts(pattern, it.Text))
                {
                    int s = score;
                    if (payRow) s -= 70;
                    if (idRow) s -= 200;
                    cand.Add((v, s));
                }
            }

            if (IsQueueLabel(it.Text))
            {
                foreach (var other in items)
                {
                    if (other.Text == it.Text && other.Box.Equals(it.Box)) continue;
                    if (!SameRow(other.Box, it.Box)) continue;
                    if (other.Box.MinX < it.Box.MinX + it.Box.W * 0.2f) continue;
                    if (BareNumber(other.Text) is not int v) continue;
                    cand.Add((v, payRow ? 40 : 80));
                }
            }
        }
        if (cand.Count == 0) return null;
        int top = cand.Max(c => c.Score);
        if (top <= 0) return null;
        var best = cand.Where(c => c.Score == top).ToList();
        return best.Select(b => b.Value).Distinct().Count() == 1 ? best[0].Value : null;
    }

    public static string QueueSummary(int? count, string? eta)
    {
        if (count != null && eta != null) return L10n.T($"（前方 {count} 位 · 预计 {eta}）", $" ({count} ahead · ETA {eta})");
        if (count != null) return L10n.T($"（前方 {count} 位）", $" ({count} ahead)");
        if (eta != null) return L10n.T($"（预计 {eta}）", $" (ETA {eta})");
        return "";
    }

    static string FormatEtaSymbol(string sym)
    {
        if (string.IsNullOrEmpty(sym)) return "";
        return sym.Contains("≥") || sym.Contains("⩾") ? "≥" : ">";
    }

    /// <summary>预计等待时间（只作展示）：兼容「约等122分钟」「&gt;90 分钟」「1 小时 30 分」，排除启动器广告行。</summary>
    public static string? ExtractQueueEta(IReadOnlyList<OcrItem> items)
    {
        (int Score, string Text)? best = null;
        void Consider(int score, string text)
        {
            if (best == null || score > best.Value.Score) best = (score, text);
        }

        foreach (var it in items)
        {
            string row = string.Join(" ", RowTexts(items, it.Box));
            if (EtaAdWords.Any(w => row.Contains(w) || it.Text.Contains(w))) continue;
            int score = 50 + (EtaContext.Any(w => it.Text.Contains(w)) ? 20 : 0)
                           + (EtaContext.Any(w => row.Contains(w)) ? 10 : 0);
            foreach (var g in RegexGroups(@"(\d{1,3})\s*小时\s*(?:(\d{1,3})\s*分)?", it.Text, 2))
            {
                if (!int.TryParse(g[0], out int h)) continue;
                Consider(score + 2, string.IsNullOrEmpty(g[1]) ? $"{h} 小时" : $"{h} 小时 {g[1]} 分");
            }
            foreach (var g in RegexGroups(@"([>＞≥⩾]?)\s*(\d{1,4})\s*分钟", it.Text, 2))
            {
                if (!int.TryParse(g[1], out int m) || m >= 10000) continue;
                string sym = FormatEtaSymbol(g[0]);
                Consider(score + (sym.Length == 0 ? 0 : 2), $"{sym}{m} 分钟");
            }
        }
        if (best != null) return best.Value.Text;

        string text = string.Join(" ", items.Select(i => i.Text));
        foreach (var g in RegexGroups(@"(\d{1,3})\s*小时\s*(?:(\d{1,3})\s*分)?", text, 2))
        {
            if (!int.TryParse(g[0], out int h)) continue;
            return string.IsNullOrEmpty(g[1]) ? $"{h} 小时" : $"{h} 小时 {g[1]} 分";
        }
        foreach (var g in RegexGroups(@"([>＞≥⩾]?)\s*(\d{1,4})\s*分钟", text, 2))
        {
            if (!int.TryParse(g[1], out int m) || m >= 10000) continue;
            return $"{FormatEtaSymbol(g[0])}{m} 分钟";
        }
        return null;
    }

    public static bool ShouldNearAlert(int count, int threshold, bool alreadyNotified, bool enabled)
        => enabled && !alreadyNotified && count < Math.Max(1, threshold);

    public static int AcceleratedInterval(int baseInterval, int fastThreshold, int fastInterval, bool enabled, int? count)
    {
        if (!enabled || count == null) return baseInterval;
        if (count.Value >= Math.Max(1, fastThreshold)) return baseInterval;
        return Math.Min(baseInterval, Math.Max(5, fastInterval));
    }

    public static (int Hits, bool Fire) NearAlertUpdate(int count, int threshold, int lowHits, bool alreadyNotified, bool enabled)
    {
        int th = Math.Max(1, threshold);
        int hits = count < th ? lowHits + 1 : 0;
        bool fire = hits >= 2 && ShouldNearAlert(count, th, alreadyNotified, enabled);
        return (hits, fire);
    }

    public static (bool KeepQueue, bool NeedsDeadline, bool Expired) PostQueueAction(bool seenQueue, bool notified,
        DateTime? deadline, DateTime now)
    {
        if (!seenQueue || notified) return (false, false, false);
        if (deadline == null) return (true, true, false);
        if (now > deadline.Value) return (false, false, true);
        return (true, false, false);
    }

    // —— 后台守护纯逻辑（Windows 版对应：窗口最小化/不可见、进程无响应）——

    public static GuardEvent GuardDecision(bool queueing, bool enabled, bool visible, bool suspended,
        double hiddenSeconds, bool invisibleNotified, bool suspendedNotified)
    {
        if (!enabled || !queueing) return GuardEvent.None;
        if (suspended) return suspendedNotified ? GuardEvent.None : GuardEvent.Suspended;
        if (visible) return GuardEvent.None;
        if (invisibleNotified || hiddenSeconds < 20) return GuardEvent.None;
        return GuardEvent.Invisible;
    }

    // —— 跟随游戏（看门狗）纯逻辑 ——
    public static WatchdogAction WatchdogDecide(bool gameRunning, bool monitorAlive, bool followed)
    {
        if (gameRunning && !monitorAlive) return WatchdogAction.Launch;
        if (!gameRunning && monitorAlive && followed) return WatchdogAction.Quit;
        return WatchdogAction.None;
    }

    public static bool AppMatchesBinding(string name, string? processName, string? exePath,
        string boundName, string boundProcessName, string boundPath)
    {
        if (!string.IsNullOrEmpty(boundProcessName) && !string.IsNullOrEmpty(processName) &&
            string.Equals(boundProcessName, processName, StringComparison.OrdinalIgnoreCase)) return true;
        if (!string.IsNullOrEmpty(boundPath) && !string.IsNullOrEmpty(exePath) &&
            string.Equals(boundPath, exePath, StringComparison.OrdinalIgnoreCase)) return true;
        return false;
    }

    public static List<int> ParsePids(string output)
    {
        var list = new List<int>();
        foreach (var raw in output.Split('\n'))
        {
            var s = raw.Trim();
            if (s.Length == 0) continue;
            if (int.TryParse(s, NumberStyles.None, CultureInfo.InvariantCulture, out int pid) && pid > 2) list.Add(pid);   // 排除 1/2
        }
        return list;
    }

    /// <summary>日志脱敏：通行证 ID / 超长数字自动打码。</summary>
    public static string MaskSensitive(string s)
    {
        s = Regex.Replace(s, @"通行证\s*ID\s*[：:]?\s*\d+", "通行证ID：***", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
        s = Regex.Replace(s, @"\b\d{9,}\b", "***", RegexOptions.CultureInvariant);
        return s;
    }

    public static string Preview(string text, int limit = 60)
    {
        var flat = text.Replace("\r", " ").Replace("\n", " ");
        return flat.Length <= limit ? flat : flat.Substring(0, limit);
    }

    /// <summary>把 OCR 行（像素坐标，原点左上）转成归一化条目（原点左下）。</summary>
    public static OcrItem NormalizeItem(string text, double left, double top, double width, double height, int imgW, int imgH)
    {
        float x = (float)(left / imgW);
        float w = (float)(width / imgW);
        float h = (float)(height / imgH);
        float y = (float)(1.0 - (top + height) / imgH);
        return new OcrItem(text, x, y, w, h);
    }
}

/// <summary>一段「游戏窗口不可见 / 无响应」时间内的提醒状态（只响一次）。</summary>
public sealed class GuardEpisode
{
    DateTime? hiddenSince;
    public bool InvisibleNotified { get; private set; }
    public bool SuspendedNotified { get; private set; }
    public DateTime? HiddenSince => hiddenSince;

    public void Reset() { hiddenSince = null; InvisibleNotified = false; SuspendedNotified = false; }

    public GuardEvent Poll(bool visible, bool suspended, DateTime now)
    {
        if (visible && !suspended) { Reset(); return GuardEvent.None; }
        if (hiddenSince == null) hiddenSince = now;
        double hidden = (now - hiddenSince.Value).TotalSeconds;
        var ev = Parser.GuardDecision(true, true, visible, suspended, hidden, InvisibleNotified, SuspendedNotified);
        if (ev == GuardEvent.Invisible) InvisibleNotified = true;
        else if (ev == GuardEvent.Suspended) SuspendedNotified = true;
        return ev;
    }
}

/// <summary>应用设置（JSON 持久化在 %APPDATA%\ZZZQueueMonitor\config.json）。</summary>
public sealed class Settings
{
    public static Settings Current { get; private set; } = new();

    public string NotifyStyle { get; set; } = "banner";   // banner | alert | both
    public bool SoundOn { get; set; } = true;
    public int Interval { get; set; } = 60;                // 15–300
    public bool FollowGame { get; set; } = true;
    public bool NearAlertEnabled { get; set; } = true;
    public int NearAlertCount { get; set; } = 5;
    public int FastThreshold { get; set; } = 10;
    public int FastInterval { get; set; } = 30;
    public bool FastEnabled { get; set; } = true;
    public bool KeepAwake { get; set; } = true;
    public bool GuardEnabled { get; set; } = true;
    public string Language { get; set; } = "auto";         // auto | zh | en
    public string OcrEngine { get; set; } = "auto";        // auto | winrt | tesseract
    public string BoundGameName { get; set; } = "";
    public string BoundGameProcess { get; set; } = "";
    public string BoundGamePath { get; set; } = "";
    public bool Onboarded { get; set; }

    // 会话级覆盖（命令行 --interval），不落盘
    public static int? SessionInterval { get; set; }

    public bool HasBinding => !string.IsNullOrEmpty(BoundGameProcess) || !string.IsNullOrEmpty(BoundGamePath);
    public int IntervalEffective
    {
        get
        {
            if (SessionInterval is int s) return Math.Clamp(s, 5, 600);
            return Math.Clamp(Interval, 15, 300);
        }
    }

    public string StyleDescription => NotifyStyle switch
    {
        "alert" => L10n.T("弹窗", "Panel"),
        "both" => L10n.T("横幅+弹窗", "Banner + Panel"),
        _ => L10n.T("横幅", "Banner"),
    };

    public static string ConfigDir { get; set; } = DefaultConfigDir();
    public static string ConfigPath => System.IO.Path.Combine(ConfigDir, "config.json");

    static string DefaultConfigDir()
    {
        string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        if (string.IsNullOrEmpty(appData)) appData = System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "AppData", "Roaming");
        return System.IO.Path.Combine(appData, "ZZZQueueMonitor");
    }

    public static void Load()
    {
        try
        {
            if (System.IO.File.Exists(ConfigPath))
            {
                var loaded = System.Text.Json.JsonSerializer.Deserialize<Settings>(System.IO.File.ReadAllText(ConfigPath, Encoding.UTF8));
                if (loaded != null) { loaded.Clamp(); Current = loaded; }
            }
        }
        catch { Current = new Settings(); }
        Current.Clamp();
    }

    public void Clamp()
    {
        Interval = Math.Clamp(Interval, 15, 300);
        NearAlertCount = Math.Clamp(NearAlertCount, 1, 99);
        FastThreshold = Math.Clamp(FastThreshold, 1, 99);
        FastInterval = Math.Clamp(FastInterval, 5, 120);
        if (NotifyStyle != "banner" && NotifyStyle != "alert" && NotifyStyle != "both") NotifyStyle = "banner";
        if (Language != "auto" && Language != "zh" && Language != "en") Language = "auto";
        if (OcrEngine != "auto" && OcrEngine != "winrt" && OcrEngine != "tesseract") OcrEngine = "auto";
    }

    public void Save()
    {
        try
        {
            Clamp();
            System.IO.Directory.CreateDirectory(ConfigDir);
            var json = System.Text.Json.JsonSerializer.Serialize(this, new System.Text.Json.JsonSerializerOptions { WriteIndented = true });
            System.IO.File.WriteAllText(ConfigPath, json, Encoding.UTF8);
        }
        catch { /* 配置写失败不影响监控 */ }
    }

    public void SaveGameBinding(string name, string processName, string exePath)
    {
        BoundGameName = name;
        BoundGameProcess = processName;
        BoundGamePath = exePath;
        Onboarded = true;
        Save();
    }
}
