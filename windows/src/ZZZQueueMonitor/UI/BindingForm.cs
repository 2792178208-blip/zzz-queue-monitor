// BindingForm.cs · 首次绑定向导：从「正在运行的应用」里选云·绝区零 → 用监控同款「截图 + OCR」通路检测并绑定

using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace ZZZQueueMonitor;

public sealed class BindingForm : Form
{
    ListView list = null!;
    Label statusLabel = null!;
    Button btnDetect = null!, btnLater = null!, btnRefresh = null!;
    System.Windows.Forms.Timer refreshTimer = null!;
    bool detecting;
    bool boundNow;

    static readonly Color TextMain = Color.FromArgb(24, 32, 46);
    static readonly Color TextSub = Color.FromArgb(91, 102, 118);
    static readonly Color Accent = Color.FromArgb(47, 125, 87);

    sealed class Row
    {
        public GameWindowInfo Win = null!;
        public string Key => Win.Pid + "|" + Win.Handle.ToInt64();
    }

    public BindingForm()
    {
        Text = L10n.T("绑定云·绝区零 · 云·绝区零 排队监控", "Bind Cloud ZZZ · ZZZ Cloud Queue Monitor");
        ClientSize = new Size(680, 504);
        StartPosition = FormStartPosition.CenterParent;
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false; MinimizeBox = false;
        BackColor = Color.FromArgb(248, 249, 252);
        Font = new Font("Microsoft YaHei UI", 9.5f);
        Icon = MainForm.AppIcon;

        var title = new Label
        {
            Text = L10n.T("绑定云·绝区零", "Bind Cloud ZZZ"),
            Left = 22, Top = 16, Font = new Font("Microsoft YaHei UI", 13.5f, FontStyle.Bold), AutoSize = true, ForeColor = TextMain, BackColor = Color.FromArgb(248, 249, 252),
        };
        // 说明文字：固定宽度 + 按实际换行行数测量高度，中英文都不会被裁切
        var descFont = new Font("Microsoft YaHei UI", 9f);
        string descText = L10n.T("从下方「正在运行的应用」里选择云·绝区零（或运行云游戏的窗口）→ 点「检测并绑定」。\n列表每 2 秒自动刷新：先装监控、后开游戏也没关系，游戏打开后会自动排到最上面。",
                          "Pick Cloud ZZZ (or the window running the cloud game) from the running apps below → click “Detect & bind”.\nThe list refreshes every 2 s, so it is fine to install the monitor first and open the game later — the game will float to the top.");
        int descH = TextRenderer.MeasureText(descText, descFont, new Size(630, 0), TextFormatFlags.WordBreak).Height + 8;
        var desc = new Label
        {
            Text = descText, Left = 24, Top = title.Bottom + 8, Width = 630, Height = descH, AutoSize = false,
            Font = descFont, ForeColor = TextSub, BackColor = Color.FromArgb(248, 249, 252),
        };

        list = new ListView
        {
            Left = 22, Top = desc.Bottom + 12, Width = 636, Height = 236,
            View = View.Details, FullRowSelect = true, HideSelection = false, MultiSelect = false,
            BorderStyle = BorderStyle.FixedSingle, BackColor = Color.White, ForeColor = TextMain,
            Font = new Font("Microsoft YaHei UI", 9.5f),
        };
        list.Columns.Add(L10n.T("应用（窗口标题）", "App (window title)"), 330);
        list.Columns.Add(L10n.T("进程", "Process"), 150);
        list.Columns.Add(L10n.T("窗口大小", "Window"), 110);
        list.SelectedIndexChanged += (_, _) => { if (!detecting) statusLabel.Text = L10n.T("已选择，点「检测并绑定」验证能否读到游戏画面。", "Selected — click “Detect & bind” to verify we can read the game screen."); statusLabel.ForeColor = TextSub; };

        statusLabel = new Label
        {
            Text = L10n.T("正在查找正在运行的应用…", "Looking for running apps…"),
            Left = 24, Top = list.Bottom + 8, Width = 632, Height = 46,
            Font = new Font("Microsoft YaHei UI", 9f), ForeColor = TextSub,
        };

        btnDetect = new Button
        {
            Text = L10n.T("检测并绑定", "Detect & bind"), Left = 22, Top = ClientSize.Height - 62, Width = 140, Height = 38,
            FlatStyle = FlatStyle.Flat, BackColor = Accent, ForeColor = Color.White,
            Font = new Font("Microsoft YaHei UI", 9.5f, FontStyle.Bold), Cursor = Cursors.Hand, UseMnemonic = false,
        };
        btnDetect.FlatAppearance.BorderSize = 0;
        btnDetect.Click += async (_, _) => { if (boundNow) { Close(); return; } await DetectSelectedAsync(save: true); };

        btnRefresh = new Button { Text = L10n.T("刷新列表", "Refresh"), Left = 172, Top = btnDetect.Top, Width = 100, Height = 38, FlatStyle = FlatStyle.Flat, BackColor = Color.White, ForeColor = TextMain, Cursor = Cursors.Hand, UseMnemonic = false };
        btnRefresh.FlatAppearance.BorderColor = Color.FromArgb(200, 207, 216);
        btnRefresh.Click += (_, _) => RefreshRows(force: true);

        btnLater = new Button { Text = L10n.T("稍后再说", "Later"), Left = 536, Top = btnDetect.Top, Width = 120, Height = 38, FlatStyle = FlatStyle.Flat, BackColor = Color.White, ForeColor = TextMain, Cursor = Cursors.Hand, UseMnemonic = false };
        btnLater.FlatAppearance.BorderColor = Color.FromArgb(200, 207, 216);
        btnLater.Click += (_, _) =>
        {
            if (!boundNow)
            {
                Settings.Current.Onboarded = true;
                Settings.Current.Save();
            }
            Close();
        };

        Controls.AddRange(new Control[] { title, desc, list, statusLabel, btnDetect, btnRefresh, btnLater });

        refreshTimer = new System.Windows.Forms.Timer { Interval = 2000 };
        refreshTimer.Tick += (_, _) => { if (!detecting) RefreshRows(); };
        Shown += (_, _) => { RefreshRows(force: true); refreshTimer.Start(); };
        FormClosed += (_, _) => refreshTimer.Stop();
    }

    /// <summary>「正在运行的应用」= 有可见顶层窗口的进程（不是进程列表）：云·绝区零相关窗口排最前。</summary>
    public static List<GameWindowInfo> EnumerateAppWindows()
    {
        uint self = (uint)Environment.ProcessId;
        var res = new List<GameWindowInfo>();
        foreach (var w in Win32.ListWindows(visibleOnly: true))
        {
            if (w.Pid == self) continue;
            if (w.Title.Trim().Length == 0) continue;
            if (w.Width < 200 || w.Height < 120) continue;
            res.Add(w);
        }
        return res.OrderBy(w => Win32.LooksLikeGame(w.Title, w.ProcessName) ? 0 : 1)
                  .ThenBy(w => w.ProcessName, StringComparer.OrdinalIgnoreCase)
                  .ThenByDescending(w => (long)w.Width * w.Height)
                  .ToList();
    }

    public List<GameWindowInfo> RunningAppWindows() => EnumerateAppWindows();

    void RefreshRows(bool force = false)
    {
        if (detecting) return;
        var wins = RunningAppWindows();
        string selKey = (list.SelectedItems.Count > 0 && list.SelectedItems[0].Tag is Row r0) ? r0.Key : "";
        var existing = new Dictionary<string, Row>();
        foreach (ListViewItem it in list.Items) { if (it.Tag is Row r) existing[r.Key] = r; }

        // 只在列表内容变化时重建，避免选中态闪烁
        var newKeys = wins.Select(w => w.Pid + "|" + w.Handle.ToInt64()).ToList();
        if (!force && newKeys.Count == list.Items.Count && newKeys.Select((k, i) => k == (list.Items[i].Tag as Row)?.Key).All(b => b)) return;

        list.BeginUpdate();
        list.Items.Clear();
        foreach (var w in wins)
        {
            var item = new ListViewItem(w.Title.Length > 42 ? w.Title.Substring(0, 42) + "…" : w.Title);
            item.SubItems.Add(w.ProcessName + ".exe");
            item.SubItems.Add($"{w.Width}×{w.Height}");
            item.Tag = new Row { Win = w };
            if (Win32.LooksLikeGame(w.Title, w.ProcessName))
            {
                item.ForeColor = Accent;
                item.Font = new Font("Microsoft YaHei UI", 9.5f, FontStyle.Bold);
            }
            list.Items.Add(item);
        }
        list.EndUpdate();

        int selIdx = -1;
        for (int i = 0; i < list.Items.Count; i++)
            if ((list.Items[i].Tag as Row)?.Key == selKey) { selIdx = i; break; }
        if (selIdx < 0 && list.Items.Count > 0) selIdx = 0;
        if (selIdx >= 0)
        {
            list.Items[selIdx].Selected = true;
            list.Items[selIdx].EnsureVisible();
        }
        if (list.Items.Count == 0)
        {
            statusLabel.ForeColor = TextSub;
            statusLabel.Text = L10n.T("还没有发现带窗口的应用。请先打开云·绝区零，列表会自动刷新。", "No app windows found yet. Open Cloud ZZZ — the list refreshes automatically.");
        }
        else if (force)
        {
            statusLabel.ForeColor = TextSub;
            statusLabel.Text = L10n.T($"发现 {list.Items.Count} 个应用窗口；已把云·绝区零相关窗口排在最上面。", $"Found {list.Items.Count} app windows; Cloud ZZZ related ones are listed first.");
        }
    }

    async Task DetectSelectedAsync(bool save)
    {
        if (detecting) return;
        if (list.SelectedItems.Count == 0 || list.SelectedItems[0].Tag is not Row row)
        {
            statusLabel.ForeColor = Color.FromArgb(185, 40, 40);
            statusLabel.Text = L10n.T("请先在上方列表里选择一个应用窗口。", "Please select an app window in the list first.");
            return;
        }
        var w = row.Win;
        detecting = true;
        btnDetect.Enabled = false; btnRefresh.Enabled = false; btnLater.Enabled = false;
        statusLabel.ForeColor = Color.FromArgb(37, 99, 235);
        statusLabel.Text = L10n.T($"正在检测「{w.Title}」的画面（截图 + OCR）…", $"Checking the screen of “{w.Title}” (capture + OCR)…");
        await Task.Yield();

        var res = await Task.Run(() => CaptureAndDetect(w));
        detecting = false;
        btnDetect.Enabled = true; btnRefresh.Enabled = true; btnLater.Enabled = true;

        if (res.Ok)
        {
            if (save)
            {
                string name = w.Title.Length > 30 ? w.Title.Substring(0, 30) : w.Title;
                if (string.IsNullOrWhiteSpace(name)) name = w.ProcessName;
                Settings.Current.SaveGameBinding(name, w.ProcessName, w.ExePath);
                boundNow = true;
                Log.Write(L10n.T($"🎯 已绑定游戏：{name}（{w.ProcessName}.exe）→ 检测读到 {res.Chars} 个字（{res.State.Describe()}）",
                                 $"🎯 Game bound: {name} ({w.ProcessName}.exe) → {res.Chars} chars read ({res.State.Describe()})"));
                statusLabel.ForeColor = Accent;
                statusLabel.Text = L10n.T($"✅ 绑定成功：{name}（{w.ProcessName}.exe）。读到 {res.Chars} 个字，状态：{res.State.Describe()}\n预览：{res.Preview}",
                                          $"✅ Bound: {name} ({w.ProcessName}.exe). Read {res.Chars} chars, state: {res.State.Describe()}\nPreview: {res.Preview}");
                btnDetect.Text = L10n.T("完成", "Done");
            }
            else
            {
                statusLabel.ForeColor = Accent;
                statusLabel.Text = L10n.T($"✅ 检测成功：读到 {res.Chars} 个字，状态：{res.State.Describe()}（仅检测，未保存）",
                                          $"✅ Detected: {res.Chars} chars, state: {res.State.Describe()} (test only, not saved)");
            }
        }
        else
        {
            statusLabel.ForeColor = Color.FromArgb(185, 40, 40);
            statusLabel.Text = L10n.T($"❌ 没能从「{w.Title}」读到游戏画面（{res.Error}）。请确认窗口没有最小化，或换一个窗口再试。",
                                      $"❌ Could not read the game screen from “{w.Title}” ({res.Error}). Make sure the window is not minimized, or try another window.");
        }
    }

    public readonly struct DetectResult
    {
        public bool Ok { get; init; }
        public int Chars { get; init; }
        public string Preview { get; init; }
        public string Error { get; init; }
        public ScreenState State { get; init; }
    }

    /// <summary>与监控完全相同的通路：窗口截图 → OCR → 分类。读到可读文字即视为检测成功。</summary>
    public static DetectResult CaptureAndDetect(GameWindowInfo w)
    {
        try
        {
            using Bitmap? bmp = Win32.CaptureWindow(w.Handle, false, out string err);
            if (bmp == null)
                return new DetectResult { Ok = false, Error = L10n.T("截图失败：", "capture failed: ") + err, State = ScreenState.Unreadable };
            var ocr = OcrService.Recognize(bmp);
            string text = ocr.Text.Trim();
            var state = Parser.Classify(ocr.Text);
            int chars = text.Replace("\n", "").Replace(" ", "").Length;
            bool ok = chars >= 2 || (chars >= 1 && ocr.Items.Count > 0);
            return new DetectResult
            {
                Ok = ok,
                Chars = chars,
                Preview = Parser.Preview(ocr.Text, 80),
                Error = ocr.Error,
                State = state,
            };
        }
        catch (Exception ex)
        {
            return new DetectResult { Ok = false, Error = ex.Message, State = ScreenState.Unreadable };
        }
    }
}
