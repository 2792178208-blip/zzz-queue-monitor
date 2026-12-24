// MainForm.cs · 主界面（状态仪表盘 + 实时日志 + 快捷操作）+ 托盘图标 + 跟随游戏的协调器

using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace ZZZQueueMonitor;

public sealed class MainForm : Form
{
    public static MainForm? Instance;
    public static Icon AppIcon = SystemIcons.Application;

    static readonly Color Bg = Color.FromArgb(243, 245, 249);
    static readonly Color Card = Color.White;
    static readonly Color Accent = Color.FromArgb(47, 125, 87);
    static readonly Color TextMain = Color.FromArgb(24, 32, 46);
    static readonly Color TextSub = Color.FromArgb(91, 102, 118);
    static readonly Color Line = Color.FromArgb(224, 229, 236);

    public MonitorEngine Engine { get; }
    readonly bool startHidden;
    bool exiting, followedByWatchdog, trayHintShown;
    BindingForm? bindingForm;
    SettingsForm? settingsForm;

    Label statusLabel = null!, detailLabel = null!, bindingLabel = null!, footerLabel = null!;
    Button btnCheck = null!, btnBind = null!, btnSettings = null!, btnTest = null!, btnLog = null!;
    TextBox logBox = null!;
    NotifyIcon tray = null!;
    ContextMenuStrip trayMenu = null!;
    ToolStripMenuItem miShow = null!, miCheck = null!, miSettings = null!, miBind = null!, miTest = null!, miExit = null!, miHeader = null!;
    System.Windows.Forms.Timer followTimer = null!;

    public MainForm(bool startHidden)
    {
        this.startHidden = startHidden;
        Instance = this;
        Engine = new MonitorEngine();

        Text = L10n.T("云·绝区零 排队监控", "ZZZ Cloud Queue Monitor");
        ClientSize = new Size(880, 644);
        MinimumSize = new Size(900, 700);
        StartPosition = FormStartPosition.CenterScreen;
        BackColor = Bg;
        Font = new Font("Microsoft YaHei UI", 9.5f);
        Icon = AppIcon;
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;

        BuildUi();
        BuildTray();
        BuildMenu();

        Engine.StatusChanged += st => App.Post(() => ApplyStatus(st));
        Log.LineAppended += line => App.Post(() => AppendLogLine(line));
        foreach (var l in Log.Tail(200)) AppendLogLine(l);

        Shown += (_, _) =>
        {
            if (startHidden)
            {
                ShowInTaskbar = false;
                Hide();
            }
            StartCoordinator();
        };
    }

    void BuildUi()
    {
        // —— 顶栏 ——
        var header = new Panel { Dock = DockStyle.Top, Height = 74, BackColor = Card };
        header.Paint += (_, e) =>
        {
            using var pen = new Pen(Line);
            e.Graphics.DrawLine(pen, 0, header.Height - 1, header.Width, header.Height - 1);
        };
        var pic = new PictureBox { Left = 20, Top = 15, Width = 44, Height = 44, SizeMode = PictureBoxSizeMode.Zoom, Image = AppIcon.ToBitmap() };
        var title = new Label { Text = L10n.T("云·绝区零 排队监控", "ZZZ Cloud Queue Monitor"), Left = 78, Top = 13, AutoSize = true, Font = new Font("Microsoft YaHei UI", 15f, FontStyle.Bold), ForeColor = TextMain, BackColor = Card };
        var sub = new Label { Text = L10n.T("Windows 版 · 后台识别排队窗口，快到号 / 进入游戏时提醒，不抢焦点", "Windows edition · watches the queue in the background and alerts you — never steals focus"), Left = 80, Top = 45, AutoSize = true, Font = new Font("Microsoft YaHei UI", 9f), ForeColor = TextSub, BackColor = Card };
        header.Controls.AddRange(new Control[] { pic, title, sub });
        Controls.Add(header);

        // —— 状态卡 ——
        var card = new Panel { Left = 20, Top = 88, Width = 840, Height = 108, BackColor = Card, BorderStyle = BorderStyle.FixedSingle };
        var cap = new Label { Text = L10n.T("当前状态", "Current status"), Left = 20, Top = 12, AutoSize = true, Font = new Font("Microsoft YaHei UI", 8.5f), ForeColor = TextSub, BackColor = Card };
        statusLabel = new Label { Text = L10n.T("准备中…", "Starting…"), Left = 20, Top = 32, Width = 796, Height = 38, AutoEllipsis = true, Font = new Font("Microsoft YaHei UI", 17f, FontStyle.Bold), ForeColor = TextMain, BackColor = Card };
        detailLabel = new Label { Text = "", Left = 22, Top = 76, Width = 794, Height = 22, AutoEllipsis = true, Font = new Font("Microsoft YaHei UI", 9.5f), ForeColor = TextSub, BackColor = Card };
        card.Controls.AddRange(new Control[] { cap, statusLabel, detailLabel });
        Controls.Add(card);

        // —— 绑定行 ——
        var bindPanel = new Panel { Left = 20, Top = 206, Width = 840, Height = 46, BackColor = Color.FromArgb(233, 243, 238) };
        bindingLabel = new Label { Text = "", Left = 16, Top = 13, Width = 690, Height = 22, AutoEllipsis = true, Font = new Font("Microsoft YaHei UI", 9.5f), ForeColor = Color.FromArgb(32, 84, 60), BackColor = bindPanel.BackColor };
        btnBind = MakeButton(L10n.T("绑定游戏…", "Bind game…"), 112, 32, false);
        btnBind.Left = bindPanel.Width - btnBind.Width - 10; btnBind.Top = 7;
        btnBind.Anchor = AnchorStyles.Right | AnchorStyles.Top;
        btnBind.Click += (_, _) => OpenBinding();
        bindPanel.Controls.AddRange(new Control[] { bindingLabel, btnBind });
        Controls.Add(bindPanel);

        // —— 按钮行 ——
        int bx = 20, by = 264, bh = 36;
        btnCheck = MakeButton(L10n.T("立即检查", "Check now"), 112, bh, true);
        btnCheck.Left = bx; btnCheck.Top = by; btnCheck.Click += (_, _) => OnCheckNow();
        btnSettings = MakeButton(L10n.T("设置…", "Settings…"), 100, bh, false);
        btnSettings.Left = bx + 122; btnSettings.Top = by; btnSettings.Click += (_, _) => OpenSettings();
        btnTest = MakeButton(L10n.T("测试提醒", "Test alert"), 100, bh, false);
        btnTest.Left = bx + 232; btnTest.Top = by;
        btnTest.Click += (_, _) => Notifier.Deliver(L10n.T("测试提醒", "Test alert"), L10n.T("这是一条测试提醒 —— 看到它就说明提醒通道正常 ✅", "This is a test alert — if you see it, notifications work ✅"));
        btnLog = MakeButton(L10n.T("打开日志", "Open log"), 100, bh, false);
        btnLog.Left = bx + 342; btnLog.Top = by;
        btnLog.Click += (_, _) => OpenLog();
        Controls.AddRange(new Control[] { btnCheck, btnSettings, btnTest, btnLog });

        // —— 日志 ——
        var logCap = new Label { Text = L10n.T("实时日志", "Live log"), Left = 24, Top = 314, AutoSize = true, Font = new Font("Microsoft YaHei UI", 8.5f), ForeColor = TextSub };
        logBox = new TextBox
        {
            Left = 20, Top = 336, Width = 840, Height = 252,
            Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical,
            BackColor = Card, ForeColor = TextMain, BorderStyle = BorderStyle.FixedSingle,
            Font = new Font("Microsoft YaHei UI", 9f), WordWrap = false,
            Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right | AnchorStyles.Bottom,
        };
        Controls.AddRange(new Control[] { logCap, logBox });

        footerLabel = new Label
        {
            Left = 20, Top = 600, Width = 840, Height = 34, AutoEllipsis = true,
            Font = new Font("Microsoft YaHei UI", 8.5f), ForeColor = TextSub,
            Text = "", Anchor = AnchorStyles.Left | AnchorStyles.Right | AnchorStyles.Bottom,
        };
        Controls.Add(footerLabel);
        RefreshBindingLabel();
        RefreshFooter();
    }

    static Button MakeButton(string text, int w, int h, bool primary)
    {
        var b = new Button
        {
            Text = text, Width = w, Height = h, FlatStyle = FlatStyle.Flat, Cursor = Cursors.Hand,
            Font = new Font("Microsoft YaHei UI", 9.5f, primary ? FontStyle.Bold : FontStyle.Regular),
            BackColor = primary ? Accent : Color.White,
            ForeColor = primary ? Color.White : TextMain,
            UseMnemonic = false,
        };
        b.FlatAppearance.BorderSize = 1;
        b.FlatAppearance.BorderColor = primary ? Accent : Color.FromArgb(200, 207, 216);
        return b;
    }

    void BuildTray()
    {
        tray = new NotifyIcon { Icon = AppIcon, Text = "云·绝区零 排队监控", Visible = true };
        tray.DoubleClick += (_, _) => ShowMain();
        tray.BalloonTipClicked += (_, _) => ShowMain();
    }

    void BuildMenu()
    {
        trayMenu = new ContextMenuStrip();
        miHeader = new ToolStripMenuItem(L10n.T("云·绝区零 排队监控", "ZZZ Cloud Queue Monitor")) { Enabled = false };
        miShow = new ToolStripMenuItem(L10n.T("打开主界面", "Open dashboard"), null, (_, _) => ShowMain());
        miCheck = new ToolStripMenuItem(L10n.T("立即检查", "Check now"), null, (_, _) => OnCheckNow());
        miSettings = new ToolStripMenuItem(L10n.T("设置…", "Settings…"), null, (_, _) => OpenSettings());
        miBind = new ToolStripMenuItem(L10n.T("绑定游戏…", "Bind game…"), null, (_, _) => OpenBinding());
        miTest = new ToolStripMenuItem(L10n.T("测试提醒", "Test alert"), null, (_, _) => Notifier.Deliver(L10n.T("测试提醒", "Test alert"), L10n.T("这是一条测试提醒 —— 看到它就说明提醒通道正常 ✅", "This is a test alert — if you see it, notifications work ✅")));
        miExit = new ToolStripMenuItem(L10n.T("退出", "Exit"), null, (_, _) => ExitApp());
        trayMenu.Items.AddRange(new ToolStripItem[]
        {
            miHeader, new ToolStripSeparator(), miShow, miCheck, new ToolStripSeparator(),
            miSettings, miBind, miTest, new ToolStripSeparator(), miExit,
        });
        tray.ContextMenuStrip = trayMenu;
        foreach (ToolStripItem item in trayMenu.Items) item.Font = new Font("Microsoft YaHei UI", 9.5f);
    }

    public void RefreshBindingLabel()
    {
        var s = Settings.Current;
        if (s.HasBinding)
            bindingLabel.Text = L10n.T($"🎯 已绑定：{s.BoundGameName}（{Path.GetFileNameWithoutExtension(s.BoundGameProcess)}.exe）", $"🎯 Bound: {s.BoundGameName} ({Path.GetFileNameWithoutExtension(s.BoundGameProcess)}.exe)");
        else
            bindingLabel.Text = L10n.T("🎯 尚未绑定游戏 —— 首次启动会弹出绑定向导，也可以点右侧按钮选择正在运行的游戏窗口", "🎯 No game bound yet — the first-run wizard pops up automatically, or use the button on the right to pick a running game window");
    }

    public void RefreshFooter()
    {
        footerLabel.Text = L10n.T($"版本 {Program.Version} · 日志 {Log.LogFile} · {Settings.Current.StyleDescription} · 间隔 {Settings.Current.IntervalEffective}s", $"v{Program.Version} · log {Log.LogFile} · {Settings.Current.StyleDescription} · every {Settings.Current.IntervalEffective}s");
    }

    public void SnapshotPopulate()
    {
        ApplyStatus(new UiStatus
        {
            Status = L10n.T("排队中（前方 341 位 · 预计 >90 分钟）", "Queueing (341 ahead · ETA >90 分钟)"),
            Detail = L10n.T("每 60 秒检查 · 加速 30s · 上次 12:00:01", "every 60s · fast 30s · last 12:00:01"),
            Symbol = "hourglass",
            TrayText = L10n.T("排队中（前方 341 位）", "Queueing (341 ahead)"),
        });
        var samples = new[]
        {
            L10n.T("🎯 已绑定：云·绝区零（CloudGame.exe）", "🎯 Bound: Cloud ZZZ (CloudGame.exe)"),
            L10n.T("监控启动：每 60 秒后台识别一次「绝区零」窗口（不会把游戏带到前台）", "Monitoring every 60s in the background (never brings the game to the front)"),
            L10n.T("🚶 排队中（前方 341 位 · 预计 >90 分钟）｜画面: 排队中… 前方排队人数 341 位 预计等待时间 >90 分钟", "🚶 Queueing (341 ahead · ETA >90 分钟) | screen: 排队中… 前方排队人数 341 位"),
            L10n.T("⚡️ 前方少于 10 位，识别间隔自动加快到 30 秒", "⚡️ Fewer than 10 ahead — polling every 30s"),
            L10n.T("🚶 排队中（前方 7 位 · 预计 4 分钟）｜画面: 前方7人在排 约等4分钟", "🚶 Queueing (7 ahead · ETA 4 分钟)"),
            L10n.T("⏰ 临近提醒：前方 4 位（阈值：少于 5 位），已发送", "⏰ Near-turn alert: 4 ahead (threshold: <5), sent"),
            L10n.T("🔔 排队界面消失 → 已发「进入游戏」提醒（登录界面）", "🔔 Queue screen gone → sent “entering the game” alert (login screen)"),
            L10n.T("🎉 排队成功，已进入游戏！提醒已发送。", "🎉 Queue complete, game entered! Alert sent."),
        };
        logBox.Text = string.Join("\r\n", samples);
        logBox.SelectionStart = 0;
    }

    void ApplyStatus(UiStatus st)
    {
        if (IsDisposed) return;
        statusLabel.Text = st.Status;
        detailLabel.Text = st.Detail;
        statusLabel.ForeColor = st.Symbol switch
        {
            "hourglass" => Color.FromArgb(180, 100, 10),
            "game" => Accent,
            "warning" => Color.FromArgb(185, 40, 40),
            "home" => Color.FromArgb(37, 99, 235),
            _ => TextSub,
        };
        string tip = st.TrayText.Length == 0 ? "云·绝区零 排队监控" : st.TrayText;
        if (tip.Length > 63) tip = tip.Substring(0, 63);
        try { tray.Text = tip; } catch { }
        if (miHeader != null) miHeader.Text = tip;
        RefreshFooter();
    }

    void AppendLogLine(string line)
    {
        if (IsDisposed || logBox == null) return;
        var tail = Log.Tail(260);
        logBox.Text = string.Join("\r\n", tail);
        logBox.SelectionStart = logBox.TextLength;
        logBox.ScrollToCaret();
    }

    void StartCoordinator()
    {
        if (Program.SnapshotMode) return;   // 离屏快照只渲染界面，不启动真实监控（否则后台 tick 会覆盖示例状态）
        followTimer = new System.Windows.Forms.Timer { Interval = 3000 };
        followTimer.Tick += (_, _) => FollowTick();
        followTimer.Start();
        FollowTick(initial: true);
    }

    /// <summary>跟随游戏：游戏启动 → 自动监控，退出 → 停止监控（看门狗逻辑的单进程版）。</summary>
    public void FollowTick(bool initial = false)
    {
        var s = Settings.Current;
        if (s.FollowGame && s.HasBinding)
        {
            bool gameRunning = Win32.IsGameProcessRunning(s);
            if (gameRunning && !Engine.IsRunning)
            {
                Log.Write(L10n.T("🎮 检测到云·绝区零已启动 → 开始监控", "🎮 Cloud ZZZ is running → starting monitor"));
                followedByWatchdog = true;
                Engine.Start();
            }
            else if (!gameRunning && Engine.IsRunning && followedByWatchdog)
            {
                Log.Write(L10n.T("👋 云·绝区零已退出 → 停止监控，等待下次启动", "👋 Cloud ZZZ exited → monitor stopped, waiting for next launch"));
                Engine.StopNow();
                followedByWatchdog = false;
                ApplyStatus(WaitingStatus());
            }
            else if (initial && !gameRunning)
            {
                ApplyStatus(WaitingStatus());
            }
        }
        else
        {
            if (!Engine.IsRunning) Engine.Start();
        }
    }

    UiStatus WaitingStatus() => new()
    {
        Status = L10n.T("等待云·绝区零启动…", "Waiting for Cloud ZZZ to launch…"),
        Detail = L10n.T("已开启「跟随游戏」：游戏打开后自动开始监控，退出后自动停止", "Follow game is on: monitoring starts and stops together with the game"),
        Symbol = "home",
        TrayText = L10n.T("等待云·绝区零启动…", "Waiting for Cloud ZZZ…"),
    };

    void OnCheckNow()
    {
        var s = Settings.Current;
        if (s.FollowGame && s.HasBinding && !Engine.IsRunning)
        {
            if (Win32.IsGameProcessRunning(s)) { followedByWatchdog = true; Engine.Start(); }
            else
            {
                // 用户手动要求检查：临时启动一轮监控（不视为看门狗拉起）
                followedByWatchdog = false;
                Engine.Start();
                Engine.RequestCheckNow();
                return;
            }
        }
        Engine.RequestCheckNow();
    }

    public void OpenSettings()
    {
        if (settingsForm != null && !settingsForm.IsDisposed) { settingsForm.Activate(); return; }
        settingsForm = new SettingsForm();
        settingsForm.FormClosed += (_, _) => { settingsForm = null; RefreshBindingLabel(); RefreshFooter(); };
        settingsForm.Show(this);
    }

    public void OpenBinding()
    {
        if (bindingForm != null && !bindingForm.IsDisposed) { bindingForm.Activate(); return; }
        bindingForm = new BindingForm();
        bindingForm.FormClosed += (_, _) =>
        {
            bindingForm = null;
            RefreshBindingLabel();
            if (Settings.Current.FollowGame && Settings.Current.HasBinding)
            {
                Engine.StopNow();
                followedByWatchdog = false;
            }
            FollowTick(initial: true);
        };
        bindingForm.Show(this);
    }

    void OpenLog()
    {
        try { Process.Start(new ProcessStartInfo(Log.LogFile) { UseShellExecute = true }); }
        catch (Exception ex) { MessageBox.Show(this, ex.Message, "日志", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
    }

    public void ShowMain()
    {
        Show();
        ShowInTaskbar = true;
        if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
        Activate();
        BringToFront();
    }

    void HideToTray()
    {
        Hide();
        ShowInTaskbar = false;
        if (!trayHintShown)
        {
            trayHintShown = true;
            try { tray.ShowBalloonTip(3000, L10n.T("仍在后台运行", "Still running"), L10n.T("云·绝区零 排队监控已最小化到托盘，右键托盘图标可打开主界面或退出。", "Minimized to the tray; right-click the tray icon to open or exit."), ToolTipIcon.Info); } catch { }
        }
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        if (!exiting && e.CloseReason == CloseReason.UserClosing)
        {
            e.Cancel = true;
            HideToTray();
            return;
        }
        base.OnFormClosing(e);
    }

    public void ExitApp()
    {
        exiting = true;
        try { followTimer?.Stop(); } catch { }
        try { Engine.StopNow(); } catch { }
        try { AlertManager.CloseAll(); } catch { }
        try { tray.Visible = false; tray.Dispose(); } catch { }
        Close();
        Application.Exit();
    }

    protected override void OnFormClosed(FormClosedEventArgs e)
    {
        if (Instance == this) Instance = null;
        base.OnFormClosed(e);
    }
}
