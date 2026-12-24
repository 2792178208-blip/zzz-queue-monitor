// MonitorEngine.cs · 监控主循环（状态机逐条移植自 macOS 版 Monitor，抓图/OCR/守护换成 Windows 实现）

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Threading;
using System.Threading.Tasks;

namespace ZZZQueueMonitor;

public sealed class UiStatus
{
    public string Status = "";
    public string Detail = "";
    public string Symbol = "…";
    public string TrayText = "";
    public override string ToString() => $"{Status} | {Detail}";
}

public sealed class MonitorEngine
{
    static Settings S => Settings.Current;

    public bool OnceMode;
    public string? WindowFilterOverride;
    public int? SimulateCount;
    /// <summary>调试/测试：跳过真实抓图，直接用该图片文件作为本轮截图（--capture-file）。</summary>
    public string? CaptureFileOverride;
    /// <summary>回放测试：按顺序为每一轮提供截图文件（最后一张重复使用），配合 MaxTicks 自动退出。</summary>
    public List<string>? CaptureSequence;
    public int MaxTicks;
    int seqIndex;

    public event Action<UiStatus>? StatusChanged;

    CancellationTokenSource? cts;
    Task? loopTask;
    readonly AutoResetEvent wakeEvent = new(false);
    int checkNowFlag;
    volatile bool running;
    volatile bool dormant;

    // —— 状态机字段（与 macOS 版同名）——
    bool seenQueue, notified, confirming, minimizedWarned, nearNotified, networkNotified, fastModeLogged;
    bool layoutWarned, abortNotified;
    int confirmHits, nearLowHits, gameTextHits, noQueueGameHits, captureFailStreak;
    DateTime confirmDeadline = DateTime.MaxValue;
    int? lastCount;
    string? lastETA;
    DateTime? queueGoneSince, postQueueDeadline, guardAlertAt;
    byte[]? lastGray;
    IntPtr guardWindow;
    uint guardPid;
    GuardEpisode guardEpisode = new();
    readonly object guardGate = new();
    bool guardHidden, guardSuspended;

    public DateTime lastCheckAt { get; private set; }
    public UiStatus LastStatus { get; private set; } = new();
    public string LastOcrProvider { get; private set; } = "";
    public int LastCount { get; private set; } = -1;
    public string? LastEta { get; private set; }
    public ScreenState LastState { get; private set; } = ScreenState.Unreadable;
    public int Ticks { get; private set; }

    public bool IsRunning => running;
    public Task? LoopTask => loopTask;
    public async Task WaitAsync() { var t = loopTask; if (t != null) { try { await t; } catch { } } }
    public bool IsDormant => dormant;

    public int EffectiveInterval()
    {
        int baseIv = S.IntervalEffective;
        if (!seenQueue || notified) return baseIv;
        return Parser.AcceleratedInterval(baseIv, S.FastThreshold, S.FastInterval, S.FastEnabled, lastCount);
    }

    public string CurrentDetailText()
    {
        int baseIv = S.IntervalEffective;
        int actual = EffectiveInterval();
        string speed = actual < baseIv ? L10n.T($" · 加速 {actual}s", $" · fast {actual}s") : "";
        string last = lastCheckAt == default ? "—" : lastCheckAt.ToString("HH:mm:ss");
        bool h, s;
        lock (guardGate) { h = guardHidden; s = guardSuspended; }
        string guardText = "";
        if (s) guardText = L10n.T(" · 游戏窗口无响应 ⚠️", " · game window not responding ⚠️");
        else if (h) guardText = L10n.T(" · 游戏窗口不在桌面", " · game window off-screen");
        return L10n.T($"每 {baseIv} 秒检查{speed} · 上次 {last}", $"every {baseIv}s{speed} · last {last}") + guardText;
    }

    public void RequestCheckNow()
    {
        Interlocked.Exchange(ref checkNowFlag, 1);
        try { wakeEvent.Set(); } catch { }
    }

    public void Start()
    {
        if (running) return;
        running = true;
        cts = new CancellationTokenSource();
        var ct = cts.Token;
        loopTask = Task.Run(() => RunAsync(ct));
    }

    /// <summary>同步停止（UI 线程退出时用，避免等待异步循环造成死锁）。</summary>
    public void StopNow()
    {
        running = false;
        try { cts?.Cancel(); } catch { }
        try { wakeEvent.Set(); } catch { }
        Win32.KeepSystemAwake(false);
    }

    /// <summary>设置变更后立即生效：刷新首页第二行、应用电源策略。</summary>
    public void OnSettingsChanged()
    {
        if (!running) return;
        Win32.KeepSystemAwake(S.KeepAwake);
        PublishStatusOnly();
    }

    public async Task StopAsync()
    {
        if (!running) return;
        running = false;
        try { cts?.Cancel(); } catch { }
        try { wakeEvent.Set(); } catch { }
        var lt = loopTask;
        loopTask = null;
        if (lt != null)
        {
            try { await Task.WhenAny(lt, Task.Delay(5000)); } catch { }
        }
        Win32.KeepSystemAwake(false);
    }

    async Task RunAsync(CancellationToken ct)
    {
        Log.Write(L10n.T($"监控启动：每 {S.IntervalEffective} 秒后台识别一次「{WindowFilterOverride ?? "绝区零"}」窗口（不会把游戏带到前台）",
                         $"Monitoring every {S.IntervalEffective}s in the background (never brings the game to the front)"));
        if (S.HasBinding)
            Log.Write(L10n.T($"🎯 绑定应用：{S.BoundGameName}（{S.BoundGameProcess}.exe）→ 只跟随并识别这个应用",
                             $"🎯 Bound app: {S.BoundGameName} ({S.BoundGameProcess}.exe) → following this app only"));
        OcrService.Prewarm();
        while (!ct.IsCancellationRequested)
        {
            nextDelayOverride = null;
            // 休眠 = 游戏运行期间不截图/OCR，只等「立即检查」唤醒；回放测试（CaptureSequence）例外，
            // 仍按脚本逐张喂图，并在达到 MaxTicks 后退出，避免回放进程永远停在休眠循环里。
            if (dormant && CaptureSequence == null)
            {
                if (MaxTicks > 0 && Ticks >= MaxTicks) break;
                if (await SleepInterruptible(2, ct))
                {
                    Log.Write(L10n.T("💤 休眠中被手动唤醒，执行一轮识别…", "💤 Woken from dormancy, running one check…"));
                    await TickAsync(ct);
                }
                continue;
            }
            await TickAsync(ct);
            if (ct.IsCancellationRequested) break;
            if (MaxTicks > 0 && Ticks >= MaxTicks) break;
            double sleepSec = nextDelayOverride ?? (confirming ? 5 : EffectiveInterval());
            await SleepInterruptible(sleepSec, ct);
        }
        running = false;
        Win32.KeepSystemAwake(false);
    }

    double? nextDelayOverride;

    /// <summary>可被「立即检查」打断的睡眠；返回 true 表示被立即检查唤醒。期间每 2 秒做一次后台守护轮询。</summary>
    async Task<bool> SleepInterruptible(double sec, CancellationToken ct)
    {
        var deadline = Stopwatch.StartNew();
        double sincePoll = 10;
        while (true)
        {
            if (ct.IsCancellationRequested) return false;
            if (Interlocked.Exchange(ref checkNowFlag, 0) == 1) return true;
            double remaining = sec - deadline.Elapsed.TotalSeconds;
            if (remaining <= 0) return false;
            if (sincePoll >= 2)
            {
                sincePoll = 0;
                try { GuardPoll(); } catch { }
            }
            int waitMs = (int)Math.Min(remaining * 1000, 250);
            if (waitMs < 1) waitMs = 1;
            if (wakeEvent.WaitOne(waitMs)) { try { wakeEvent.Reset(); } catch { } }
            sincePoll += waitMs / 1000.0;
            await Task.Yield();
        }
    }

    // ===== 后台守护（只读窗口可见性 / 进程是否响应）=====
    void GuardPoll()
    {
        IntPtr gw; uint gp;
        lock (guardGate) { gw = guardWindow; gp = guardPid; }
        if (!S.GuardEnabled || !seenQueue || notified || dormant || confirming || gw == IntPtr.Zero || gp == 0)
        {
            bool was;
            lock (guardGate) { was = guardHidden || guardSuspended; guardHidden = false; guardSuspended = false; }
            if (was) PublishStatusOnly();
            return;
        }
        bool wasSusp, wasHidden;
        lock (guardGate) { wasSusp = guardSuspended; wasHidden = guardHidden; }
        bool visible = Win32.IsWindowOnScreen(gw);
        bool suspended = Win32.IsProcessHung(gp);
        var ev = guardEpisode.Poll(visible, suspended, DateTime.UtcNow);
        bool changed;
        lock (guardGate)
        {
            changed = wasHidden != !visible || wasSusp != suspended;
            guardHidden = !visible;
            guardSuspended = suspended;
        }
        if (changed) PublishStatusOnly();
        string tail = lastCount.HasValue ? L10n.T($"（最后：前方 {lastCount} 位）", $" (last seen: {lastCount} ahead)") : "";
        switch (ev)
        {
            case GuardEvent.Suspended:
                guardAlertAt = DateTime.UtcNow;
                Log.Write(L10n.T($"⛔ 后台守护：游戏窗口无响应，排队可能中断{tail}——请查看游戏窗口，必要时重新连接（本次只提醒这一次）",
                                 $"⛔ Guard: the game window is not responding; the queue may abort{tail} — check the window (alerted once for this episode)"));
                Notifier.Deliver(L10n.T("云·绝区零 窗口无响应 ⛔", "ZZZ Cloud · Window not responding ⛔"),
                    L10n.T("游戏窗口已无响应，云游戏连接可能中断。请尽快查看游戏窗口，必要时重新连接。",
                           "The game window is not responding; the cloud session may drop. Check the window and reconnect if needed.") + tail);
                break;
            case GuardEvent.Invisible:
                Log.Write(L10n.T("⚠️ 后台守护：游戏窗口不在桌面（最小化 / 被隐藏）已 20 秒 → 云游戏可能被降速或暂停（已静音提示一次）",
                                 "⚠️ Guard: the game window has been minimized/hidden for 20s → the cloud session may be throttled or paused (silent heads-up shown once)"));
                Notifier.ShowSilent(L10n.T("云·绝区零 窗口不在桌面 ⚠️", "ZZZ Cloud · Window off-screen ⚠️"),
                    L10n.T("游戏窗口已被最小化或隐藏，云游戏可能会暂停、排队可能中断。把窗口恢复到桌面即可，被其他窗口盖住没关系。",
                           "The game window is minimized or hidden; the cloud session may pause and the queue may abort. Restore it to the desktop — it is fine if other windows cover it."));
                break;
        }
        if (wasSusp && visible && !suspended)
        {
            AlertManager.DismissByTitlePrefix(new[] { "云·绝区零 窗口无响应", "ZZZ Cloud · Window not responding" });
        }
    }

    // ===== 一轮识别 =====
    public async Task TickAsync(CancellationToken ct = default)
    {
        Ticks++;
        lastCheckAt = DateTime.Now;
        if (S.KeepAwake) Win32.KeepSystemAwake(true);

        var win = Win32.FindGameWindow(S, WindowFilterOverride);
        if (win == null)
        {
            lastGray = null;
            Log.Write(L10n.T($"未找到匹配的「绝区零」窗口，稍后重试…（可见窗口：{VisibleSummary()}）",
                             $"No window matching the game yet, will retry… (visible windows: {VisibleSummary()})"));
            seenQueue = false;
            confirming = false;
            nextDelayOverride = 10;
            lock (guardGate) { guardWindow = IntPtr.Zero; guardPid = 0; }
            guardEpisode.Reset();
            LastState = ScreenState.Unreadable;
            Publish(L10n.T("未找到游戏窗口（每 10 秒重试）", "Game window not found (retrying every 10s)"),
                L10n.T("打开云·绝区零后自动开始；也可以在「绑定游戏…」里指定", "Starts automatically once the game is open; or pick it in “Bind game…”"),
                "xmark");
            return;
        }

        // 后台守护跟踪的就是这个窗口 / 进程
        lock (guardGate) { guardWindow = win.Handle; guardPid = win.Pid; }

        if (!win.IsOnScreen)
        {
            if (!minimizedWarned)
            {
                minimizedWarned = true;
                Log.Write(L10n.T("⚠️ 游戏窗口不在桌面（最小化 / 被隐藏）→ 暂停截图，由后台守护提醒",
                                 "⚠️ Game window is off-screen (minimized / hidden) → capture paused; the background guard takes over"));
            }
            lastGray = null;
            if (confirming) { confirming = false; confirmHits = 0; gameTextHits = 0; }
            nextDelayOverride = 10;
            Publish(L10n.T("游戏窗口不在桌面（恢复后继续识别）", "Game window is off-screen (resumes when restored)"), CurrentDetailText(), "warning");
            return;
        }
        minimizedWarned = false;

        // —— 截图（带超时；诊断模式可指定图片文件）——
        var swCapture = Stopwatch.StartNew();
        var capFile = CaptureFileOverride ?? Environment.GetEnvironmentVariable("ZZZ_CAPTURE_FILE");
        if (CaptureSequence != null && CaptureSequence.Count > 0)
            capFile = CaptureSequence[Math.Min(seqIndex++, CaptureSequence.Count - 1)];
        Bitmap? img;
        if (!string.IsNullOrEmpty(capFile) && File.Exists(capFile))
        {
            img = new Bitmap(capFile);
        }
        else
        {
            var captureTask = Task.Run(() => Win32.CaptureWindow(win.Handle, confirming, out _));
            var finished = await Task.WhenAny(captureTask, Task.Delay(12000));
            img = finished == captureTask ? captureTask.Result : null;
        }
        if (img == null)
        {
            captureFailStreak++;
            nextDelayOverride = 10;
            if (captureFailStreak == 1 || captureFailStreak % 6 == 0)
                Log.Write(L10n.T($"⚠️ 截图超时/失败 → 已跳过本轮，稍后重试" + (captureFailStreak > 1 ? $"（已连续失败 {captureFailStreak} 次）" : ""),
                                 $"⚠️ Capture timed out/failed → skipped this round, retrying" + (captureFailStreak > 1 ? $" ({captureFailStreak} in a row)" : "")));
            Publish(L10n.T("截图超时/失败，重试中", "Capture timed out or failed, retrying"),
                L10n.T("已自动跳过本轮，稍后重试", "Skipped this round, will retry"), "warning");
            return;
        }
        if (captureFailStreak >= 6)
            Log.Write(L10n.T($"✅ 截图恢复（此前连续失败 {captureFailStreak} 次）", $"✅ Capture recovered (after {captureFailStreak} failures)"));
        captureFailStreak = 0;
        long captureMs = swCapture.ElapsedMilliseconds;

        byte[]? gray = null;
        try { gray = GrayBytes(img); } catch { }

        // —— OCR（带超时）——
        var swOcr = Stopwatch.StartNew();
        var ocrTask = Task.Run(() => OcrService.Recognize(img));
        var ocrDone = await Task.WhenAny(ocrTask, Task.Delay(20000));
        OcrOutcome? ocr = ocrDone == ocrTask ? ocrTask.Result : null;
        long ocrMs = swOcr.ElapsedMilliseconds;
        string text = ocr?.Text ?? "";
        var obs = ocr?.Items ?? new List<OcrItem>();
        LastOcrProvider = ocr?.Provider ?? "none";
        string timing = L10n.T($"｜截图 {captureMs}ms · OCR {ocrMs}ms", $" | capture {captureMs}ms · OCR {ocrMs}ms")
                        + (confirming ? L10n.T(" · 确认高清", " · hi-res confirm") : "")
                        + $" · {LastOcrProvider}";

        var state = Parser.Classify(text);
        LastState = state;
        bool strongGame = state == ScreenState.Game && Parser.ContainsAny(text, Parser.GameStrongKeywords);
        var gone = Parser.QueueGoneDecision(seenQueue, notified, state, queueGoneSince, DateTime.UtcNow);

        if (state == ScreenState.Queueing)
        {
            queueGoneSince = null;
        }
        else if (gone.Start)
        {
            queueGoneSince = DateTime.UtcNow;
            nextDelayOverride = 2;
            Log.Write(L10n.T("👀 排队页面消失，2 秒后复检…", "👀 Queue screen is gone — rechecking in 2s…"));
        }
        else if (gone.Fire)
        {
            notified = true;
            queueGoneSince = null;
            string tail = lastCount.HasValue ? L10n.T($"（最后：前方 {lastCount} 位）", $" (last seen: {lastCount} ahead)") : "";
            string? netHit = Parser.NetworkPrompt(text);
            var kind = Parser.QueueGoneKind(strongGame, netHit);
            string title, msg, why;
            switch (kind.Kind)
            {
                case QueueGoneAlertKind.LoginScreen:
                    title = L10n.T("云·绝区零 排队结束，已到登录界面 🎮", "ZZZ Cloud · Queue finished — at the login screen 🎮");
                    msg = L10n.T("排队界面已消失，已检测到游戏登录界面，快去登录吧！", "The queue screen is gone and the game login screen is detected — go log in!");
                    why = "登录界面";
                    break;
                case QueueGoneAlertKind.NetworkPrompt:
                    title = L10n.T("云·绝区零 排队结束，游戏提示网络异常 ⚠️", "ZZZ Cloud · Queue finished, but the game shows a network alert ⚠️");
                    msg = L10n.T($"排队界面已消失（排队已结束），但画面出现「{kind.Hit}」。请查看游戏窗口，通常重新连接即可进入游戏。",
                                $"The queue screen is gone (the queue finished), but the game shows \"{kind.Hit}\". Check the game window — reconnecting usually takes you in.");
                    why = "网络提示：" + kind.Hit;
                    break;
                default:
                    title = L10n.T("云·绝区零 排队结束，正在进入游戏 🎮", "ZZZ Cloud · Queue finished — entering the game 🎮");
                    msg = L10n.T("已检测不到排队界面（排队已结束），正在进入游戏，请查看游戏窗口。", "The queue screen is no longer detected (the queue finished) — entering the game; check the game window.");
                    why = "画面变化";
                    break;
            }
            Notifier.Deliver(title, msg + tail);
            Log.Write(L10n.T($"🔔 排队界面消失 → 已发「进入游戏」提醒（{why}）", $"🔔 Queue screen gone → sent “entering the game” alert ({why})"));
        }
        else if (queueGoneSince != null && state != ScreenState.Queueing && state != ScreenState.QueueAborted)
        {
            nextDelayOverride = 2;   // 还没到判定时间（例如读不到文字需 4 秒）→ 保持 2 秒复检
        }

        // 排队页仍在时的网络提示（单独提示一次）
        if (state == ScreenState.Queueing && seenQueue && !networkNotified)
        {
            var hit = Parser.NetworkPrompt(text);
            if (hit != null)
            {
                networkNotified = true;
                Notifier.Deliver(L10n.T("云·绝区零 网络提示 ⚠️", "ZZZ Cloud · Network alert ⚠️"),
                    L10n.T($"画面出现「{hit}」，请查看游戏窗口。", $"The game shows \"{hit}\" — please check the window."));
                Log.Write(L10n.T($"⚠️ 网络提示：{hit}，已发送", $"⚠️ Network prompt: {hit}, alert sent"));
            }
        }

        int? queueCount = state == ScreenState.Queueing ? Parser.ExtractQueueCount(obs) : null;
        string? queueEta = state == ScreenState.Queueing ? Parser.ExtractQueueEta(obs) : null;
        if (SimulateCount.HasValue && state == ScreenState.Queueing)
        {
            queueCount = SimulateCount;
            Log.Write(L10n.T($"🧪 调试：伪造排队人数为 {SimulateCount} 位（仅用于验证临近提醒）", $"🧪 Debug: faking queue count as {SimulateCount}"));
        }
        LastCount = queueCount ?? -1;
        LastEta = queueEta;

        switch (state)
        {
            case ScreenState.Queueing:
                if (!seenQueue)
                {
                    layoutWarned = false;
                    abortNotified = false;
                    guardAlertAt = null;
                    guardEpisode.Reset();
                    lastCount = null;
                    lastETA = null;
                    nearNotified = false;
                    nearLowHits = 0;
                    networkNotified = false;
                    fastModeLogged = false;
                    gameTextHits = 0;
                    noQueueGameHits = 0;
                    confirming = false;
                    confirmHits = 0;
                    queueGoneSince = null;
                    postQueueDeadline = null;
                }
                lastETA = queueEta;
                if (queueCount == null && !layoutWarned)
                {
                    layoutWarned = true;
                    Log.Write(L10n.T($"⚠️ 识别到排队弹窗，但没读到人数（UI 可能改版）→ 原始 OCR：{Parser.Preview(text, 220)}",
                                     $"⚠️ Queue popup detected but no count found (UI may have changed) → raw OCR: {Parser.Preview(text, 220)}"));
                }
                if (queueCount.HasValue)
                {
                    lastCount = queueCount;
                    int th = S.NearAlertCount;
                    var up = Parser.NearAlertUpdate(queueCount.Value, th, nearLowHits, nearNotified, S.NearAlertEnabled);
                    nearLowHits = up.Hits;
                    if (up.Fire)
                    {
                        nearNotified = true;
                        Notifier.Deliver(L10n.T("云·绝区零 快排到了 ⏳", "ZZZ Cloud · Almost your turn ⏳"),
                            L10n.T($"前方仅剩 {queueCount} 位，准备进游戏吧！", $"Only {queueCount} ahead — get ready!"));
                        Log.Write(L10n.T($"⏰ 临近提醒：前方 {queueCount} 位（阈值：少于 {th} 位），已发送", $"⏰ Near-turn alert: {queueCount} ahead (threshold: <{th}), sent"));
                    }
                    if (queueCount.Value >= th + 5) { nearNotified = false; nearLowHits = 0; }
                }
                seenQueue = true;
                notified = false;
                confirming = false;
                confirmHits = 0;
                noQueueGameHits = 0;
                postQueueDeadline = null;
                dormant = false;
                int actual = EffectiveInterval();
                if (actual < S.IntervalEffective && !fastModeLogged)
                {
                    fastModeLogged = true;
                    Log.Write(L10n.T($"⚡️ 前方少于 {S.FastThreshold} 位，识别间隔自动加快到 {actual} 秒", $"⚡️ Fewer than {S.FastThreshold} ahead — polling every {actual}s"));
                }
                else if (actual >= S.IntervalEffective) fastModeLogged = false;
                Log.Write(L10n.T("🚶 排队中", "🚶 Queueing") + Parser.QueueSummary(queueCount, queueEta)
                          + L10n.T("｜画面: ", " | screen: ") + Parser.Preview(text) + timing);
                break;

            case ScreenState.QueueAborted:
                confirming = false;
                confirmHits = 0;
                gameTextHits = 0;
                noQueueGameHits = 0;
                dormant = false;
                postQueueDeadline = null;
                queueGoneSince = null;
                if (!abortNotified)
                {
                    abortNotified = true;
                    bool alreadyRung = guardAlertAt.HasValue && (DateTime.UtcNow - guardAlertAt.Value).TotalSeconds < 600;
                    string tail = lastCount.HasValue ? L10n.T($"（最后：前方 {lastCount} 位）", $" (last seen: {lastCount} ahead)") : "";
                    var reason = Parser.QueueAbortReasonOf(text);
                    string title, message, why;
                    switch (reason)
                    {
                        case QueueAbortReason.UserExit:
                            title = L10n.T("云·绝区零 已退出排队", "ZZZ Cloud · Queue exited");
                            message = L10n.T("画面显示已退出排队，本次排队结束。", "The screen shows you left the queue; this queue session has ended.");
                            why = "已退出排队";
                            break;
                        case QueueAbortReason.OtherDevice:
                            title = L10n.T("云·绝区零 排队已中止（账号在其他设备排队）", "ZZZ Cloud · Queue aborted (queued on another device)");
                            message = L10n.T("账号已在其他设备开始排队，当前设备已退出排队。", "This account started queueing on another device; this device left the queue.");
                            why = "账号在其他设备开始排队";
                            break;
                        case QueueAbortReason.Full:
                            title = L10n.T("云·绝区零 无法排队（排队人数已满）", "ZZZ Cloud · Cannot queue (queue is full)");
                            message = L10n.T("当前处于游戏高峰期，排队人数已满或等待时间过长，请稍后重试。", "Peak hours: the queue is full or the wait is too long — please try again later.");
                            why = "排队人数已满/等待过长";
                            break;
                        default:
                            title = L10n.T("云·绝区零 排队已中止 ⚠️", "ZZZ Cloud · Queue aborted ⚠️");
                            message = L10n.T("游戏提示「游戏启动失败 / 排队已中止」，需要重新排队。", "The game shows “Launch failed / queue aborted” — please queue again.");
                            why = "游戏启动失败/排队已中止";
                            break;
                    }
                    Log.Write(L10n.T($"🛑 排队中止：识别到「{why}」→ 已提醒{(alreadyRung ? "（挂起时已响过铃，这次静音）" : "")}。{tail}",
                                     $"🛑 Queue aborted: detected “{why}” → alert sent{(alreadyRung ? " (silently — the suspension alert already rang)" : "")}. {tail}"));
                    if (alreadyRung) Notifier.ShowSilent(title, message + tail);
                    else Notifier.Deliver(title, message + tail);
                }
                seenQueue = false;
                notified = false;
                nearNotified = false;
                nearLowHits = 0;
                fastModeLogged = false;
                networkNotified = false;
                break;

            case ScreenState.LauncherHome:
                var act = Parser.PostQueueAction(seenQueue, notified, postQueueDeadline, DateTime.UtcNow);
                if (act.NeedsDeadline)
                {
                    postQueueDeadline = DateTime.UtcNow.AddSeconds(600);
                    Log.Write(L10n.T("排队弹窗消失 → 进入 10 分钟观察期：若进入游戏仍会正常提醒", "Queue popup is gone → 10-minute grace period: entering the game will still alert"));
                }
                else if (act.Expired)
                {
                    seenQueue = false;
                    postQueueDeadline = null;
                    nearNotified = false;
                    nearLowHits = 0;
                    fastModeLogged = false;
                    Log.Write(L10n.T("10 分钟内未进入游戏 → 重新待命", "Not in game after 10 minutes → back to standby"));
                }
                else if (act.KeepQueue)
                {
                    int left = (int)Math.Ceiling((postQueueDeadline.GetValueOrDefault() - DateTime.UtcNow).TotalMinutes);
                    Log.Write(L10n.T($"启动器主页（等待进入游戏，观察期剩余约 {left} 分钟）", $"Launcher home (waiting for the game, about {left} min left in the grace period)"));
                }
                else
                {
                    seenQueue = false;
                    postQueueDeadline = null;
                    nearNotified = false;
                    nearLowHits = 0;
                    fastModeLogged = false;
                    networkNotified = false;
                }
                confirming = false;
                confirmHits = 0;
                gameTextHits = 0;
                noQueueGameHits = 0;
                dormant = false;
                Log.Write("🏠 " + state.Describe() + timing);
                break;

            case ScreenState.Game:
                // 排队界面刚消失、正在等 1 秒门槛复检（queueGoneSince != null）：先不进入「游戏确认 / 排队成功」，
                // 交给上面的 QueueGoneDecision 在下一轮复检时按登录界面 / 网络提示 / 画面变化发「排队结束」提醒。
                if (seenQueue && !notified && queueGoneSince != null)
                {
                    Log.Write(L10n.T("🎮 复检中：画面已不是排队界面，等待确认…", "🎮 Rechecking: screen is no longer the queue, confirming…") + timing);
                }
                else if (seenQueue && !notified)
                {
                    if (!confirming)
                    {
                        confirming = true;
                        confirmHits = 0;
                        gameTextHits = 0;
                        confirmDeadline = DateTime.UtcNow.AddSeconds(180);
                        Log.Write(L10n.T("🔍 首次检测到疑似游戏画面 → 提高识别频率与分辨率（2560px）确认", "🔍 Possible game screen detected → confirming at 2560px with a faster interval"));
                    }
                    gameTextHits = strongGame ? gameTextHits + 1 : 0;
                    bool animated = IsAnimated(gray);
                    if (animated) confirmHits++;
                    if (gameTextHits >= 1 || confirmHits >= 3)
                    {
                        string extra = lastCount.HasValue ? L10n.T($"（最后一次排队：前方 {lastCount} 位）", $" (last seen: {lastCount} ahead)") : "";
                        Notifier.Deliver(L10n.T("云·绝区零 排队成功 🎮", "ZZZ Cloud · Queue complete 🎮"),
                            L10n.T("已进入游戏，快去登录吧！", "You are in — go log in!") + extra);
                        dormant = true;
                        Log.Write(L10n.T($"🎉 排队成功，已进入游戏！提醒已发送（{S.StyleDescription}，{(strongGame ? "登录页特征" : "画面动画")}确认）。",
                                         $"🎉 Queue complete, game entered! Alert sent ({S.StyleDescription}, confirmed by {(strongGame ? "login-screen text" : "frame animation")})."));
                        Log.Write(L10n.T("💤 已休眠：游戏运行期间不再截图与 OCR。", "💤 Dormant: no capture or OCR while in game."));
                        Log.Write(L10n.T("   再次排队 → 点「立即检查」唤醒，或重启游戏自动重新监控。", "   Queue again → click Check now to wake, or relaunch the game to restart monitoring."));
                        notified = true;
                        seenQueue = false;
                        postQueueDeadline = null;
                        queueGoneSince = null;
                        confirming = false;
                        confirmHits = 0;
                        gameTextHits = 0;
                        nearNotified = false;
                        nearLowHits = 0;
                        fastModeLogged = false;
                        networkNotified = false;
                    }
                    else if (DateTime.UtcNow > confirmDeadline)
                    {
                        Log.Write(L10n.T("确认超时，回到常规监控", "Confirmation timed out; back to normal monitoring"));
                        confirming = false;
                        confirmHits = 0;
                        gameTextHits = 0;
                        seenQueue = false;
                    }
                    else
                    {
                        Log.Write(L10n.T($"❓ 疑似进入游戏，确认中 登录页特征 {gameTextHits} · 动画 {confirmHits}/3{timing}",
                                         $"❓ Possible game screen, confirming: login text {gameTextHits} · animation {confirmHits}/3{timing}"));
                    }
                }
                else
                {
                    if (notified)
                    {
                        dormant = true;
                        Log.Write(L10n.T("🎮 仍在游戏中 → 保持休眠（不截图/OCR）", "🎮 Still in game → staying dormant (no capture/OCR)"));
                    }
                    else if (!seenQueue && strongGame && !Parser.LoginPageSignal(text))
                    {
                        noQueueGameHits++;
                        if (noQueueGameHits >= 2)
                        {
                            dormant = true;
                            Log.Write(L10n.T("🎮 已在游戏中（无排队记录）→ 休眠，不再截图/OCR", "🎮 Already in game (no queue seen) → dormant, no capture/OCR"));
                            Log.Write(L10n.T("   点「立即检查」可唤醒重新监控。", "   Click Check now to wake it up again."));
                        }
                        else Log.Write(L10n.T($"🎮 疑似已在游戏中，再确认一次…{timing}", $"🎮 Looks like we are already in game — confirming once more…{timing}"));
                    }
                    else if (!seenQueue && strongGame)
                    {
                        // 登录页 / 进入游戏页（Windows 版打开后先看到米哈游登录页）：不是「已经在游戏中」，不休眠，等用户登录后继续监控排队
                        noQueueGameHits = 0;
                        Log.Write(L10n.T($"🔐 登录页 / 进入游戏页（等待进入游戏，继续监控）{timing}", $"🔐 Login / enter-game page (waiting for the game, still monitoring){timing}"));
                    }
                    else
                    {
                        noQueueGameHits = 0;
                        Log.Write("🎮 " + state.Describe() + L10n.T("（持续监控中）", " (monitoring)") + timing);
                    }
                }
                break;

            default: // Unreadable
                noQueueGameHits = 0;
                if (seenQueue && postQueueDeadline.HasValue && DateTime.UtcNow > postQueueDeadline.Value)
                {
                    seenQueue = false;
                    postQueueDeadline = null;
                    Log.Write(L10n.T("10 分钟内未进入游戏 → 重新待命", "Not in game after 10 minutes → back to standby"));
                }
                Log.Write("…… " + state.Describe() + L10n.T("（启动/加载中？）", " (starting/loading?)") + timing);
                if (confirming && DateTime.UtcNow > confirmDeadline)
                {
                    Log.Write(L10n.T("确认超时，回到常规监控", "Confirmation timed out; back to normal monitoring"));
                    confirming = false;
                    confirmHits = 0;
                    gameTextHits = 0;
                    seenQueue = false;
                }
                break;
        }

        // —— 状态栏 / 托盘文案 ——
        string sym = "questionmark";
        string statusText;
        string detailText = CurrentDetailText();
        switch (state)
        {
            case ScreenState.Queueing:
                sym = "hourglass";
                statusText = L10n.T("排队中", "Queueing") + Parser.QueueSummary(queueCount, queueEta);
                break;
            case ScreenState.QueueAborted:
                sym = "warning";
                statusText = L10n.T("排队已中止 ⚠️", "Queue aborted ⚠️");
                break;
            case ScreenState.LauncherHome:
                sym = "home";
                statusText = state.Describe();
                break;
            case ScreenState.Game:
                sym = "game";
                if (confirming) statusText = L10n.T($"疑似进入游戏，确认中 {confirmHits}/3", $"Confirming game screen {confirmHits}/3");
                else if (notified) statusText = L10n.T("游戏中（已通知 ✅）", "In game (notified ✅)");
                else statusText = state.Describe();
                break;
            default:
                sym = "questionmark";
                statusText = state.Describe();
                break;
        }
        if (dormant)
        {
            statusText = L10n.T("游戏中（监控已休眠 💤）", "In game (monitor asleep 💤)");
            detailText = L10n.T("已停止截图与 OCR · 点「立即检查」唤醒", "Capture and OCR paused · click Check now to wake");
        }
        lastGray = gray;
        Publish(statusText, detailText, sym);
    }

    void PublishStatusOnly() => Publish(LastStatus.Status, CurrentDetailText(), LastStatus.Symbol);

    void Publish(string status, string detail, string symbol)
    {
        var st = new UiStatus { Status = status, Detail = detail, Symbol = symbol };
        st.TrayText = status.Length > 60 ? status.Substring(0, 60) : status;
        LastStatus = st;
        try { StatusChanged?.Invoke(st); } catch { }
    }

    // ===== 画面动/静检测（48×30 灰度缩略图平均差）=====
    static byte[]? GrayBytes(Bitmap img)
    {
        try
        {
            const int w = 48, h = 30;
            using var small = new Bitmap(w, h, System.Drawing.Imaging.PixelFormat.Format24bppRgb);
            using (var g = Graphics.FromImage(small))
            {
                g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBilinear;
                g.DrawImage(img, 0, 0, w, h);
            }
            var buf = new byte[w * h];
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++)
                {
                    var c = small.GetPixel(x, y);
                    buf[y * w + x] = (byte)((c.R * 77 + c.G * 150 + c.B * 29) >> 8);
                }
            return buf;
        }
        catch { return null; }
    }

    bool IsAnimated(byte[]? cur)
    {
        if (cur == null) return false;
        if (lastGray == null) return true;
        var prev = lastGray!;
        if (prev.Length != cur.Length) return true;
        long sum = 0;
        for (int i = 0; i < cur.Length; i++) sum += Math.Abs(cur[i] - prev[i]);
        return (double)sum / cur.Length >= 2.0;
    }

    static string VisibleSummary()
    {
        try
        {
            var wins = Win32.ListWindows(visibleOnly: true);
            var parts = new List<string>();
            int n = 0;
            foreach (var w in wins)
            {
                if (n++ >= 6) break;
                parts.Add($"{w.ProcessName}:「{(w.Title.Length > 16 ? w.Title.Substring(0, 16) + "…" : w.Title)}」");
            }
            return parts.Count == 0 ? "无" : string.Join("，", parts);
        }
        catch { return "?"; }
    }
}
