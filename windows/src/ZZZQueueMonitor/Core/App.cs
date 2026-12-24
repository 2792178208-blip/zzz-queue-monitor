// App.cs · UI 线程调度小工具

using System;
using System.Collections.Generic;
using System.Threading;

namespace ZZZQueueMonitor;

public static class App
{
    public static SynchronizationContext? Ui;
    public static bool IsGui;
    /// <summary>最近一次发出的提醒标题（--once / 测试用）。</summary>
    public static string LastAlertTitle = "";
    /// <summary>本次运行发出的提醒标题流水（--replay 验证用）。</summary>
    public static readonly List<string> AlertHistory = new();
    public static void RecordAlert(string kind, string title)
    {
        lock (AlertHistory) AlertHistory.Add(kind + ":" + title);
        LastAlertTitle = title;
    }

    public static void Post(Action action)
    {
        var ui = Ui;
        if (ui != null)
        {
            ui.Post(_ => { try { action(); } catch { } }, null);
        }
        else
        {
            try { action(); } catch { }
        }
    }

    /// <summary>同步在 UI 线程执行（已在 UI 线程则直接执行）。</summary>
    public static void Invoke(Action action)
    {
        var ui = Ui;
        if (ui == null) { try { action(); } catch { } return; }
        if (SynchronizationContext.Current == ui) { try { action(); } catch { } return; }
        try { ui.Send(_ => { try { action(); } catch { } }, null); } catch { }
    }
}
