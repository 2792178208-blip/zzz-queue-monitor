// SettingsForm.cs · 设置窗口（改动即时保存并生效）

using System;
using System.Diagnostics;
using System.Drawing;
using System.Linq;
using System.Windows.Forms;

namespace ZZZQueueMonitor;

public sealed class SettingsForm : Form
{
    bool loading;
    ComboBox cbStyle = null!, cbOcr = null!, cbLang = null!;
    CheckBox chkSound = null!, chkNear = null!, chkFast = null!, chkGuard = null!, chkFollow = null!, chkKeepAwake = null!;
    NumericUpDown numInterval = null!, numNear = null!, numFastTh = null!, numFastIv = null!;
    Label lblBind = null!, lblOcrInfo = null!;
    Button btnApply = null!, btnBind = null!, btnRestart = null!, btnTest = null!;

    static readonly Color TextMain = Color.FromArgb(24, 32, 46);
    static readonly Color TextSub = Color.FromArgb(91, 102, 118);
    static readonly Color Accent = Color.FromArgb(47, 125, 87);

    public SettingsForm()
    {
        Text = L10n.T("设置 · 云·绝区零 排队监控", "Settings · ZZZ Cloud Queue Monitor");
        ClientSize = new Size(720, 612);
        StartPosition = FormStartPosition.CenterParent;
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false; MinimizeBox = false;
        BackColor = Color.FromArgb(248, 249, 252);
        Font = new Font("Microsoft YaHei UI", 9.5f);
        Icon = MainForm.AppIcon;

        var panel = new Panel { Dock = DockStyle.Fill, AutoScroll = true };
        Controls.Add(panel);
        int y = 18;
        const int lx = 24, cx = 232, right = 696;   // 左列标签 / 右列控件 / 右边界

        var labelFont = new Font("Microsoft YaHei UI", 9.5f, FontStyle.Bold);
        var noteFont = new Font("Microsoft YaHei UI", 8.5f);
        var bodyFont = new Font("Microsoft YaHei UI", 9.5f);

        // 按实际换行行数测量高度（Label/CheckBox 的 AutoSize 在部分环境下只按单行算高，会裁掉后续行）
        int WrappedH(string text, Font font, int width) =>
            TextRenderer.MeasureText(text, font, new Size(Math.Max(20, width), 0), TextFormatFlags.WordBreak).Height + 6;

        Label RowLabel(string text, int top) => new()
        {
            Text = text, Left = lx, Top = top + 2, Width = 196, Height = 24,
            Font = labelFont, ForeColor = TextMain, BackColor = panel.BackColor,
        };
        // 说明文字：固定宽度 + 按换行测量高度，绝不被裁切
        Label Note(string text, int left, int top, int maxWidth) => new()
        {
            Text = text, Left = left, Top = top, Width = Math.Max(40, maxWidth), Height = WrappedH(text, noteFont, Math.Max(40, maxWidth)),
            AutoSize = false, Font = noteFont, ForeColor = TextSub, BackColor = panel.BackColor,
        };
        // 长选项：整行宽度 + 自动换行高度
        CheckBox WrapCheck(string text, int top, int maxWidth)
        {
            int h = Math.Max(22, WrappedH(text, bodyFont, maxWidth - 22));
            return new CheckBox { Text = text, Left = cx, Top = top, Width = maxWidth, Height = h, AutoSize = false, BackColor = panel.BackColor };
        }
        Button FlatButton(string text, int left, int top, int width, int height, bool primary) 
        {
            var b = new Button
            {
                Text = text, Left = left, Top = top, Width = width, Height = height,
                FlatStyle = FlatStyle.Flat, BackColor = primary ? Accent : Color.White, ForeColor = primary ? Color.White : TextMain,
                Font = new Font("Microsoft YaHei UI", 9.5f, primary ? FontStyle.Bold : FontStyle.Regular),
                Cursor = Cursors.Hand, UseMnemonic = false,
            };
            b.FlatAppearance.BorderSize = primary ? 0 : 1;
            if (!primary) b.FlatAppearance.BorderColor = Color.FromArgb(200, 207, 216);
            return b;
        }
        void Add(Control c) => panel.Controls.Add(c);

        // 提醒方式
        Add(RowLabel(L10n.T("提醒方式", "Alert style"), y));
        cbStyle = new ComboBox { Left = cx, Top = y - 1, Width = 210, DropDownStyle = ComboBoxStyle.DropDownList };
        cbStyle.Items.AddRange(new object[] { L10n.T("横幅（系统通知）", "Banner (system notification)"), L10n.T("弹窗（置顶浮动窗口）", "Panel (topmost popup)"), L10n.T("横幅 + 弹窗", "Banner + Panel") });
        Add(cbStyle);
        Add(Note(L10n.T("横幅由系统托盘气泡显示；弹窗置顶，点「知道了」或 Esc 关闭", "Banners appear as tray balloons; panels stay on top until dismissed"),
                 cx + 224, y + 2, right - (cx + 224)));
        y += 46;

        // 提示音
        Add(RowLabel(L10n.T("提示音", "Sound"), y));
        chkSound = WrapCheck(L10n.T("提醒时播放提示音", "Play a sound with alerts"), y + 2, right - cx);
        Add(chkSound);
        y += Math.Max(36, chkSound.Height + 12);

        // 识别间隔
        Add(RowLabel(L10n.T("识别间隔", "Check interval"), y));
        numInterval = new NumericUpDown { Left = cx, Top = y - 1, Width = 76, Minimum = 15, Maximum = 300, Increment = 5 };
        Add(numInterval);
        var noteInterval = Note(L10n.T("秒（15–300）", "sec (15–300)"), cx + 84, y + 3, 88);
        Add(noteInterval);
        btnApply = FlatButton(L10n.T("应用更改", "Apply & check now"), cx + 176, y - 3, 156, 30, true);
        btnApply.Click += (_, _) => { SaveAll(); MainForm.Instance?.Engine.RequestCheckNow(); };
        Add(btnApply);
        y += 46;

        // 临近提醒
        Add(RowLabel(L10n.T("临近提醒", "Near-turn alert"), y));
        chkNear = new CheckBox { Text = L10n.T("前方少于", "When fewer than"), Left = cx, Top = y + 2, AutoSize = true, BackColor = panel.BackColor };
        Add(chkNear);
        int nx = cx + chkNear.PreferredSize.Width + 6;
        numNear = new NumericUpDown { Left = nx, Top = y - 1, Width = 60, Minimum = 1, Maximum = 99 };
        Add(numNear);
        var noteNear = Note(L10n.T("位时提醒一次（连续两次确认，同一次排队只提醒一次）", "ahead, alert once (2 consecutive confirmations, once per queue)"),
                 nx + 66, y + 3, right - (nx + 66));
        Add(noteNear);
        y += Math.Max(44, noteNear.Height + 12);

        // 加速识别
        Add(RowLabel(L10n.T("加速识别", "Faster polling"), y));
        chkFast = new CheckBox { Text = L10n.T("前方少于", "When fewer than"), Left = cx, Top = y + 2, AutoSize = true, BackColor = panel.BackColor };
        Add(chkFast);
        int fx = cx + chkFast.PreferredSize.Width + 6;
        numFastTh = new NumericUpDown { Left = fx, Top = y - 1, Width = 56, Minimum = 1, Maximum = 99 };
        Add(numFastTh);
        string s1 = L10n.T("位时，每", "ahead, poll every");
        var noteFast1 = Note(s1, fx + 56 + 6, y + 3, 140);
        Add(noteFast1);
        int fx2 = noteFast1.Left + TextRenderer.MeasureText(s1, noteFont).Width + 6;
        numFastIv = new NumericUpDown { Left = fx2, Top = y - 1, Width = 56, Minimum = 5, Maximum = 120 };
        Add(numFastIv);
        Add(Note(L10n.T("秒识别一次", "sec"), fx2 + 56 + 6, y + 3, 120));
        y += 40;

        // 后台守护（长文案自动换行撑高）
        Add(RowLabel(L10n.T("后台守护", "Background guard"), y));
        chkGuard = WrapCheck(L10n.T("排队时游戏窗口最小化/隐藏 20 秒静音提示，窗口无响应立即提醒", "Silent heads-up after 20s off-screen; instant alert if the window stops responding"), y + 2, right - cx);
        Add(chkGuard);
        y += chkGuard.Height + 14;

        // 跟随游戏
        Add(RowLabel(L10n.T("跟随云·绝区零", "Follow Cloud ZZZ"), y));
        chkFollow = WrapCheck(L10n.T("游戏启动 → 自动开始监控，游戏退出 → 自动停止；并随 Windows 登录自启", "Game starts → monitor starts; game exits → monitor stops; launch at sign-in"), y + 2, right - cx);
        Add(chkFollow);
        y += chkFollow.Height + 14;

        // 防止空闲休眠
        Add(RowLabel(L10n.T("电源", "Power"), y));
        chkKeepAwake = WrapCheck(L10n.T("监控期间阻止系统空闲休眠（合盖仍会睡）", "Keep the system awake while monitoring (closing the lid still sleeps)"), y + 2, right - cx);
        Add(chkKeepAwake);
        y += chkKeepAwake.Height + 14;

        // OCR 引擎
        Add(RowLabel(L10n.T("OCR 引擎", "OCR engine"), y));
        cbOcr = new ComboBox { Left = cx, Top = y - 1, Width = 380, DropDownStyle = ComboBoxStyle.DropDownList };
        cbOcr.Items.AddRange(new object[] { L10n.T("自动（系统 OCR 优先，内置 Tesseract 兜底）", "Auto (system OCR first, built-in Tesseract fallback)"), L10n.T("Windows 系统 OCR", "Windows system OCR"), L10n.T("内置 Tesseract", "Built-in Tesseract") });
        Add(cbOcr);
        // 先填好当前引擎状态再测量高度（空文本测不出换行后的高度）
        lblOcrInfo = Note(L10n.T("当前状态：", "Status: ") + OcrService.Summary, cx, y + 30, right - cx);
        Add(lblOcrInfo);
        y += 30 + lblOcrInfo.Height + 8;

        // 语言
        Add(RowLabel(L10n.T("界面语言", "Language"), y));
        cbLang = new ComboBox { Left = cx, Top = y - 1, Width = 140, DropDownStyle = ComboBoxStyle.DropDownList };
        cbLang.Items.AddRange(new object[] { L10n.T("自动", "Auto"), "中文", "English" });
        Add(cbLang);
        btnRestart = FlatButton(L10n.T("重启应用", "Restart app"), cx + 152, y - 3, 110, 30, false);
        btnRestart.Click += (_, _) => RestartApp();
        Add(btnRestart);
        Add(Note(L10n.T("切换语言后需重启生效", "Restart to apply a new language"), cx + 274, y + 3, right - (cx + 274)));
        y += 46;

        // 游戏绑定
        Add(RowLabel(L10n.T("游戏绑定", "Game binding"), y));
        lblBind = new Label { Left = cx, Top = y + 4, Width = 360, Height = 22, AutoEllipsis = true, ForeColor = TextMain, BackColor = panel.BackColor };
        Add(lblBind);
        btnBind = FlatButton(L10n.T("绑定游戏…", "Bind game…"), right - 110, y - 3, 110, 30, false);
        btnBind.Click += (_, _) => MainForm.Instance?.OpenBinding();
        Add(btnBind);
        y += 46;

        // 测试提醒 / 日志
        btnTest = FlatButton(L10n.T("试一试当前提醒效果", "Preview current alert style"), cx, y, 200, 32, false);
        btnTest.Click += (_, _) =>
        {
            Notifier.Deliver(L10n.T("云·绝区零 快排到了 ⏳", "ZZZ Cloud · Almost your turn ⏳"), L10n.T("前方仅剩 3 位，准备进游戏吧！（测试提醒）", "Only 3 ahead — get ready! (test alert)"));
        };
        Add(btnTest);
        var btnLog = FlatButton(L10n.T("打开日志文件", "Open log file"), cx + 212, y, 140, 32, false);
        btnLog.Click += (_, _) => { try { Process.Start(new ProcessStartInfo(Log.LogFile) { UseShellExecute = true }); } catch { } };
        Add(btnLog);
        y += 46;

        panel.Controls.Add(new Label
        {
            Text = L10n.T($"配置文件：{Settings.ConfigPath}", $"Config file: {Settings.ConfigPath}"),
            Left = lx, Top = y, Width = right - lx, Height = 20, AutoEllipsis = true,
            Font = noteFont, ForeColor = TextSub, BackColor = panel.BackColor,
        });
        // 内容高度随语言/换行自适应，窗口至少 612 高
        ClientSize = new Size(720, Math.Max(612, y + 20 + 28));

        // 装载当前值
        loading = true;
        var s = Settings.Current;
        cbStyle.SelectedIndex = s.NotifyStyle == "alert" ? 1 : (s.NotifyStyle == "both" ? 2 : 0);
        chkSound.Checked = s.SoundOn;
        numInterval.Value = Math.Clamp(s.Interval, 15, 300);
        chkNear.Checked = s.NearAlertEnabled;
        numNear.Value = Math.Clamp(s.NearAlertCount, 1, 99);
        chkFast.Checked = s.FastEnabled;
        numFastTh.Value = Math.Clamp(s.FastThreshold, 1, 99);
        numFastIv.Value = Math.Clamp(s.FastInterval, 5, 120);
        chkGuard.Checked = s.GuardEnabled;
        chkFollow.Checked = s.FollowGame;
        chkKeepAwake.Checked = s.KeepAwake;
        cbOcr.SelectedIndex = s.OcrEngine == "winrt" ? 1 : (s.OcrEngine == "tesseract" ? 2 : 0);
        cbLang.SelectedIndex = s.Language == "zh" ? 1 : (s.Language == "en" ? 2 : 0);
        loading = false;
        RefreshLabels();

        EventHandler onChanged = (_, _) => { if (!loading) SaveAll(); };
        cbStyle.SelectedIndexChanged += onChanged;
        cbOcr.SelectedIndexChanged += onChanged;
        cbLang.SelectedIndexChanged += onChanged;
        chkSound.CheckedChanged += onChanged;
        chkNear.CheckedChanged += onChanged;
        chkFast.CheckedChanged += onChanged;
        chkGuard.CheckedChanged += onChanged;
        chkFollow.CheckedChanged += onChanged;
        chkKeepAwake.CheckedChanged += onChanged;
        foreach (var n in new[] { numInterval, numNear, numFastTh, numFastIv })
            n.ValueChanged += (_, _) => { if (!loading) SaveAll(); };
    }

    void RefreshLabels()
    {
        var s = Settings.Current;
        lblBind.Text = s.HasBinding ? $"{s.BoundGameName}（{System.IO.Path.GetFileNameWithoutExtension(s.BoundGameProcess)}.exe）" : L10n.T("尚未绑定", "Not bound yet");
    }

    void SaveAll()
    {
        var s = Settings.Current;
        s.NotifyStyle = cbStyle.SelectedIndex == 1 ? "alert" : (cbStyle.SelectedIndex == 2 ? "both" : "banner");
        s.SoundOn = chkSound.Checked;
        s.Interval = (int)numInterval.Value;
        s.NearAlertEnabled = chkNear.Checked;
        s.NearAlertCount = (int)numNear.Value;
        s.FastEnabled = chkFast.Checked;
        s.FastThreshold = (int)numFastTh.Value;
        s.FastInterval = (int)numFastIv.Value;
        s.GuardEnabled = chkGuard.Checked;
        s.FollowGame = chkFollow.Checked;
        s.KeepAwake = chkKeepAwake.Checked;
        s.OcrEngine = cbOcr.SelectedIndex == 1 ? "winrt" : (cbOcr.SelectedIndex == 2 ? "tesseract" : "auto");
        s.Language = cbLang.SelectedIndex == 1 ? "zh" : (cbLang.SelectedIndex == 2 ? "en" : "auto");
        s.Save();
        try { Win32.SetAutoStart(s.FollowGame); } catch { }
        if (MainForm.Instance != null)
        {
            MainForm.Instance.Engine.OnSettingsChanged();
            MainForm.Instance.RefreshFooter();
        }
    }

    void RestartApp()
    {
        try
        {
            string exe = Environment.ProcessPath ?? "";
            if (exe.Length == 0) return;
            var psi = new ProcessStartInfo(exe) { UseShellExecute = false };
            foreach (var a in Environment.GetCommandLineArgs().Skip(1))
            {
                if (a == "--restarted") continue;
                psi.ArgumentList.Add(a);
            }
            if (!Array.Exists(Environment.GetCommandLineArgs(), a => a == "--minimized")) psi.ArgumentList.Add("--restarted");
            Process.Start(psi);
            MainForm.Instance?.ExitApp();
        }
        catch (Exception ex) { MessageBox.Show(this, ex.Message, "Restart", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
    }
}
