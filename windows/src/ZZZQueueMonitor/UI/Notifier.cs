// Notifier.cs · 提醒通道：系统托盘气泡（横幅）/ 置顶弹窗 / 提示音

using System;
using System.Collections.Generic;
using System.Drawing;
using System.Threading;
using System.Windows.Forms;

namespace ZZZQueueMonitor;

public sealed class AlertForm : Form
{
    public string AlertTitle { get; }
    readonly Label msgLabel;
    readonly Button okButton;
    readonly Panel accent;

    public AlertForm(string title, string message)
    {
        AlertTitle = title;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        TopMost = true;
        ShowInTaskbar = true;
        BackColor = Color.FromArgb(255, 255, 255);
        Width = 460;
        AutoScaleMode = AutoScaleMode.None;
        KeyPreview = true;
        Icon = MainForm.AppIcon;

        accent = new Panel { Left = 0, Top = 0, Width = 6, BackColor = Color.FromArgb(47, 125, 87) };
        var titleLabel = new Label
        {
            Text = title,
            Font = new Font("Microsoft YaHei UI", 12.5f, FontStyle.Bold),
            ForeColor = Color.FromArgb(24, 30, 42),
            AutoSize = false,
            Left = 28, Top = 22, Width = 412, Height = 54,
        };
        msgLabel = new Label
        {
            Text = message,
            Font = new Font("Microsoft YaHei UI", 10.5f),
            ForeColor = Color.FromArgb(70, 80, 96),
            AutoSize = false,
            Left = 28, Width = 404,
        };
        okButton = new Button
        {
            Text = L10n.T("知道了", "Got it"),
            FlatStyle = FlatStyle.Flat,
            BackColor = Color.FromArgb(47, 125, 87),
            ForeColor = Color.White,
            Font = new Font("Microsoft YaHei UI", 10f, FontStyle.Bold),
            Width = 112, Height = 36,
            Cursor = Cursors.Hand,
            UseMnemonic = false,
        };
        okButton.FlatAppearance.BorderSize = 0;
        okButton.Click += (_, _) => Close();

        int titleH = TextRenderer.MeasureText(title, titleLabel.Font, new Size(412, 0), TextFormatFlags.WordBreak).Height;
        titleLabel.Height = titleH + 6;
        int msgTop = titleLabel.Top + titleLabel.Height + 6;
        int msgH = TextRenderer.MeasureText(message, msgLabel.Font, new Size(404, 0), TextFormatFlags.WordBreak).Height;
        msgLabel.Top = msgTop;
        msgLabel.Height = msgH + 6;
        okButton.Top = msgLabel.Top + msgLabel.Height + 18;
        okButton.Left = Width - okButton.Width - 28;
        ClientSize = new Size(460, okButton.Top + okButton.Height + 22);
        accent.Height = ClientSize.Height;

        Controls.Add(accent);
        Controls.Add(titleLabel);
        Controls.Add(msgLabel);
        Controls.Add(okButton);

        KeyDown += (_, e) => { if (e.KeyCode == Keys.Escape) Close(); };
        Shown += (_, _) =>
        {
            var wa = Screen.PrimaryScreen?.WorkingArea ?? new Rectangle(0, 0, 1280, 800);
            Location = new Point(wa.Right - Width - 24, wa.Bottom - Height - 24);
            Activate();
            okButton.Focus();
        };
        FormClosed += (_, _) => AlertManager.Remove(this);
    }
}

public static class AlertManager
{
    static readonly List<AlertForm> Open = new();

    public static void Show(string title, string message)
    {
        void Do()
        {
            var f = new AlertForm(title, message);
            Open.Add(f);
            f.Show();
        }
        if (SynchronizationContext.Current == App.Ui || App.Ui == null) Do();
        else App.Post(Do);
    }

    public static void DismissByTitlePrefix(string[] prefixes)
    {
        void Do()
        {
            foreach (var f in Open.ToArray())
            {
                foreach (var p in prefixes)
                {
                    if (f.AlertTitle.StartsWith(p, StringComparison.OrdinalIgnoreCase))
                    {
                        try { f.Close(); } catch { }
                        break;
                    }
                }
            }
        }
        if (App.Ui == null || SynchronizationContext.Current == App.Ui) Do();
        else App.Post(Do);
    }

    public static void CloseAll()
    {
        foreach (var f in Open.ToArray())
        {
            try { f.Close(); } catch { }
        }
    }

    public static void Remove(AlertForm f) => Open.Remove(f);
    public static int OpenCount => Open.Count;
}

public static class Notifier
{
    public static NotifyIcon? Tray;

    public static void PlaySound()
    {
        try { System.Media.SystemSounds.Asterisk.Play(); } catch { }
    }

    public static void ShowBalloon(string title, string message, bool sound)
    {
        try
        {
            if (Tray != null)
            {
                Tray.BalloonTipTitle = title;
                Tray.BalloonTipText = message;
                Tray.BalloonTipIcon = ToolTipIcon.Info;
                Tray.ShowBalloonTip(8000);
            }
        }
        catch { }
        if (sound) PlaySound();
    }

    /// <summary>静音的轻提示（只有画面、没有声音）。</summary>
    public static void ShowSilent(string title, string message)
    {
        if (Environment.GetEnvironmentVariable("ZZZ_NO_NOTIFY") == "1") return;
        if (!App.IsGui)
        {
            App.RecordAlert("silent", title);
            Log.Write($"[{L10n.T("静音提醒", "silent alert")}] {title} — {message}");
            return;
        }
        App.Post(() => ShowBalloon(title, message, sound: false));
    }

    /// <summary>按当前设置真正发出一条提醒（横幅 / 弹窗 / 两者）。</summary>
    public static void Deliver(string title, string message, bool quiet = false)
    {
        if (Environment.GetEnvironmentVariable("ZZZ_NO_NOTIFY") == "1")
        {
            App.RecordAlert("suppressed", title);
            Log.Write($"[{L10n.T("提醒(已静音)", "alert (suppressed)")}] {title} — {message}");
            return;
        }
        if (!App.IsGui)
        {
            App.RecordAlert(quiet ? "quiet" : "alert", title);
            Log.Write($"[{L10n.T("提醒", "alert")}] {title} — {message}");
            return;
        }
        App.RecordAlert(quiet ? "quiet" : "alert", title);
        App.Post(() =>
        {
            var s = Settings.Current;
            bool sound = s.SoundOn && !quiet;
            switch (s.NotifyStyle)
            {
                case "alert":
                    AlertManager.Show(title, message);
                    if (sound) PlaySound();
                    break;
                case "both":
                    ShowBalloon(title, message, sound);
                    AlertManager.Show(title, message);
                    break;
                default:
                    ShowBalloon(title, message, sound);
                    break;
            }
        });
    }
}
