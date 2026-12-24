// LogicTests.cs · 纯逻辑自检（从 macOS 版 --self-test 的单元测试段逐条移植）
// 在 macOS 上用 LogicTests 控制台项目跑，在 Windows 上由 exe 的 --self-test 跑同一套用例。

using System;
using System.Collections.Generic;
using System.Linq;

namespace ZZZQueueMonitor;

public static class LogicTests
{
    static OcrItem Mk(string text, float x, float y, float w, float h) => new(text, x, y, w, h);

    public static bool Run(Action<string> print)
    {
        bool ok = true;
        void Check(bool pass, string label)
        {
            if (!pass) ok = false;
            print($"  {(pass ? "PASS" : "FAIL")} {label}");
        }

        // ===== 状态分类器 =====
        print("[A] 状态分类器");
        var cases = new (string Text, ScreenState Want, string Name)[]
        {
            ("排队中… 云服务器资源紧张，进入游戏后将使用免费时长。前方排队人数 341 位 预计等待时间 >90 分钟 退出排队", ScreenState.Queueing, "排队弹窗"),
            ("排队中⋯ 前方排队人数① ◆ 预计等待时间① >90分钟", ScreenState.Queueing, "排队弹窗（无数字也不误判）"),
            ("排队中⋯ 云服务器资源紧张，进入游戏后将使用免费时长。免费时长队列 前方2025人在排 约等122分钟 排队中 使用邦邦点可更快排到！0人在排 使用畅玩卡可立刻开玩！开始游戏", ScreenState.Queueing, "排队弹窗（新版 UI：前方 2025 人在排）"),
            ("正在排队 · 免费时长队列 · 前方 0 人 · 约等 3 分钟", ScreenState.Queueing, "排队弹窗（新版文案变体）"),
            ("排队失败，请稍后重试", ScreenState.Game, "排队失败（不算排队页面）"),
            ("全端支持-畅享PC画质 开通畅玩卡 不限时长 免费时长 600 分钟 游戏启动失败 排队已中止，后台排队或设备息屏可能导致网络断开，请确保排队期间应用处于打开状态。 好的 开始游戏", ScreenState.QueueAborted, "排队已中止弹窗（叠在启动器主页上）"),
            ("游戏启动失败 排队已中止 好的", ScreenState.QueueAborted, "排队已中止弹窗（OCR 截断）"),
            ("游戏启动失败，请稍后重试", ScreenState.Game, "普通启动失败（没有「排队」字样，不算中止弹窗）"),
            ("全端支持·畅享PC画质 购买典藏计划 开通畅玩卡 不限时长 秒速开玩 免费时长 517 分钟 开始游戏", ScreenState.LauncherHome, "启动器主页"),
            ("点击进入游戏 适龄提示 16+ CADPA 点击登录 切换账号 CNPRODWin3.0.0_R17093596", ScreenState.Game, "游戏登录页（真实锚点）"),
            ("全端支持 开始游戏 畅玩卡 点击进入游戏 适龄提示", ScreenState.Game, "登录页与启动器词共存 → 判游戏"),
            ("点击进入 适龄提示：适合16周岁以上玩家 使用当前账号登入", ScreenState.Game, "游戏登录界面"),
            ("手机号注册/登录 短信验证码 已同意《用户协议》和《隐私政策》 进入游戏", ScreenState.Game, "米游社账号登录页"),
            ("点击屏幕开始 已登录账号 登出账号 选择服务器", ScreenState.Game, "登录后的选择服务器页"),
            ("网络异常 请检查网络后重试 确定", ScreenState.Game, "排队结束后的网络提示（不算排队）"),
            ("", ScreenState.Unreadable, "空白/加载中"),
        };
        foreach (var c in cases)
        {
            var got = Parser.Classify(c.Text);
            Check(got == c.Want, $"{c.Name} → {got.Describe()} (want {c.Want.Describe()})");
        }

        // ===== 日志脱敏 =====
        print("[B] 日志脱敏");
        var masked1 = Parser.MaskSensitive("通行证ID：423233042 全端支持");
        Check(masked1.Contains("***") && !masked1.Contains("423233042"), $"通行证 ID → {masked1}");
        var masked2 = Parser.MaskSensitive("纯数字 1234567890123 结尾");
        Check(!masked2.Contains("1234567890123"), $"长数字 → {masked2}");

        // ===== 几何人数提取 =====
        print("[C] 几何人数提取");
        float row = 0.42f, rh = 0.016f;
        var geoCases = new (string Name, OcrItem[] Items, int? Want)[]
        {
            ("同行右侧数值（正常布局）", new[] {
                Mk("✦ 前方排队人数 ⓘ", 0.36f, row, 0.2f, rh),
                Mk("预计等待时间 ⓘ >90分钟", 0.36f, 0.47f, 0.22f, rh),
                Mk("259位", 0.60f, row, 0.06f, rh),
            }, 259),
            ("同行右侧数值（逆序排列，模拟 OCR 乱序）", new[] {
                Mk("259位", 0.60f, row, 0.06f, rh),
                Mk("预计等待时间 ⓘ >90分钟", 0.36f, 0.47f, 0.22f, rh),
                Mk("✦ 前方排队人数 ⓘ", 0.36f, row, 0.2f, rh),
            }, 259),
            ("图标噪声同行（ⓘ/① 不干扰）", new[] {
                Mk("✦ 前方排队人数 ⓘ", 0.36f, row, 0.2f, rh),
                Mk("①", 0.56f, row, 0.012f, rh),
                Mk("259位", 0.60f, row, 0.06f, rh),
            }, 259),
            ("标签数值连读", new[] {
                Mk("✦ 前方排队人数 ⓘ 259位", 0.36f, row, 0.32f, rh),
            }, 259),
            ("无数值 → 不编造", new[] {
                Mk("✦ 前方排队人数 ⓘ", 0.36f, row, 0.2f, rh),
                Mk("预计等待时间 ⓘ >90分钟", 0.36f, 0.47f, 0.22f, rh),
            }, null),
            ("无标签 → nil", new[] {
                Mk("开始游戏", 0.4f, 0.5f, 0.1f, rh),
                Mk("259位", 0.6f, 0.5f, 0.06f, rh),
            }, null),
            ("新版 UI「前方2025人在排」（付费行 0 人在排 作干扰）", new[] {
                Mk("｛免费时长队列", 0.323f, 0.564f, 0.086f, 0.030f),
                Mk("前方2025人在排", 0.516f, 0.585f, 0.090f, 0.021f),
                Mk("约等122分钟", 0.544f, 0.560f, 0.063f, 0.021f),
                Mk("排队中", 0.645f, 0.575f, 0.032f, 0.019f),
                Mk("0人在排", 0.562f, 0.445f, 0.044f, 0.021f),
                Mk("• PC画质", 0.312f, 0.444f, 0.051f, 0.021f),
                Mk("购买邦邦点", 0.635f, 0.447f, 0.054f, 0.021f),
            }, 2025),
            ("新版 UI·付费行只有干扰项时不冒充人数", new[] {
                Mk("使用邦邦点可更快排到！", 0.312f, 0.476f, 0.149f, 0.034f),
                Mk("0人在排", 0.562f, 0.445f, 0.044f, 0.021f),
                Mk("• PC画质", 0.312f, 0.444f, 0.051f, 0.021f),
            }, null),
            ("多个弱候选不同值 → 不猜", new[] {
                Mk("120人在排", 0.5f, 0.5f, 0.06f, 0.02f),
                Mk("35人在排", 0.5f, 0.3f, 0.06f, 0.02f),
            }, null),
        };
        foreach (var c in geoCases)
        {
            var got = Parser.ExtractQueueCount(c.Items);
            Check(got == c.Want, $"几何提取·{c.Name} → {(got.HasValue ? $"前方 {got} 位" : "nil")}");
        }

        // ===== 预计等待时间 =====
        print("[D] 预计等待时间");
        var etaCases = new (string Name, OcrItem[] Items, string? Want)[]
        {
            ("新版「约等122分钟」", new[] { Mk("约等122分钟", 0.54f, 0.56f, 0.06f, 0.02f) }, "122 分钟"),
            ("旧版「>90分钟」", new[] { Mk("预计等待时间 ⓘ >90分钟", 0.36f, 0.47f, 0.22f, rh) }, ">90 分钟"),
            ("小时 + 分钟", new[] { Mk("预计等待 1小时30分", 0.36f, 0.47f, 0.22f, rh) }, "1 小时 30 分"),
            ("排队弹窗的「约等122分钟」优先于背后启动器页的「免费时长 577分钟」", new[] {
                Mk("约等122分钟", 0.54f, 0.56f, 0.06f, 0.02f),
                Mk("免费时长", 0.305f, 0.092f, 0.045f, 0.021f),
                Mk("577分钟", 0.305f, 0.061f, 0.073f, 0.023f),
            }, "122 分钟"),
            ("读不到 → nil", new[] { Mk("排队中", 0.3f, 0.6f, 0.1f, rh) }, null),
        };
        foreach (var c in etaCases)
        {
            var got = Parser.ExtractQueueEta(c.Items);
            Check(got == c.Want, $"等待时间·{c.Name} → {got ?? "nil"}");
        }

        // ===== 临近提醒 =====
        print("[E] 临近提醒");
        var nearCases = new (int Count, int Threshold, bool Notified, bool Enabled, bool Want)[]
        {
            (4, 5, false, true, true), (5, 5, false, true, false), (0, 5, false, true, true),
            (4, 5, true, true, false), (4, 5, false, false, false),
        };
        foreach (var c in nearCases)
            Check(Parser.ShouldNearAlert(c.Count, c.Threshold, c.Notified, c.Enabled) == c.Want,
                $"临近提醒·{c.Count} 位/阈值 {c.Threshold}{(c.Notified ? "·已提醒" : "")}{(c.Enabled ? "" : "·已关闭")}");

        var hitCases = new (int Count, int Threshold, int Hits, bool Notified, bool Enabled, int WantHits, bool WantFire)[]
        {
            (4, 5, 0, false, true, 1, false), (4, 5, 1, false, true, 2, true), (5, 5, 2, false, true, 0, false),
            (4, 5, 1, true, true, 2, false), (4, 5, 1, false, false, 2, false), (3, 5, 1, false, true, 2, true),
        };
        foreach (var c in hitCases)
        {
            var r = Parser.NearAlertUpdate(c.Count, c.Threshold, c.Hits, c.Notified, c.Enabled);
            Check(r.Hits == c.WantHits && r.Fire == c.WantFire, $"连续确认·{c.Count} 位/已累计 {c.Hits} → 累计 {r.Hits}、触发 {r.Fire}");
        }

        // ===== 排队页面消失 =====
        print("[F] 排队页面消失判定");
        var now = new DateTime(2026, 1, 1, 12, 0, 10);
        var qgCases = new (bool Seen, bool Notified, ScreenState State, DateTime? Since, bool WantStart, bool WantFire)[]
        {
            (true, false, ScreenState.Queueing, null, false, false),
            (true, false, ScreenState.Game, null, true, false),
            (true, false, ScreenState.LauncherHome, now.AddSeconds(-2), false, true),
            (true, false, ScreenState.Unreadable, now.AddSeconds(-2), false, false),
            (true, false, ScreenState.Unreadable, now.AddSeconds(-5), false, true),
            (true, true, ScreenState.Game, null, false, false),
            (false, false, ScreenState.Game, null, false, false),
            (true, false, ScreenState.QueueAborted, null, false, false),
        };
        foreach (var c in qgCases)
        {
            var r = Parser.QueueGoneDecision(c.Seen, c.Notified, c.State, c.Since, now);
            Check(r.Start == c.WantStart && r.Fire == c.WantFire, $"页面消失·{c.State.Describe()} → start={r.Start} fire={r.Fire}");
        }

        print("[G] 网络提示识别");
        var netCases = new (string Text, bool Want)[]
        {
            ("网络异常，正在重新连接…", true), ("连接已断开，请检查网络", true), ("排队失败：云服务器资源不足", true),
            ("网络不佳，请切换网络后重试", true), ("与服务器断开连接，请重新登录", true),
            ("网络文化经营许可证 沪网文〔2024〕", false), ("点击进入游戏 适龄提示", false),
        };
        foreach (var c in netCases)
            Check((Parser.NetworkPrompt(c.Text) != null) == c.Want, $"网络提示·{c.Text.Substring(0, Math.Min(14, c.Text.Length))} → {(c.Want ? "命中" : "不命中")}");

        print("[H] 排队结束提醒类型");
        var qa1 = Parser.QueueGoneKind(true, null);
        Check(qa1.Kind == QueueGoneAlertKind.LoginScreen, $"排队结束提醒·登录特征 → {qa1}");
        var qa2 = Parser.QueueGoneKind(false, "网络异常");
        Check(qa2.Kind == QueueGoneAlertKind.NetworkPrompt && qa2.Hit == "网络异常", $"排队结束提醒·网络提示 → {qa2.Kind} {qa2.Hit}");
        var qa3 = Parser.QueueGoneKind(false, null);
        Check(qa3.Kind == QueueGoneAlertKind.Changed, $"排队结束提醒·画面变化 → {qa3}");

        print("[I] 排队后观察期");
        var pqCases = new (bool Seen, bool Notified, DateTime? Deadline, bool Keep, bool Need, bool Expired)[]
        {
            (true, false, null, true, true, false),
            (true, false, now.AddSeconds(60), true, false, false),
            (true, false, now.AddSeconds(-1), false, false, true),
            (false, false, null, false, false, false),
            (true, true, null, false, false, false),
        };
        foreach (var c in pqCases)
        {
            var r = Parser.PostQueueAction(c.Seen, c.Notified, c.Deadline, now);
            Check(r.KeepQueue == c.Keep && r.NeedsDeadline == c.Need && r.Expired == c.Expired, $"观察期·seened={c.Seen} deadline={(c.Deadline == null ? "nil" : "有")} → keep={r.KeepQueue} set={r.NeedsDeadline} expired={r.Expired}");
        }

        print("[J] 自动加速");
        var accelCases = new (int Base, int Threshold, int Fast, int? Count, bool Enabled, int Want)[]
        {
            (180, 10, 30, 9, true, 30), (180, 10, 30, 10, true, 180), (180, 10, 30, 9, false, 180),
            (180, 10, 30, null, true, 180), (20, 10, 30, 3, true, 20),
        };
        foreach (var c in accelCases)
            Check(Parser.AcceleratedInterval(c.Base, c.Threshold, c.Fast, c.Enabled, c.Count) == c.Want, $"加速·基准 {c.Base}s / 少于 {c.Threshold} 位 → {c.Want}s");

        print("[K] 后台守护决策");
        var gdCases = new (string Name, bool Queueing, bool Enabled, bool Visible, bool Suspended, double Hidden, bool InvNotified, bool SusNotified, GuardEvent Want)[]
        {
            ("窗口在当前桌面且在运行 → 不提醒", true, true, true, false, 300, false, false, GuardEvent.None),
            ("没在排队（启动器主页）→ 不提醒", false, true, false, false, 300, false, false, GuardEvent.None),
            ("守护已关闭 → 不提醒", true, false, false, false, 300, false, false, GuardEvent.None),
            ("刚离开桌面 5 秒 → 先不打扰", true, true, false, false, 5, false, false, GuardEvent.None),
            ("离开桌面满 20 秒 → 轻提示一次", true, true, false, false, 20, false, false, GuardEvent.Invisible),
            ("已轻提示过 → 不重复", true, true, false, false, 40, true, false, GuardEvent.None),
            ("已被系统挂起 → 立刻提醒", true, true, false, true, 12, false, false, GuardEvent.Suspended),
            ("被挂起时不受 20 秒门槛限制", true, true, false, true, 0, false, false, GuardEvent.Suspended),
            ("窗口仍在屏却被挂起 → 同样立刻提醒", true, true, true, true, 0, false, false, GuardEvent.Suspended),
            ("挂起已提醒过 → 不重复", true, true, false, true, 60, true, true, GuardEvent.None),
        };
        foreach (var c in gdCases)
            Check(Parser.GuardDecision(c.Queueing, c.Enabled, c.Visible, c.Suspended, c.Hidden, c.InvNotified, c.SusNotified) == c.Want, $"守护·{c.Name}");

        // GuardEpisode「只响一次」序列
        print("[L] 守护·只响一次（GuardEpisode）");
        var t0 = new DateTime(2026, 1, 1, 12, 0, 0);
        DateTime At(double sec) => t0.AddSeconds(sec);
        {
            var ep = new GuardEpisode();
            var ev = new List<GuardEvent>();
            for (double s = 0; s <= 600; s += 2) ev.Add(ep.Poll(false, false, At(s)));
            int inv = ev.Count(e => e == GuardEvent.Invisible), sus = ev.Count(e => e == GuardEvent.Suspended);
            Check(inv == 1 && sus == 0 && ev[10] == GuardEvent.Invisible, $"只响一次·离开桌面 10 分钟 → 静音提示 {inv} 次（应为 1，且在第 20 秒）");
        }
        {
            var ep = new GuardEpisode();
            var ev = new List<GuardEvent>();
            for (int i = 0; i < 3600; i++) ev.Add(ep.Poll(false, true, At(i * 2)));
            int sus = ev.Count(e => e == GuardEvent.Suspended), inv = ev.Count(e => e == GuardEvent.Invisible);
            Check(sus == 1 && ev[0] == GuardEvent.Suspended && inv == 0, $"只响一次·持续挂起 2 小时 → 报警 {sus} 次（应为 1）");
        }
        {
            var ep = new GuardEpisode();
            var ev = new List<GuardEvent>();
            double clock = 0;
            for (int k = 0; k < 5; k++)
            {
                ev.Add(ep.Poll(false, true, At(clock))); clock += 2;
                for (int j = 0; j < 5; j++) { ev.Add(ep.Poll(false, false, At(clock))); clock += 2; }
                ev.Add(ep.Poll(false, true, At(clock))); clock += 2;
            }
            int sus = ev.Count(e => e == GuardEvent.Suspended);
            Check(sus == 1, $"只响一次·挂起后醒来又挂起来回 5 次 → 报警 {sus} 次（应为 1）");
        }
        {
            var ep = new GuardEpisode();
            var ev = new List<GuardEvent>
            {
                ep.Poll(false, true, At(0)), ep.Poll(true, false, At(2)), ep.Poll(true, false, At(4)),
                ep.Poll(false, true, At(6)), ep.Poll(false, true, At(8)),
            };
            Check(ev[0] == GuardEvent.Suspended && ev[1] == GuardEvent.None && ev[2] == GuardEvent.None && ev[3] == GuardEvent.Suspended && ev[4] == GuardEvent.None,
                $"只响一次·回来后再出事 → {string.Join("/", ev)}（应为 Suspended/None/None/Suspended/None）");
        }
        {
            var ep = new GuardEpisode();
            var ev = new List<GuardEvent>
            {
                ep.Poll(false, true, At(0)), ep.Poll(true, true, At(2)), ep.Poll(false, true, At(4)),
                ep.Poll(true, false, At(6)), ep.Poll(false, true, At(8)),
            };
            Check(ev[0] == GuardEvent.Suspended && ev[1] == GuardEvent.None && ev[2] == GuardEvent.None && ev[3] == GuardEvent.None && ev[4] == GuardEvent.Suspended,
                $"只响一次·刚回来还没恢复时不算清零 → {string.Join("/", ev)}（应为 Suspended/None/None/None/Suspended）");
        }

        print("[M] 绑定匹配 / 跟随 / PID 解析");
        Check(Parser.AppMatchesBinding("", "CloudGame.exe", @"C:\Games\CloudGame.exe", "云·绝区零", "CloudGame.exe", @"C:\Games\CloudGame.exe"), "绑定匹配·进程名一致");
        Check(Parser.AppMatchesBinding("", "CloudGame.exe", @"D:\Moved\CloudGame.exe", "云·绝区零", "CloudGame.exe", @"C:\Games\CloudGame.exe"), "绑定匹配·移动位置（进程名一致）");
        Check(Parser.AppMatchesBinding("", "CloudGame_v2.exe", @"C:\Games\CloudGame.exe", "云·绝区零", "CloudGame.exe", @"C:\Games\CloudGame.exe"), "绑定匹配·改名（路径一致）");
        Check(!Parser.AppMatchesBinding("", "chrome.exe", @"C:\Program Files\Google\Chrome\chrome.exe", "云·绝区零", "CloudGame.exe", @"C:\Games\CloudGame.exe"), "绑定匹配·其他应用不匹配");

        var wdCases = new (bool Game, bool Monitor, bool Followed, WatchdogAction Want)[]
        {
            (true, false, false, WatchdogAction.Launch), (true, true, false, WatchdogAction.None), (true, true, true, WatchdogAction.None),
            (false, true, true, WatchdogAction.Quit), (false, true, false, WatchdogAction.None), (false, false, true, WatchdogAction.None),
        };
        foreach (var c in wdCases)
            Check(Parser.WatchdogDecide(c.Game, c.Monitor, c.Followed) == c.Want, $"看门狗·游戏={c.Game} 监控={c.Monitor} 跟随={c.Followed} → {Parser.WatchdogDecide(c.Game, c.Monitor, c.Followed)}");

        var pids = Parser.ParsePids("1234\n\n  5678 \nbad\n2\n");
        Check(pids.Count == 2 && pids[0] == 1234 && pids[1] == 5678, $"PID 输出解析 → [{string.Join(",", pids)}]");

        // ===== 来自云·绝区零 3.4 客户端真实文案的补充用例 =====
        print("[N] 客户端真实文案（3.4.0 Localizable.strings）");
        var realCases = new (string Text, ScreenState Want, string Name)[]
        {
            ("目前正排在第12名, 共有30名玩家正在排队。", ScreenState.Queueing, "正排在第 N 名（旧/备用队列文案）"),
            ("目前正排在第 12 名 预计等待 3 分钟", ScreenState.Queueing, "正排在第 N 名 + 预计等待"),
            ("这条队列已排到 5 位，退出后进度会清空", ScreenState.Queueing, "已排到 N 位"),
            ("快速队列排队中", ScreenState.Queueing, "快速队列排队中"),
            ("优先排队中…", ScreenState.Queueing, "优先排队中"),
            ("队列准备中(3s)", ScreenState.Queueing, "队列准备中"),
            ("您已退出排队", ScreenState.QueueAborted, "用户主动退出排队"),
            ("账号已在其他设备开始排队，当前设备该账号退出排队", ScreenState.QueueAborted, "账号在其他设备排队"),
            ("抱歉，当前处于游戏高峰期，排队人数爆满，建议您在非高峰期体验", ScreenState.QueueAborted, "排队人数爆满"),
            ("当前队列异常，请重新排队，如有问题请联系客服。", ScreenState.QueueAborted, "当前队列异常"),
            ("游戏启动失败 请重新开启游戏", ScreenState.QueueAborted, "游戏启动失败（请重新开启游戏）"),
            ("点击任意处开始游戏", ScreenState.Game, "点击任意处开始游戏（登录/进入页）"),
            ("立即登录 退出登录", ScreenState.Game, "立即登录 / 退出登录"),
            ("网络不给力，请稍后再试", ScreenState.Game, "网络不给力（不作排队）"),
            ("连接超时，请更换网络或稍后再试", ScreenState.Game, "连接超时"),
            ("当前网络较差，建议切换到更流畅的网络。", ScreenState.Game, "当前网络较差"),
            ("登录已失效，请重新登录", ScreenState.Game, "登录已失效"),
            ("游戏启动中，黑屏时间可能较长，请耐心等待~", ScreenState.Game, "游戏启动中"),
            ("进入游戏 账号密码 TapTap 输入手机号 验证码 发送 保留登录记录 已同意《用户协议》和《隐私政策》 +86", ScreenState.Game, "Windows 客户端登录页"),
            ("云游戏排队异常 确定", ScreenState.QueueAborted, "Windows 客户端：云游戏排队异常"),
        };
        foreach (var c in realCases)
        {
            var got = Parser.Classify(c.Text);
            Check(got == c.Want, $"真实文案·{c.Name} → {got.Describe()} (want {c.Want.Describe()})");
        }
        var cnt1 = Parser.ExtractQueueCount(new[] { Mk("目前正排在第12名, 共有30名玩家正在排队。", 0.3f, 0.5f, 0.4f, 0.03f) });
        Check(cnt1 == 12, $"真实文案·「正排在第12名」人数 → {cnt1}");
        var cnt2 = Parser.ExtractQueueCount(new[] { Mk("这条队列已排到 5 位，退出后进度会清空", 0.3f, 0.5f, 0.4f, 0.03f) });
        Check(cnt2 == 5, $"真实文案·「已排到 5 位」人数 → {cnt2}");
        var etaReal = Parser.ExtractQueueEta(new[] { Mk("目前正排在第 12 名 预计等待 3 分钟", 0.3f, 0.5f, 0.4f, 0.03f) });
        Check(etaReal == "3 分钟", $"真实文案·「预计等待 3 分钟」→ {etaReal ?? "nil"}");
        Check(Parser.NetworkPrompt("网络不给力，请稍后再试") == "网络不给力", "真实文案·网络不给力 命中网络提示");
        Check(Parser.NetworkPrompt("当前网络异常,请稍后重试") != null, "真实文案·当前网络异常 命中网络提示");
        Check(Parser.NetworkPrompt("网络已恢复") == null, "真实文案·网络已恢复 不算异常");
        Check(Parser.QueueAbortReasonOf("您已退出排队") == QueueAbortReason.UserExit, "真实文案·中止原因=用户退出");
        Check(Parser.QueueAbortReasonOf("账号已在其他设备开始排队") == QueueAbortReason.OtherDevice, "真实文案·中止原因=其他设备");
        Check(Parser.QueueAbortReasonOf("排队人数爆满") == QueueAbortReason.Full, "真实文案·中止原因=排队已满");
        Check(Parser.QueueAbortReasonOf("排队已中止，后台排队或设备息屏可能导致网络断开") == QueueAbortReason.Aborted, "真实文案·中止原因=一般中止");
        Check(Parser.ContainsAny("进入游戏 账号密码 TapTap 输入手机号 验证码 发送 保留登录记录 +86", Parser.GameStrongKeywords), "Windows 登录页命中强游戏锚点");
        Check(Parser.LoginPageSignal("进入游戏 账号密码 TapTap 输入手机号 验证码 发送 保留登录记录 +86"), "Windows 登录页 → LoginPageSignal=true");
        Check(Parser.LoginPageSignal("点击进入游戏 切换账号 适龄提示 16+"), "macOS 登录页 → LoginPageSignal=true");
        Check(!Parser.LoginPageSignal("云·绝区零 游戏内 任务完成 获得奖励 退出副本"), "游戏内画面 → LoginPageSignal=false");
        Check(!Parser.LoginPageSignal("免费时长队列 前方2025人在排 约等122分钟 排队中 退出排队"), "排队弹窗 → LoginPageSignal=false");

        print(ok ? "逻辑自检: 全部通过" : "逻辑自检: 存在失败项");
        return ok;
    }
}
