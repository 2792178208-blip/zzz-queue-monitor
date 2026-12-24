// zzz_monitor.swift · 云·绝区零 排队监控
//
// 双模式：
//   · 图形模式（双击 .app / 直接运行）：菜单栏常驻图标，显示实时状态，支持立即检查/测试通知/退出
//   · 命令行模式：--once 单次检查、--self-test 自检（无界面）
//
// 核心逻辑：后台对「云·绝区零」窗口定时截图（不激活、不抢占前台）→ 系统 Vision 中文 OCR
// 识别界面状态 → 排队成功、进入游戏时发送 macOS 系统通知。
//
// 后台守护（v1.2）：云·绝区零是 iOS 应用，窗口不在当前桌面（其他桌面 / 别的应用全屏 / 最小化）
// 约 35~40 秒后会被 macOS 挂起（task_suspend），排队心跳随之中断、服务器判「排队已中止」。
// 只是被同桌面的其他窗口盖住不受影响。外部进程无法阻止这次挂起，所以这里做的是
// 「精确知情 + 及时预警」：识别中止弹窗、检测挂起并立刻提醒。
//
// 仅依赖系统框架：ScreenCaptureKit / Vision / CoreGraphics / AppKit（macOS 14+），无第三方依赖。
// 截图只留在内存里解析文字，不落盘、不上传；日志写 ~/Library/Logs/云绝区零排队监控.log
//
// 编译：swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14.0 zzz_monitor.swift -o zzz-monitor
//      （打包/发布走 ./make_app.sh：固定 macOS 14.0 部署目标并合成 Universal 二进制）
// 自检：./zzz-monitor --self-test [--test-image tests/queue_screen.png]

import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import os
import ScreenCaptureKit
import UserNotifications
import Vision

// MARK: - 本地化（中文 / English，跟随系统或手动选择）

enum AppLang: String { case zh, en }

/// 轻量本地化：字符串直接写在中英文两版里，不依赖 .lproj 资源，改文案时一眼能对照。
/// 优先级：环境变量 ZZZ_LANG（截图/调试用）> 设置里的 app.language > 系统首选语言。
final class L10n {
    static var lang: AppLang = {
        if let env = ProcessInfo.processInfo.environment["ZZZ_LANG"],
           let l = AppLang(rawValue: env) { return l }
        let mode = UserDefaults.standard.string(forKey: "app.language") ?? "auto"
        if let l = AppLang(rawValue: mode) { return l }
        let pref = Locale.preferredLanguages.first ?? "en"
        return pref.hasPrefix("zh") ? .zh : .en
    }()
    static var isEN: Bool { lang == .en }
}

/// t(中文, English)
func t(_ zh: String, _ en: String) -> String { L10n.lang == .zh ? zh : en }

// MARK: - 关键词与状态

/// 运行时应用标识：从 Info.plist 读取，源码中不再硬编码作者命名空间。
/// 安装包的 bundle id 由 Info.plist / BUNDLE_ID 决定（本机沿用原有标识以保留权限），
/// 因此 LaunchAgent 标签、偏好域、通知名与升级前完全一致。
let appBundleID: String = Bundle.main.bundleIdentifier ?? "io.github.zzzqueue.monitor"

/// 排队弹窗**强特征**：出现即基本可判定（旧版「排队中…/前方排队人数/退出排队」
/// 与新版「排队中⋯/免费时长队列/前方 2025 人在排」都在覆盖范围内）
let queueKeywords = ["排队中", "排队人数", "退出排队", "取消排队", "正在排队",
                     "排队等待", "排队队列", "等候中", "前方排队", "队列准备中"]
/// 排队弹窗**弱特征**：单独出现不足以判定（启动器/活动页也可能写「排队」「队列」），
/// 必须再配合「人数/分钟/预计/等待/时长」这类上下文词。UI 改文案时按语义兜底。
let queueWeakKeywords = ["排队", "队列", "等候", "前方"]

/// 「排队人数」数值模式（正则；score 越大越可信）。
/// 与具体 UI 文案解耦：只要还保留「前方 / 人数 / N 人在排」这类语义就能读到数值，
/// 所以「前方排队人数 341 位」（旧版）和「前方2025人在排」（新版）都能命中。
let queueCountPatterns: [(pattern: String, score: Int)] = [
    (#"前方\s*排队人数[^\d\n]{0,4}(\d{1,7})"#, 100),          // 旧版：前方排队人数 341 位
    (#"前方\s*(\d{1,7})\s*(?:人|位|名)?\s*(?:在排|排队|等待|等候)"#, 96),  // 新版：前方2025人在排
    (#"排队人数[^\d\n]{0,4}(\d{1,7})"#, 92),                     // 泛指：排队人数：341
    (#"正排在\s*第?\s*(\d{1,7})"#, 94),                         // 目前正排在第12名, 共有30名玩家正在排队。
    (#"已排到\s*(\d{1,7})\s*位"#, 90),                          // 这条队列已排到 5 位
    (#"前方\s*(\d{1,7})\s*(?:人|位|名)"#, 88),                   // 前方 341 位
    (#"(?:排队|队列)[^\d\n]{0,3}(\d{1,7})\s*(?:人|位|名)"#, 70),  // 队列 341 人
    (#"(\d{1,7})\s*(?:人|位|名)\s*(?:在排|排队|等待|等候)"#, 60),  // 341 人在排（弱）
]
/// 付费/加速行关键词：这些行里也会写「0 人在排」（邦邦点 / 畅玩卡 / 画质切换），
/// 是排队人数的干扰项；按「同一行上下文」整体降权，避免把真人数读成 0。
let payRowKeywords = ["邦邦点", "畅玩卡", "典藏计划", "画质", "画面", "开通",
                      "购买", "充值", "立即开通", "秒速开玩"]

/// 正则取第 1..count 个捕获组（不匹配的组返回空串）
func regexGroups(_ pattern: String, in text: String, count: Int = 1) -> [[String]] {
    guard !text.isEmpty, let re = try? NSRegularExpression(pattern: pattern) else { return [] }
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
        (1...count).map { i in
            guard i < m.numberOfRanges, m.range(at: i).location != NSNotFound else { return "" }
            return ns.substring(with: m.range(at: i))
        }
    }
}

/// 正则取数字（ASCII 数字拼接后转 Int）
func regexInts(_ pattern: String, in text: String) -> [Int] {
    regexGroups(pattern, in: text).compactMap { g in
        let d = g[0].filter { $0.isASCII && $0.isNumber }
        return d.isEmpty ? nil : Int(d)
    }
}

/// 是否为排队画面（纯函数，可单测）。
/// 判定顺序：强特征 → 能解析出「前方 N 人在排」这类结构 → 弱特征 + 上下文词。
/// 这样即使运营把标题从「排队中」改成别的说法，只要还留着人数行就不会漏判。
func queueSignal(in text: String) -> Bool {
    if queueKeywords.contains(where: text.contains) { return true }
    if queueCountPatterns.contains(where: { $0.score >= 70 && !regexInts($0.pattern, in: text).isEmpty }) {
        return true
    }
    guard queueWeakKeywords.contains(where: text.contains) else { return false }
    return ["人数", "分钟", "预计", "等待", "时长"].contains(where: text.contains)
}
/// **强游戏信号**：只出现在真正的游戏画面（登录页/游戏内），优先级高于启动器关键词。
/// 依据《绝区零》登录页的真实稳定锚点：中下「点击进入游戏」按钮、登录弹窗「点击登录/切换账号」、
/// 右上「适龄提示 16+」、底部版本号；「点击屏幕」兼容主机/移动端文案。
/// 登录后/登录页的真实文字锚点；只放只有登录界面才会出现的短语，避免把启动器主页误判成游戏
/// （「进入游戏」单独出现不算——排队弹窗自己的说明就写「进入游戏后将使用免费时长」）。
let gameStrongKeywords = ["点击进入游戏", "点击进入", "点击登录", "切换账号", "健康游戏忠告",
                          "米哈游通行证", "扫码登录", "点击屏幕", "点击任意处", "立即登录", "退出登录",
                          "手机号注册", "短信验证码", "登出账号", "选择服务器", "选择账号",
                          "欢迎回来", "验证码登录",
                          // Windows 版客户端（云·绝区零 PC，Qt 登录页）的真实锚点：输入手机号 / 账号密码 / 保留登录记录
                          "输入手机号", "账号密码", "保留登录记录"]
/// 启动器主页特征（排队弹窗背后的页面）
let launcherKeywords = ["开始游戏", "畅玩卡", "典藏计划", "邦邦点", "免费时长", "全端支持", "充值", "立即开通"]
/// 较弱的游戏画面特征（放在启动器之后判断，避免启动器底部的适龄提示误判）
let loginKeywords = ["登录", "登入", "适龄提示"]
/// 进游戏前的网络提示：只匹配具体短语，避免启动器页脚的「网络文化经营许可证」误报
let networkKeywords = ["网络异常", "网络连接失败", "网络连接超时", "网络错误", "网络不稳定",
                       "连接失败", "连接已断开", "连接超时", "重新连接",
                       "登录超时", "排队失败", "排队已失效", "请检查网络", "无法连接",
                       "网络不佳", "网络较差", "网络连接中断", "连接中断", "与服务器断开",
                       "重新登录", "掉线", "网络不可用", "网络请求失败", "服务器繁忙",
                       "网络不给力", "网络差", "网络中断", "网络波动", "链接中断", "服务器连接中断",
                       "服务器出现异常", "服务异常", "登录失效", "登录已失效", "当前网络异常",
                       "当前网络状态不佳", "网络环境较差"]

/// 命中网络提示时返回命中的短语（纯函数，可单测）
func networkPrompt(in text: String) -> String? {
    networkKeywords.first { text.contains($0) }
}

/// 「游戏启动失败 / 排队已中止」弹窗（v1.2 新增）。
/// 根因：云·绝区零是 iOS 应用，在 Mac 上窗口不在当前桌面（其他桌面 / 别的应用全屏 / 最小化）
/// 约 35~40 秒后会被 RunningBoard 挂起，心跳中断 → 服务器判排队中止 → 回到前台时弹这个框。
/// 弹窗叠在启动器主页上，主页的「不限时长 / 免费时长」会被弱特征误判成「排队中」，所以必须先判它。
let queueAbortKeywords = ["排队已中止", "排队中止", "排队已终止", "队列已中止",
                          "排队人数爆满", "快速队列排队人数已满", "当前队列异常", "队列异常",
                          "账号已在其他设备开始排队", "已退出排队", "当前队列排队等待时间过长",
                          "云游戏排队异常"]

/// 命中「排队已中止」弹窗（纯函数，可单测）
func queueAbortSignal(in text: String) -> Bool {
    if queueAbortKeywords.contains(where: text.contains) { return true }
    // OCR 抖动兜底：弹窗标题 + 说明句里的稳定片段（任一组合）
    if text.contains("游戏启动失败"),
       text.contains("后台排队") || text.contains("设备息屏") || text.contains("请重新开启游戏") { return true }
    return text.contains("后台排队") && text.contains("网络断开")
}

/// 排队中止的具体原因（决定提醒标题与文案；来自云·绝区零 3.4 客户端文案）。
enum QueueAbortReason: String, Equatable {
    case aborted      // 游戏启动失败 / 排队已中止
    case userExit     // 已退出排队
    case otherDevice  // 账号已在其他设备开始排队
    case full         // 排队人数已满 / 等待时间过长
}

func queueAbortReason(of text: String) -> QueueAbortReason {
    if text.contains("已退出排队") { return .userExit }
    if text.contains("其他设备") { return .otherDevice }
    if text.contains("爆满") || text.contains("人数已满") || text.contains("等待时间过长") { return .full }
    return .aborted
}

/// 是否处于「登录 / 进入游戏」页面（纯函数，可单测）。
/// 云·绝区零 Windows 版客户端打开后先显示米哈游登录页（输入手机号 / 验证码 / 账号密码 / 进入游戏 / TapTap），
/// macOS 版登录页是「点击进入游戏 / 切换账号」。这类画面虽然归为 Game，但并不是「已经在游戏里」，
/// 不能因此让监控休眠，否则随后排队时不会提醒。实测文案来自 Windows 客户端「Zenless Zone Zero Cloud.exe」登录页。
let loginPageKeywords = ["登录", "登入", "验证码", "扫码", "账号密码", "输入手机号",
                         "点击进入游戏", "点击进入", "点击任意处", "点击屏幕", "切换账号",
                         "欢迎回来", "保留登录记录", "选择服务器", "点击登录", "TapTap"]

func loginPageSignal(in text: String) -> Bool {
    loginPageKeywords.contains(where: text.contains)
}

/// 排队界面消失后，该发哪一种「进入游戏」提醒（纯函数，可单测）
enum QueueGoneAlertKind: Equatable {
    case loginScreen          // 已读到登录页强特征（点击进入游戏 / 切换账号 / 手机号登录…）
    case networkPrompt(String) // 排队结束但画面是网络提示（如「网络异常，请稍后重试」）
    case changed              // 其他画面（启动器主页 / 加载 / 黑屏）
}

func queueGoneAlertKind(strongGame: Bool, networkHit: String?) -> QueueGoneAlertKind {
    if strongGame { return .loginScreen }
    if let h = networkHit, !h.isEmpty { return .networkPrompt(h) }
    return .changed
}

/// 排队页面消失判定（纯函数，可单测）：
/// 第一次看到非排队画面 → 2 秒后再确认；仍然非排队 → 弹窗。
/// 游戏/启动器/网络提示 1 秒即可确认；完全读不到文字（黑屏/加载帧）容易是 OCR 单帧瞬断，等 4 秒再确认。
/// 这样既不会因单帧闪烁误报，也不会死等游戏画面。
func queueGoneDecision(seenQueue: Bool, notified: Bool, state: ScreenState,
                       since: Date?, now: Date) -> (start: Bool, fire: Bool) {
    // 中止弹窗（.queueAborted）由专门分支提醒，不走「排队界面已变化」的通用路径
    guard seenQueue, !notified, state != .queueing, state != .queueAborted else { return (false, false) }
    guard let s = since else { return (true, false) }
    let need: TimeInterval = (state == .unreadable) ? 4.0 : 1.0
    return (false, now.timeIntervalSince(s) >= need)
}

enum ScreenState: Equatable, CustomStringConvertible {
    case queueing        // 排队中
    case queueAborted    // 排队已中止弹窗（游戏启动失败 / 排队已中止）
    case launcherHome    // 启动器主页
    case game            // 云游戏画面
    case unreadable      // 没有可读文字（加载中/截图异常）

    var description: String {
        switch self {
        case .queueing:      return t("排队中", "Queueing")
        case .queueAborted:  return t("排队已中止", "Queue aborted")
        case .launcherHome:  return t("启动器主页", "Launcher home")
        case .game:          return t("游戏画面", "Game screen")
        case .unreadable:    return t("无可读文字", "No readable text")
        }
    }
}

/// 单条 OCR 结果及其归一化包围盒（原点左下，Vision 原生坐标系）
struct OCRItem {
    let text: String
    let box: CGRect
}

func cjkCount(_ s: String) -> Int {
    s.unicodeScalars.filter { (0x4E00...0x9FFF).contains($0.value) }.count
}

func classify(_ text: String) -> ScreenState {
    if queueAbortSignal(in: text) { return .queueAborted }   // 先于排队判定：弹窗叠在启动器主页上
    if queueSignal(in: text) { return .queueing }
    // 强游戏信号优先：进入游戏后即使还能读到启动器残留文字，也应判为游戏
    if gameStrongKeywords.contains(where: text.contains) { return .game }
    if launcherKeywords.contains(where: text.contains) { return .launcherHome }
    if loginKeywords.contains(where: text.contains) || cjkCount(text) >= 3 { return .game }
    return .unreadable
}

/// 两块包围盒是否同一行（y 区间重叠 ≥ 35%）
func sameRow(_ a: CGRect, _ b: CGRect) -> Bool {
    let overlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
    return overlap > max(a.height, b.height, 0.0001) * 0.35
}

/// 与某块同一行的所有文字（用于判断这一行是不是付费/加速行）
func rowTexts(_ items: [OCRItem], at box: CGRect) -> [String] {
    items.filter { sameRow($0.box, box) }.map(\.text)
}

/// 一整段文字基本只是个数字（容忍图标/单位，排除时间与价格）
func bareNumber(_ s: String) -> Int? {
    let digits = s.filter { $0.isASCII && $0.isNumber }
    guard !digits.isEmpty, digits.count <= 7 else { return nil }
    guard s.count - digits.count <= 4 else { return nil }
    if ["分钟", "小时", "秒", "元", "点", "%"].contains(where: s.contains) { return nil }
    return Int(digits)
}

/// 是否「排队人数」这类标签（用于几何兜底：标签与数值被 OCR 拆成两条时）
func isQueueLabel(_ s: String) -> Bool {
    ["排队", "队列", "前方", "人数"].contains(where: s.contains)
}

/// 几何提取「前方排队人数」数值（纯函数，可单元测试）。
/// 分三层，与 OCR 读取顺序、与具体 UI 文案都无关：
/// 1) **文本层多模式打分**：新版「前方2025人在排」、旧版「前方排队人数 341 位」都直接命中；
/// 2) **干扰项降权**：付费/加速行（邦邦点、畅玩卡、画质切换）里也写「0 人在排」，
///    同行出现这些词就从该候选里扣分，避免把真人数读成 0；
/// 3) **几何兜底**：标签和数值被拆成两条时，取同一行、标签右侧的纯数字块。
/// 同分不同值 → 返回 nil（宁可少显示，不显示错值）。
func extractQueueCount(items: [OCRItem]) -> Int? {
    var cand: [(value: Int, score: Int)] = []

    for it in items {
        let row = rowTexts(items, at: it.box)
        let payRow = row.contains { line in payRowKeywords.contains(where: line.contains) }
        let idRow = it.text.contains("通行证") || it.text.contains("账号")

        for p in queueCountPatterns {
            for v in regexInts(p.pattern, in: it.text) {
                var s = p.score
                if payRow { s -= 70 }
                if idRow { s -= 200 }
                cand.append((v, s))
            }
        }

        // 几何兜底：标签在左、数值在右，两条分开（旧版 UI 的常见切分）
        if isQueueLabel(it.text) {
            for other in items where other.text != it.text || other.box != it.box {
                guard sameRow(other.box, it.box) else { continue }
                guard other.box.minX >= it.box.minX + it.box.width * 0.2 else { continue }
                guard let v = bareNumber(other.text) else { continue }
                cand.append((v, payRow ? 40 : 80))
            }
        }
    }

    guard let top = cand.map(\.score).max(), top > 0 else { return nil }
    let best = cand.filter { $0.score == top }
    guard Set(best.map(\.value)).count == 1 else { return nil }
    return best[0].value
}

/// 界面上「（前方 N 位 · 预计 X 分钟）」的拼接（三处复用，缺哪个就省哪个）
func queueSummary(count: Int?, eta: String?) -> String {
    switch (count, eta) {
    case let (c?, e?): return t("（前方 \(c) 位 · 预计 \(e)）", " (\(c) ahead · ETA \(e))")
    case let (c?, nil): return t("（前方 \(c) 位）", " (\(c) ahead)")
    case let (nil, e?): return t("（预计 \(e)）", " (ETA \(e))")
    default: return ""
    }
}

/// 预计等待时间（纯函数）：兼容「约等122分钟」「>90 分钟」「1 小时 30 分」「约 2 小时」。
/// 只用于展示与日志，读不到就返回 nil，绝不影响人数判定。
/// 新版界面弹窗背后还露着启动器页的「免费时长 577 分钟」，所以按「上下文词加分 + 排除时长宣传行」挑最可信的一条。
func extractQueueETA(items: [OCRItem]) -> String? {
    let etiContext = ["约等", "预计", "约", "等待", "剩余", "还需", "大约"]
    // 注意：「免费时长」不能单独当广告词——排队弹窗自己的标题就是「免费时长队列」
    let adWords = ["不限时长", "剩余免费", "时长卡", "畅玩卡"]
    var best: (score: Int, text: String)?
    func consider(_ score: Int, _ text: String) {
        if best == nil || score > best!.score { best = (score, text) }
    }
    for it in items {
        let row = rowTexts(items, at: it.box).joined(separator: " ")
        if adWords.contains(where: { row.contains($0) || it.text.contains($0) }) { continue }
        let score = 50 + (etiContext.contains(where: { it.text.contains($0) }) ? 20 : 0)
                        + (etiContext.contains(where: { row.contains($0) }) ? 10 : 0)
        for g in regexGroups(#"(\d{1,3})\s*小时\s*(?:(\d{1,3})\s*分)?"#, in: it.text, count: 2) {
            guard let h = Int(g[0]) else { continue }
            consider(score + 2, g[1].isEmpty ? "\(h) 小时" : "\(h) 小时 \(g[1]) 分")
        }
        for g in regexGroups(#"([>＞≥⩾]?)\s*(\d{1,4})\s*分钟"#, in: it.text, count: 2) {
            guard let m = Int(g[1]), m < 10000 else { continue }
            let sym = g[0].isEmpty ? "" : (g[0].contains("≥") || g[0].contains("⩾") ? "≥" : ">")
            consider(score + (sym.isEmpty ? 0 : 2), "\(sym)\(m) 分钟")
        }
    }
    if let b = best { return b.text }
    // 兜底：标签与数值被 OCR 拆成两条时，退回整段文本匹配
    let text = items.map(\.text).joined(separator: " ")
    for g in regexGroups(#"(\d{1,3})\s*小时\s*(?:(\d{1,3})\s*分)?"#, in: text, count: 2) {
        guard let h = Int(g[0]) else { continue }
        return g[1].isEmpty ? "\(h) 小时" : "\(h) 小时 \(g[1]) 分"
    }
    for g in regexGroups(#"([>＞≥⩾]?)\s*(\d{1,4})\s*分钟"#, in: text, count: 2) {
        guard let m = Int(g[1]), m < 10000 else { continue }
        let sym = g[0].isEmpty ? "" : (g[0].contains("≥") || g[0].contains("⩾") ? "≥" : ">")
        return "\(sym)\(m) 分钟"
    }
    return nil
}

/// 是否该发「临近提醒」（纯函数，可单元测试）
/// 语义与界面文案一致：前方人数「少于」阈值才提醒；同一次排队只提醒一次。
func shouldNearAlert(count: Int, threshold: Int, alreadyNotified: Bool, enabled: Bool) -> Bool {
    enabled && !alreadyNotified && count < max(1, threshold)
}

/// 人数少时自动加快识别（纯函数）：少于阈值时把间隔压到用户设定的加速值；
/// 永远不会比用户设置的基础间隔更慢（min），也不会快于 5 秒。
func acceleratedInterval(base: Int, fastThreshold: Int, fastInterval: Int,
                         enabled: Bool, count: Int?) -> Int {
    guard enabled, let c = count else { return base }
    guard c < max(1, fastThreshold) else { return base }
    return min(base, max(5, fastInterval))
}

/// 临近提醒状态机（纯函数）：需要连续 2 次读到低于阈值才触发，
/// 避免 OCR 把 2 位数误读成 1 位造成假警报。返回（更新后的连续低值次数, 是否触发）。
func nearAlertUpdate(count: Int, threshold: Int, lowHits: Int,
                     alreadyNotified: Bool, enabled: Bool) -> (hits: Int, fire: Bool) {
    let th = max(1, threshold)
    let hits = count < th ? lowHits + 1 : 0
    let fire = hits >= 2 && shouldNearAlert(count: count, threshold: th,
                                            alreadyNotified: alreadyNotified, enabled: enabled)
    return (hits, fire)
}

/// 排队弹窗消失后的观察期决策（纯函数，可单测）。
/// 云流在排队结束瞬间常先闪一帧启动器主页，不能立刻丢掉「本队在排队」的状态，
/// 否则下一帧登录页会被误判为「本来就在游戏中」而漏发提醒。
func postQueueAction(seenQueue: Bool, notified: Bool, deadline: Date?, now: Date)
    -> (keepQueue: Bool, needsDeadline: Bool, expired: Bool) {
    guard seenQueue, !notified else { return (false, false, false) }
    guard let d = deadline else { return (true, true, false) }
    if now > d { return (false, false, true) }
    return (true, false, false)
}

// MARK: - 日志（stdout + 文件双写；双击启动 .app 时 stdout 不可见，文件是唯一日志）

extension Notification.Name {
    static let monitorLogLine = Notification.Name("monitorLogLine")
    static let notifyAuthChanged = Notification.Name("notifyAuthChanged")
}

let logFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f
}()

private let logLock = NSLock()

/// 日志脱敏：账号 ID / 超长数字自动打码。
/// 云游戏启动器画面里带「通行证ID：…」，OCR 预览会把它带进日志；日志又常被粘贴到 Issue，
/// 所以在写文件/打印前统一处理。
func maskSensitive(_ s: String) -> String {
    var out = s
    let rules = [
        ("通行证\\s*ID\\s*[：:]?\\s*\\d+", "通行证ID：***"),
        ("\\b\\d{9,}\\b", "***"),
    ]
    for (pattern, template) in rules {
        if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            out = re.stringByReplacingMatches(in: out,
                                              range: NSRange(out.startIndex..., in: out),
                                              withTemplate: template)
        }
    }
    return out
}

func log(_ msg: String) {
    let line = "[\(logFormatter.string(from: Date()))] \(maskSensitive(msg))"
    logLock.lock()
    defer { logLock.unlock() }
    print(line)
    fflush(stdout)
    NotificationCenter.default.post(name: .monitorLogLine, object: nil, userInfo: ["line": line])
    guard let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
    let dir = lib.appendingPathComponent("Logs", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // 测试实例（ZZZ_INSTANCE_SUFFIX / ZZZ_LOG_FILE）可把日志写到别处，避免污染正式实例的日志
    let file = dir.appendingPathComponent(ProcessInfo.processInfo.environment["ZZZ_LOG_FILE"] ?? "云绝区零排队监控.log")
    // 日志轮转：超过 4MB 保留一份 .1，避免长期运行无限增长
    if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int,
       size > 4_000_000 {
        let backup = dir.appendingPathComponent(file.lastPathComponent + ".1")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.moveItem(at: file, to: backup)
    }
    if !FileManager.default.fileExists(atPath: file.path) {
        FileManager.default.createFile(atPath: file.path, contents: nil)
    }
    if let h = try? FileHandle(forWritingTo: file) {
        defer { try? h.close() }
        _ = h.seekToEndOfFile()
        h.write((line + "\n").data(using: .utf8) ?? Data())
    }
}

// MARK: - 窗口定位（只读窗口列表，不改变任何窗口层级）

struct GameWindow {
    let id: CGWindowID
    let title: String
    let owner: String
    let bounds: CGRect
    let isOnScreen: Bool
    let pid: pid_t     // 窗口所属进程（后台守护用它读取挂起计数）
}

func layer0Windows() -> [[String: Any]] {
    let raw = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return raw.filter { ($0[kCGWindowLayer as String] as? Int) == 0 }
}

/// 绑定信息是否匹配某个正在运行的应用（纯函数，可单测）。
/// Bundle ID 或应用路径任一相同即可：客户端改名、版本更新、移动位置后仍能对上。
func appMatchesBinding(name: String, bundleID: String?, bundlePath: String?,
                       boundName: String, boundBundleID: String, boundPath: String) -> Bool {
    if !boundBundleID.isEmpty, (bundleID ?? "") == boundBundleID { return true }
    if !boundPath.isEmpty, let p = bundlePath, p == boundPath { return true }
    return false
}

/// 正在运行的应用是否就是用户绑定的云·绝区零
func isBoundGameApp(_ app: NSRunningApplication) -> Bool {
    let s = Settings.shared
    guard s.hasBinding else { return false }
    return appMatchesBinding(name: app.localizedName ?? "", bundleID: app.bundleIdentifier,
                             bundlePath: app.bundleURL?.path, boundName: s.boundGameName,
                             boundBundleID: s.boundGameBundleID, boundPath: s.boundGamePath)
}

/// 窗口所属进程是否是绑定的游戏（绑定后精准定位用）
func pidMatchesBoundGame(_ pid: pid_t) -> Bool {
    guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return false }
    return isBoundGameApp(app)
}

/// 找到某个进程的「主窗口」（绑定检测用：同进程可能有多个窗口，取最大且像样的那个）
func primaryWindow(for pid: pid_t) -> GameWindow? {
    var best: GameWindow?
    var bestArea: CGFloat = 0
    for w in layer0Windows() where (w[kCGWindowOwnerPID as String] as? Int) == Int(pid) {
        let d = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        func v(_ k: String) -> CGFloat { CGFloat((d[k] as? NSNumber)?.doubleValue ?? 0) }
        let bounds = CGRect(x: v("X"), y: v("Y"), width: v("Width"), height: v("Height"))
        guard bounds.width >= 160, bounds.height >= 120 else { continue }
        let area = bounds.width * bounds.height
        guard area > bestArea else { continue }
        bestArea = area
        best = GameWindow(id: CGWindowID(truncatingIfNeeded: (w[kCGWindowNumber as String] as? Int) ?? 0),
                          title: w[kCGWindowName as String] as? String ?? "",
                          owner: w[kCGWindowOwnerName as String] as? String ?? "",
                          bounds: bounds,
                          isOnScreen: (w[kCGWindowIsOnscreen as String] as? Bool) ?? false,
                          pid: pid)
    }
    return best
}

func findGameWindow(filter: String) -> GameWindow? {
    let myPID = Int(getpid())
    var hits: [GameWindow] = []
    for w in layer0Windows() {
        // 排除本进程自己的窗口（主界面/设置窗口标题都含「绝区零」，会误抓自己导致永远识别不到游戏）
        if (w[kCGWindowOwnerPID as String] as? Int) == myPID { continue }
        let owner = w[kCGWindowOwnerName as String] as? String ?? ""
        let title = w[kCGWindowName as String] as? String ?? ""
        if owner.contains("排队监控") || title.contains("排队监控") { continue }   // 双保险
        let primaryMatch = title.contains(filter) || owner.contains(filter)
        // 兜底：客户端更新后窗口名可能变英文，但进程仍是 com.miHoYo.cloudgames.Nap
        let pid = pid_t((w[kCGWindowOwnerPID as String] as? Int) ?? 0)
        let fallbackMatch = (filter == "绝区零") && isCloudGameProcess(pid)
        // 用户绑定的应用优先：即使客户端以后改名 / 换包名，也按绑定精确定位
        let boundMatch = pidMatchesBoundGame(pid)
        guard primaryMatch || fallbackMatch || boundMatch else { continue }
        let num = (w[kCGWindowNumber as String] as? Int) ?? 0
        let d = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        func v(_ k: String) -> CGFloat { CGFloat((d[k] as? NSNumber)?.doubleValue ?? 0) }
        let bounds = CGRect(x: v("X"), y: v("Y"), width: v("Width"), height: v("Height"))
        let onScreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? false
        hits.append(GameWindow(id: CGWindowID(truncatingIfNeeded: num),
                               title: title, owner: owner, bounds: bounds, isOnScreen: onScreen, pid: pid))
    }
    // 多个命中时优先：在屏 > 标题带「云」
    func rank(_ w: GameWindow) -> Int {
        (w.isOnScreen ? 2 : 0) + (w.title.contains("云") ? 1 : 0)
    }
    return hits.max { rank($0) < rank($1) }
}

func windowCandidatesSummary() -> String {
    guard !layer0Windows().isEmpty else { return t("（无）", "(none)") }
    return layer0Windows().prefix(15).map { w in
        let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
        let title = w[kCGWindowName as String] as? String ?? ""   // 无屏幕录制权限时标题可能为空
        return t("\(owner)/「\(title)」", "\(owner)/\"\(title)\"")
    }.joined(separator: t("、", ", "))
}

// MARK: - 后台守护（v1.2）：窗口可见性 / 进程挂起的精确检测
//
// 背景（本机 macOS 27 实测，证据见 HANDOVER §12）：
// · 云·绝区零（com.miHoYo.cloudgames.Nap）是 iOS 应用。窗口只要不在当前 Space（其他桌面 / 别的应用
//   原生全屏 / 最小化），UIKit 就把应用切到后台（onInvisibleSpace: 1）；约 35~40 秒后 RunningBoard
//   用 task_suspend 挂起进程，网络心跳随之中断，服务器判「排队已中止」。
//   窗口重新出现在当前 Space（或被激活）才会恢复运行。
// · 窗口被同桌面的其他窗口完全盖住不算后台：应用仍是前台活跃，不会被挂起。
// · 外部进程阻止不了也唤不醒：App Nap 开关 / 电源断言 / 截图 / AX 查询 / 事件投递 / Apple Events /
//   不激活的 LaunchServices 重开，实测都不会让系统跳过或解除这次挂起；改别的应用窗口所属桌面的
//   私有接口跨进程返回「无权限」。
// 所以这里做的是「精确知情 + 及时预警」：一离开桌面、一被挂起就告诉用户，而不是几小时后回来看才发现失败。

/// 游戏进程的 task 挂起计数：>0 表示已被系统挂起（task_suspend）。读不到（进程已退出 / 无权限）返回 nil。
/// 只需 task_name 权限，本机对 App Store 的 iOS 应用可用；每次调用都会释放端口，不留泄漏。
func taskSuspendCount(pid: pid_t) -> Int? {
    var port: mach_port_t = 0
    guard pid > 0, task_name_for_pid(mach_task_self_, pid, &port) == KERN_SUCCESS else { return nil }
    defer { mach_port_deallocate(mach_task_self_, port) }
    var info = task_basic_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(port, task_flavor_t(TASK_BASIC_INFO_64), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return nil }
    return Int(info.suspend_count)
}

/// 某个窗口此刻是否在当前 Space 上。只查这一个窗口，开销很小，适合高频轮询。
/// ⚠️ 按编号查询时，系统默认返回的是「相对该窗口的一组其他窗口」而不是它自己（实测返回 11~12 条），
/// 必须加 .optionIncludingWindow 并逐条比对编号；窗口不在当前 Space 时返回空列表。
func windowIsOnScreen(_ windowID: CGWindowID) -> Bool {
    guard windowID != 0,
          let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
          let w = list.first(where: { ($0[kCGWindowNumber as String] as? Int) == Int(windowID) }) else { return false }
    return (w[kCGWindowIsOnscreen as String] as? Bool) ?? false
}

/// 后台守护在一个轮询点该做什么（纯函数，可单测）。
/// 排队中：被系统挂起 → 立刻提醒（不看窗口是否可见）；窗口不在当前桌面 → 待满 20 秒先轻提示一次
/// （刚切走一下不打扰）。同一段后台时间各只提醒一次，窗口回到当前桌面且恢复运行后重置。
enum GuardEvent: Equatable { case none, invisible, suspended }

func guardDecision(queueing: Bool, enabled: Bool, visible: Bool, suspended: Bool,
                   hiddenSeconds: TimeInterval, invisibleNotified: Bool, suspendedNotified: Bool) -> GuardEvent {
    guard enabled, queueing else { return .none }
    if suspended { return suspendedNotified ? .none : .suspended }
    guard !visible else { return .none }
    if invisibleNotified || hiddenSeconds < 20 { return .none }
    return .invisible
}

/// 一段「游戏不在当前桌面」时间内的提醒状态（值类型，便于单测「只响一次」）。
/// 规则：
/// · 窗口回到当前桌面且恢复运行 → 清零，下一次离开重新计；
/// · 被挂起只在第一次报。之后哪怕被系统短暂唤醒又挂起，只要窗口还没回来就不重复；
/// · 不在桌面但还没被挂起 → 满 20 秒轻提示一次。
struct GuardEpisode {
    private(set) var hiddenSince: ContinuousClock.Instant?
    private(set) var invisibleNotified = false
    private(set) var suspendedNotified = false

    mutating func reset() {
        hiddenSince = nil
        invisibleNotified = false
        suspendedNotified = false
    }

    /// 返回这次轮询该做的事
    mutating func poll(visible: Bool, suspended: Bool, now: ContinuousClock.Instant) -> GuardEvent {
        if visible, !suspended {
            reset()
            return .none
        }
        if hiddenSince == nil { hiddenSince = now }
        let hidden = Double(hiddenSince!.duration(to: now).components.seconds)
        let event = guardDecision(queueing: true, enabled: true, visible: visible, suspended: suspended,
                                  hiddenSeconds: hidden, invisibleNotified: invisibleNotified,
                                  suspendedNotified: suspendedNotified)
        switch event {
        case .none:       break
        case .invisible:  invisibleNotified = true
        case .suspended:  suspendedNotified = true
        }
        return event
    }
}

// MARK: - 后台截图（不抢焦点）

enum CaptureError: Error { case windowNotFound }

func msSince(_ t: DispatchTime) -> Int {
    Int(Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e6)
}

// MARK: - OCR（系统 Vision，支持中文；返回全文 + 带包围盒的逐条结果）

func recognizeText(_ image: CGImage) throws -> (text: String, observations: [OCRItem]) {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["zh-Hans", "en-US"]
    request.usesLanguageCorrection = false
    try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    let items: [OCRItem] = (request.results ?? []).compactMap { obs in
        guard let top = obs.topCandidates(1).first else { return nil }
        let bb = obs.boundingBox   // 归一化，原点左下
        return OCRItem(text: top.string,
                       box: CGRect(x: bb.minX, y: bb.minY, width: bb.width, height: bb.height))
    }
    return (items.map(\.text).joined(separator: "\n"), items)
}

// MARK: - 画面动/静检测（辅助确认：云游戏是持续变化的视频流，启动器主页基本静止）

func grayBytes(_ image: CGImage, w: Int = 48, h: Int = 30) -> [UInt8]? {
    var buf = [UInt8](repeating: 0, count: w * h)
    let drawn = buf.withUnsafeMutableBytes { raw -> Bool in
        guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return drawn ? buf : nil
}

func meanAbsDiff(_ a: [UInt8], _ b: [UInt8], w: Int = 48, h: Int = 30) -> Double {
    guard a.count == b.count, a.count == w * h else { return 0 }
    var sum = 0
    for i in 0..<a.count { sum += abs(Int(a[i]) - Int(b[i])) }
    return Double(sum) / Double(a.count)
}

// MARK: - 系统通知

@discardableResult
func sendNotification(title: String, message: String, sound: Bool = true) -> Bool {
    func q(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
               .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    var script = "display notification \(q(message)) with title \(q(title))"
    if sound { script += " sound name \"Glass\"" }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", script]
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

// MARK: - 系统通知（UNUserNotificationCenter：归属本应用，可在系统设置中自定义提醒样式）

/// GUI 模式标记：横幅通知走系统 UN 通道；命令行模式走 osascript
var runningAsGUIApp = false

enum AppNotifications {
    /// 授权状态缓存（后台回调写入，主线程读取；用锁保护）
    private static let stateLock = NSLock()
    private static var _status: UNAuthorizationStatus = .notDetermined
    private static var _lastError: String?
    private static var _didLogResult = false

    static var status: UNAuthorizationStatus {
        stateLock.lock(); defer { stateLock.unlock() }
        return _status
    }
    /// 「可用」= 已授权或临时授权；其余（未决定/被拒）一律视为横幅不可用
    static var authorized: Bool { status == .authorized || status == .provisional }
    /// 裸二进制（不在 .app 包里，比如项目目录里直接跑自检 / --once）调用 UNUserNotificationCenter.current()
    /// 在 macOS 27 上会直接抛 NSException 崩溃（bundleProxyForCurrentProcess is nil）。命令行/自检路径必须先判断。
    static var isAvailable: Bool { Bundle.main.bundleURL.pathExtension == "app" }
    static var lastError: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _lastError
    }

    static func describe(_ s: UNAuthorizationStatus) -> String {
        switch s {
        case .authorized:    return t("已允许", "allowed")
        case .denied:        return t("已拒绝", "denied")
        case .notDetermined: return t("尚未询问", "not asked yet")
        case .provisional:   return t("临时授权", "provisional")
        case .ephemeral:     return t("临时会话授权", "ephemeral")
        @unknown default:    return t("未知状态(\(s.rawValue))", "unknown(\(s.rawValue))")
        }
    }

    private static func store(_ s: UNAuthorizationStatus, error: String? = nil) {
        stateLock.lock()
        _status = s
        if let error { _lastError = error }
        stateLock.unlock()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .notifyAuthChanged, object: nil)
        }
    }

    /// 首次启动请求通知权限（系统弹一次「允许通知」）
    static func bootstrap() {
        guard isAvailable else { return }   // 裸二进制：没有通知中心，提醒全部走兜底通道
        let center = UNUserNotificationCenter.current()
        center.delegate = NotificationDelegate.shared   // 关键：应用在前台时也展示横幅
        center.getNotificationSettings { s in store(s.authorizationStatus) }
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error {
                log(t("🔔 通知授权请求失败: \(error.localizedDescription)", "🔔 Notification authorization failed: \(error.localizedDescription)"))
            }
            center.getNotificationSettings { s in
                store(s.authorizationStatus, error: error?.localizedDescription)
                log(granted ? "🔔 通知权限：已授权（横幅可用）"
                            : "🔔 通知权限：未授权（横幅不可用，提醒会自动改用弹窗）")
                if !granted {
                    log(t("   如需横幅：系统设置 › 通知 ›「云绝区零排队监控」→ 允许通知（应用内设置窗口有直达按钮）",
                      "   To enable banners: System Settings › Notifications › ZZZ Queue Monitor → Allow (there is a shortcut in the app's Settings)"))
                }
            }
        }
    }

    /// 重新读取授权状态（用户去系统设置改过之后刷新）
    static func refresh() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().getNotificationSettings { s in
            store(s.authorizationStatus)
        }
    }

    /// 同步读取授权状态（命令行诊断用）
    static func loadStatusSync(timeout: TimeInterval = 2) {
        guard isAvailable else { return }   // 裸二进制：保持 .notDetermined，提醒会自动走兜底通道
        let sem = DispatchSemaphore(value: 0)
        var st: UNAuthorizationStatus = .notDetermined
        UNUserNotificationCenter.current().getNotificationSettings { s in
            st = s.authorizationStatus
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeout)
        store(st)
    }

    /// 再次请求权限：已拒绝时系统不会再弹窗，这里直接引导去系统设置
    @MainActor
    static func requestAgain() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error { log(t("🔔 重新请求通知权限失败: \(error.localizedDescription)", "🔔 Re-requesting notification permission failed: \(error.localizedDescription)")) }
            UNUserNotificationCenter.current().getNotificationSettings { s in
                store(s.authorizationStatus, error: error?.localizedDescription)
                if granted {
                    log(t("🔔 通知权限：已授权（横幅可用）", "🔔 Notifications: allowed (banners available)"))
                } else {
                    log(t("🔔 仍无通知权限（\(describe(s.authorizationStatus))）→ 打开系统设置",
                          "🔔 Still no notification permission (\(describe(s.authorizationStatus))) → opening System Settings"))
                    DispatchQueue.main.async { openSystemSettings() }
                }
            }
        }
    }

    @MainActor
    static func openSystemSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.Notifications-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.notifications",
        ]
        for s in urls {
            if let u = URL(string: s), NSWorkspace.shared.open(u) { return }
        }
    }

    static func post(title: String, message: String, sound: Bool) {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = message
        if sound { content.sound = UNNotificationSound.default }
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { error in
            if let error { log(t("⚠️ 系统通知投递失败: \(error.localizedDescription)（弹窗提醒不受影响）",
                                       "⚠️ Failed to deliver a system notification: \(error.localizedDescription) (panel alerts are unaffected)")) }
        }
    }
}

/// 前台也展示横幅/播放声音/进通知中心（没有它，应用是前台时横幅会被系统吞掉）
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler:
                                    @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }
}

/// 横幅通知：GUI 模式走系统 UN 通道（归属「云绝区零排队监控」），命令行模式走 osascript
func notifyBanner(title: String, message: String, sound: Bool = true) {
    if ProcessInfo.processInfo.environment["ZZZ_NO_NOTIFY"] == "1" { return }   // 测试实例静音
    if runningAsGUIApp {
        AppNotifications.post(title: title, message: message, sound: sound)
    } else {
        _ = sendNotification(title: title, message: message, sound: sound)
    }
}

// MARK: - 设置（UserDefaults 持久化，GUI 与命令行共享）

enum NotifyStyle: String {
    case banner   // 系统通知横幅（自动消失）
    case alert    // 浮动弹窗（手动关闭）
    case both     // 两者同时

    var description: String {
        switch self {
        case .banner: return t("横幅", "Banner")
        case .alert:  return t("弹窗", "Panel")
        case .both:   return t("横幅+弹窗", "Banner + Panel")
        }
    }
}

final class Settings {
    static let shared = Settings()
    /// 偏好域：应用自身域（即 bundle id）。用 UserDefaults.standard 即可；
    /// 若用 UserDefaults(suiteName: 自身 bundle id)，新版 macOS 会告警且可能不生效。
    private let d: UserDefaults = {
        if Bundle.main.bundleIdentifier != nil { return .standard }
        return UserDefaults(suiteName: "io.github.zzzqueue.monitor") ?? .standard
    }()
    /// 会话级覆盖（--interval 命令行参数），不落盘
    var sessionInterval: Int? = nil

    var notifyStyle: NotifyStyle {
        get { NotifyStyle(rawValue: d.string(forKey: "notify.style") ?? "") ?? .banner }
        set { d.set(newValue.rawValue, forKey: "notify.style") }
    }
    var soundOn: Bool {
        get { d.object(forKey: "notify.sound") as? Bool ?? true }
        set { d.set(newValue, forKey: "notify.sound") }
    }
    var storedInterval: Int {
        get { d.object(forKey: "monitor.interval") as? Int ?? 60 }
        set { d.set(newValue, forKey: "monitor.interval") }
    }
    var followGame: Bool {
        get { d.object(forKey: "follow.game") as? Bool ?? true }
        set { d.set(newValue, forKey: "follow.game") }
    }
    /// 临近提醒：快到号时额外提醒一次
    var nearAlertEnabled: Bool {
        get { d.object(forKey: "near.enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "near.enabled") }
    }
    /// 阈值：前方人数「少于」该值时提醒（默认 5 → 4/3/2/1/0 位时触发）
    var nearAlertCount: Int {
        get { max(1, min(99, d.object(forKey: "near.count") as? Int ?? 5)) }
        set { d.set(max(1, min(99, newValue)), forKey: "near.count") }
    }
    /// 监控期间是否阻止系统空闲休眠（默认开：整夜排队也能识别；关掉更省电但可能中断）
    var keepAwake: Bool {
        get { d.object(forKey: "power.keepawake") as? Bool ?? true }
        set { d.set(newValue, forKey: "power.keepawake") }
    }
    /// 后台守护（v1.2）：排队期间游戏窗口不可见 / 被系统挂起时立即预警，并识别「排队已中止」弹窗（默认开）
    var guardEnabled: Bool {
        get { d.object(forKey: "guard.enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "guard.enabled") }
    }
    /// 人数少时自动加快识别
    var fastEnabled: Bool {
        get { d.object(forKey: "fast.enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "fast.enabled") }
    }
    /// 触发加速的人数阈值（少于该值 → 加速）
    var fastThreshold: Int {
        get { max(1, min(99, d.object(forKey: "fast.threshold") as? Int ?? 10)) }
        set { d.set(max(1, min(99, newValue)), forKey: "fast.threshold") }
    }
    /// 加速后的识别间隔（秒，默认 30）
    var fastInterval: Int {
        get { max(5, min(120, d.object(forKey: "fast.interval") as? Int ?? 30)) }
        set { d.set(max(5, min(120, newValue)), forKey: "fast.interval") }
    }
    /// 界面语言：auto / zh / en（切换后需重启应用）
    var languageMode: String {
        get { d.string(forKey: "app.language") ?? "auto" }
        set { d.set(newValue, forKey: "app.language") }
    }
    // —— 游戏绑定（首次使用引导：从正在运行的应用里选择云·绝区零）——
    /// 绑定的应用显示名（仅用于界面展示；匹配靠 Bundle ID / 路径）
    var boundGameName: String {
        get { d.string(forKey: "bind.game.name") ?? "" }
        set { d.set(newValue, forKey: "bind.game.name") }
    }
    var boundGameBundleID: String {
        get { d.string(forKey: "bind.game.bundleid") ?? "" }
        set { d.set(newValue, forKey: "bind.game.bundleid") }
    }
    var boundGamePath: String {
        get { d.string(forKey: "bind.game.path") ?? "" }
        set { d.set(newValue, forKey: "bind.game.path") }
    }
    /// 用户完成绑定或明确点了「稍后再说」→ 不再自动弹出首次引导
    var onboardDismissed: Bool {
        get { d.bool(forKey: "bind.onboarded") }
        set { d.set(newValue, forKey: "bind.onboarded") }
    }
    var hasBinding: Bool { !boundGameBundleID.isEmpty || !boundGamePath.isEmpty }
    var intervalEffective: Int {
        if let s = sessionInterval { return max(5, min(600, s)) }
        return max(15, min(300, storedInterval))
    }
}

/// 写入绑定信息（界面与调试命令共用）
func saveGameBinding(name: String, bundleID: String, path: String) {
    let s = Settings.shared
    s.boundGameName = name
    s.boundGameBundleID = bundleID
    s.boundGamePath = path
    s.onboardDismissed = true
}

/// 播放系统 Glass 音效（NSSound(named:) 找不到时按文件路径兜底，最后退回系统蜂鸣）
func playGlassSound() {
    if let s = NSSound(named: "Glass") { s.play(); return }
    if let s = NSSound(contentsOfFile: "/System/Library/Sounds/Glass.aiff", byReference: true) {
        s.play(); return
    }
    NSSound.beep()
}

/// 静音的轻提示（只有画面、没有声音）：系统横幅可用就走系统横幅，否则用自绘横幅。
/// 用于「还没出事、只是提醒一下」的场合，把声音留给真正要处理的挂起报警。
@MainActor
func showSilentBanner(title: String, message: String) {
    if ProcessInfo.processInfo.environment["ZZZ_NO_NOTIFY"] == "1" { return }   // 测试实例静音
    if runningAsGUIApp, AppNotifications.authorized {
        notifyBanner(title: title, message: message, sound: false)
    } else if runningAsGUIApp {
        BannerAlert.shared.show(title: title, message: message)
    } else {
        _ = sendNotification(title: title, message: message, sound: false)
    }
}

/// 按当前设置真正发出一条提醒（横幅/弹窗/两者）
/// 防漏报策略：系统横幅不可用时，纯横幅模式用自绘横幅兜底、两者模式用弹窗兜底——绝不静默失败。
/// quiet: 为 true 时不发声（同一次事故已经响过一次时用），画面提醒照常。
@MainActor
func deliverNotification(title: String, message: String, quiet: Bool = false) {
    if ProcessInfo.processInfo.environment["ZZZ_NO_NOTIFY"] == "1" { return }   // 测试实例静音
    let style = Settings.shared.notifyStyle
    let sound = Settings.shared.soundOn && !quiet
    let bannerOK = AppNotifications.authorized

    switch style {
    case .banner:
        if bannerOK {
            notifyBanner(title: title, message: message, sound: sound)
        } else {
            BannerAlert.shared.show(title: title, message: message)
            log(t("⚠️ 系统横幅未授权 → 已改用自绘横幅提醒（系统设置 › 通知 可开启系统横幅）",
                      "⚠️ Banners not authorized → using the self-drawn banner (enable banners in System Settings › Notifications)"))
            if sound { playGlassSound() }
        }
    case .alert:
        SuccessAlert.shared.show(title: title, message: message, sound: sound)
    case .both:
        if bannerOK {
            notifyBanner(title: title, message: message, sound: sound)
            SuccessAlert.shared.show(title: title, message: message, sound: false)  // 横幅已发声
        } else {
            log(t("⚠️ 系统横幅未授权 → 本次由弹窗兜底（系统设置 › 通知 可开启系统横幅）",
                      "⚠️ Banners not authorized → falling back to the panel (enable banners in System Settings › Notifications)"))
            SuccessAlert.shared.show(title: title, message: message, sound: sound)
        }
    }
}

// MARK: - 自绘横幅（系统通知被拒时的兜底，保证「横幅」这个选项永远有可见效果）

@MainActor
final class BannerAlert: NSObject {
    static let shared = BannerAlert()
    private var panel: NSPanel?
    private var titleLabel: NSTextField?
    private var messageLabel: NSTextField?
    private var dismissWork: DispatchWorkItem?

    private func makePanel() -> NSPanel {
        let size = NSSize(width: 360, height: 88)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.level = .floating
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true

        let card = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        card.material = .hudWindow
        card.blendingMode = .behindWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.masksToBounds = true

        let icon = NSTextField(labelWithString: "🎮")
        icon.font = .systemFont(ofSize: 26)
        icon.frame = NSRect(x: 14, y: 40, width: 40, height: 34)

        let title = NSTextField(labelWithString: t("云·绝区零 排队成功 🎮", "ZZZ Cloud · Queue complete 🎮"))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .labelColor
        title.frame = NSRect(x: 60, y: 50, width: 268, height: 20)

        let msg = NSTextField(labelWithString: "")
        msg.font = .systemFont(ofSize: 11)
        msg.textColor = .secondaryLabelColor
        msg.lineBreakMode = .byTruncatingTail
        msg.frame = NSRect(x: 60, y: 28, width: 268, height: 18)

        let close = NSButton(title: "✕", target: self, action: #selector(dismissNow))
        close.isBordered = false
        close.font = .systemFont(ofSize: 11)
        close.contentTintColor = .secondaryLabelColor
        close.frame = NSRect(x: 330, y: 62, width: 20, height: 18)

        card.addSubview(icon)
        card.addSubview(title)
        card.addSubview(msg)
        card.addSubview(close)
        p.contentView = card
        titleLabel = title
        messageLabel = msg
        return p
    }

    private func position(_ p: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { return }
        p.setFrameOrigin(NSPoint(x: vf.maxX - p.frame.width - 18, y: vf.maxY - p.frame.height - 18))
    }

    func show(title: String, message: String, duration: TimeInterval = 6) {
        let p: NSPanel
        if let existing = panel { p = existing } else { p = makePanel(); panel = p }
        titleLabel?.stringValue = title
        messageLabel?.stringValue = message
        position(p)
        p.orderFrontRegardless()   // 不激活应用、不抢焦点
        dismissWork?.cancel()
        let work = DispatchWorkItem { [weak p] in p?.orderOut(nil) }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    @objc private func dismissNow() { panel?.orderOut(nil) }

    func renderSnapshot(to path: String) {
        let p = makePanel()
        titleLabel?.stringValue = t("云·绝区零 排队成功 🎮", "ZZZ Cloud · Queue complete 🎮")
        messageLabel?.stringValue = t("已进入游戏，快去登录吧！（前方 279 位）", "You are in — go log in! (279 ahead)")
        p.contentView?.layoutSubtreeIfNeeded()
        if let v = p.contentView { snapshotPNG(of: v, to: path) }
    }
}

// MARK: - 浮动弹窗提醒（置顶、跨桌面、不自动消失）

/// 非激活面板：可以接受键盘 Esc 关闭，但不会把本应用激活、不会抢游戏焦点
final class AlertPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

@MainActor
final class SuccessAlert: NSObject {
    static let shared = SuccessAlert()
    private var panel: AlertPanel?
    private var iconLabel: NSTextField?
    private var messageLabel: NSTextField?
    private var titleText = ""

    private func makePanel() -> AlertPanel {
        let p = AlertPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 130),
                           styleMask: [.titled, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        p.level = .floating
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]   // 全屏游戏里也能看到
        p.isReleasedWhenClosed = false
        p.isMovableByWindowBackground = true
        p.onCancel = { [weak p] in p?.orderOut(nil) }

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 102))
        let icon = NSTextField(labelWithString: "🎮")
        icon.font = NSFont.systemFont(ofSize: 30)
        icon.frame = NSRect(x: 16, y: 48, width: 46, height: 44)
        let msg = NSTextField(wrappingLabelWithString: "")
        msg.font = NSFont.systemFont(ofSize: 12)
        msg.frame = NSRect(x: 66, y: 36, width: 298, height: 58)
        let btn = NSButton(title: t("知道了", "OK"), target: self, action: #selector(dismiss))
        btn.bezelStyle = .rounded
        btn.frame = NSRect(x: 282, y: 6, width: 86, height: 26)
        btn.keyEquivalent = "\r"
        content.addSubview(icon)
        content.addSubview(msg)
        content.addSubview(btn)
        p.contentView = content
        iconLabel = icon
        messageLabel = msg
        return p
    }

    private func playSound() { playGlassSound() }

    /// 弹窗落在鼠标所在屏幕（通常就是游戏屏）的上方居中，避免多显示器时看不到
    private func position(_ p: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { p.center(); return }
        let size = p.frame.size
        let origin = NSPoint(x: vf.midX - size.width / 2,
                             y: vf.maxY - size.height - 60)
        p.setFrameOrigin(origin)
    }

    func show(title: String, message: String, sound: Bool) {
        if sound { playSound() }
        let p: AlertPanel
        if let existing = panel {
            p = existing
        } else {
            p = makePanel()
            panel = p
        }
        titleText = title
        p.title = title
        messageLabel?.stringValue = message
        iconLabel?.stringValue = "🎮"
        position(p)
        p.makeKeyAndOrderFront(nil)
    }

    @objc private func dismiss() { panel?.orderOut(nil) }

    /// 游戏恢复后自动收掉守护的「已被系统挂起」弹窗——只收标题匹配的那一条，不动「排队成功」等其他提醒
    func dismissIfTitle(hasPrefix prefixes: [String]) {
        guard let p = panel, p.isVisible, prefixes.contains(where: { titleText.hasPrefix($0) }) else { return }
        p.orderOut(nil)
    }

    /// 供 --ui-snapshot 离屏渲染，不显示到屏幕上
    func renderSnapshot(to path: String) {
        let p = makePanel()
        p.title = t("云·绝区零 排队成功 🎮", "ZZZ Cloud · Queue complete 🎮")
        messageLabel?.stringValue = t("已进入游戏，快去登录吧！（最后一次排队：前方 279 位）", "You are in — go log in! (last seen: 279 ahead)")
        p.contentView?.layoutSubtreeIfNeeded()
        if let v = p.contentView { snapshotPNG(of: v, to: path) }
    }
}

// MARK: - 跟随游戏（LaunchAgent 看门狗：游戏开→监控开，游戏退→监控关）

enum GameFollow {
    static let label = appBundleID + ".watchdog"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var isInstalled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    /// 历史版本/默认 Bundle ID 构建曾留下过别的标签的看门狗（例如 io.github.zzzqueue.monitor.watchdog）：
    /// 它们会和当前版本同时拉起监控 / 互相关闭。安装时顺手把非当前标签的看门狗清理掉（移入废纸篓）。
    static let staleLabels = ["io.github.zzzqueue.monitor.watchdog"]

    static func cleanupStaleWatchdogs() {
        for lbl in staleLabels where lbl != label {
            let url = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/LaunchAgents/\(lbl).plist")
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            _ = launchctl(["bootout", "gui/\(getuid())/\(lbl)"])
            try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
            log(t("🧹 已清理旧的看门狗（\(lbl)）", "🧹 Removed a stale watchdog (\(lbl))"))
        }
    }

    @discardableResult
    private static func launchctl(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// 只在「未安装 / 指向的可执行文件变了 / 服务未加载」时重装。
    /// 避免每次监控启动都 bootout+bootstrap 一次看门狗（会短暂杀掉父进程，极端情况下连带杀掉自己）。
    /// 从 DMG/隔离位置直接运行时不要安装看门狗：路径随后会消失，留下无效 LaunchAgent。
    static func isRunningFromReadOnlyLocation() -> Bool {
        let p = Bundle.main.bundlePath
        return p.hasPrefix("/Volumes/") || p.contains("/AppTranslocation/")
    }

    static func installIfNeeded() {
        cleanupStaleWatchdogs()
        guard !isRunningFromReadOnlyLocation() else {
            log(t("⚠️ 正在从 DMG/只读位置运行，暂不安装联动看门狗；请先把应用拖入「应用程序」",
                  "⚠️ Running from a DMG/read-only location; watchdog not installed. Move the app to Applications first."))
            return
        }
        let executable = Bundle.main.executableURL?.path
            ?? "/Applications/云绝区零排队监控.app/Contents/MacOS/zzz-monitor"
        let loaded = launchctl(["print", "gui/\(getuid())/\(label)"])
        if isInstalled, loaded,
           let data = try? Data(contentsOf: plistURL),
           let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let args = dict["ProgramArguments"] as? [String],
           args.first == executable {
            return   // 已就位，不折腾
        }
        install()
    }

    static func install() {
        cleanupStaleWatchdogs()
        guard !isRunningFromReadOnlyLocation() else {
            log(t("⚠️ 正在从 DMG/只读位置运行，无法启用联动；请先把应用拖入「应用程序」",
                  "⚠️ Running from a DMG/read-only location; cannot enable follow-the-game. Move the app to Applications first."))
            return
        }
        let executable = Bundle.main.executableURL?.path
            ?? "/Applications/云绝区零排队监控.app/Contents/MacOS/zzz-monitor"
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, "--watchdog"],
            "RunAtLoad": true,
            "KeepAlive": true,
        ]
        try? FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        _ = (plist as NSDictionary).write(to: plistURL, atomically: true)
        let gui = "gui/\(getuid())"
        _ = launchctl(["bootout", "\(gui)/\(label)"])   // 忽略“未加载”报错，确保干净重建
        var booted = launchctl(["bootstrap", gui, plistURL.path])
        if !booted {   // bootout 可能异步完成，稍等重试一次
            usleep(400_000)
            booted = launchctl(["bootstrap", gui, plistURL.path])
        }
        if booted {
            log(t("🔗 联动看门狗已安装并启动（LaunchAgent: \(label)）", "🔗 Follow-the-game watchdog installed and started (LaunchAgent: \(label))"))
        } else {
            log(t("❌ 联动看门狗安装失败（launchctl bootstrap），请重新打开应用或检查 \(plistURL.path)",
                  "❌ Failed to install the follow-the-game watchdog (launchctl bootstrap); reopen the app or check \(plistURL.path)"))
        }
    }

    static func uninstall() {
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
        try? FileManager.default.removeItem(at: plistURL)
        log(t("🔗 联动看门狗已卸载（游戏开关不再联动）", "🔗 Watchdog uninstalled (no more follow-the-game)"))
    }
}

/// 判断运行中的应用是否是「云·绝区零」（排除监控自身；原生端「绝区零」不算）。
/// 客户端更新可能改显示名/版本后缀，所以按「中文云名 / 云游戏包名 / 英文云名 / CloudGame 可执行文件」多重识别。
func isGameAppName(_ name: String, bundleID: String?, executableName: String) -> Bool {
    if bundleID == appBundleID { return false }
    let n = name.lowercased()
    let exe = executableName.lowercased()
    let bid = (bundleID ?? "").lowercased()

    // 1) 中文名必须带「云」，否则原生《绝区零》也会被当成云游戏
    if name.contains("云") && (name.contains("绝区零") || name.contains("絕區零")) { return true }

    // 2) 云游戏包名：com.miHoYo.cloudgames.Nap（Nap 为绝区零项目代号）
    if bid.contains("cloudgames") && (bid.contains("nap") || bid.contains("zzz") || bid.contains("zenless")) { return true }
    if bid.contains("zzzcloud") { return true }

    // 3) 英文云客户端名（原生端没有 Cloud；原生端「绝区零」仍不匹配）
    if n.contains("zenless") && n.contains("cloud") { return true }

    // 4) 可执行文件名为 CloudGame 时，要求同时具备米哈游包名或云字样，避免误伤同名程序
    if exe == "cloudgame" && (bid.contains("mihoyo") || bid.contains("hoyoverse")
                              || name.contains("云")) { return true }

    return false
}

/// 窗口标题/应用名被改掉时的兜底：按进程身份认出云游戏客户端
func isCloudGameProcess(_ pid: pid_t) -> Bool {
    guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return false }
    let exe = (app.executableURL?.lastPathComponent ?? "").lowercased()
    let bid = (app.bundleIdentifier ?? "").lowercased()
    if bid.contains("cloudgames") { return true }
    if exe == "cloudgame" && (bid.contains("mihoyo") || bid.contains("hoyoverse")) { return true }
    return false
}

/// ScreenCaptureKit：按窗口抓取内容（窗口可以被完全遮挡，不会被带到前台）
func captureWindowCore(_ win: GameWindow) async throws -> CGImage {
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
    guard let scWin = content.windows.first(where: { $0.windowID == win.id }) else {
        throw CaptureError.windowNotFound
    }
    let filter = SCContentFilter(desktopIndependentWindow: scWin)
    let cfg = SCStreamConfiguration()
    // 排队弹窗文字很大，1920 宽足够 OCR，比 2560 省约 40% 的 OCR 时间
    let scale = min(2.0, 1920 / max(win.bounds.width, 1), 1280 / max(win.bounds.height, 1))
    cfg.width = max(2, Int(win.bounds.width * scale))
    cfg.height = max(2, Int(win.bounds.height * scale))
    cfg.showsCursor = false
    cfg.ignoreShadowsSingleWindow = true
    return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
}

/// 解析 pgrep 输出为 PID 列表（纯函数，可单测）
func parsePIDs(_ output: String) -> [pid_t] {
    output.split(whereSeparator: \.isNewline).compactMap { line in
        let s = line.trimmingCharacters(in: .whitespaces)
        guard let v = Int32(s), v > 2 else { return nil }   // 排除 1(launchd)/2(kernel_task)
        return v
    }
}

/// 找出所有正在运行的「监控」进程 PID（即主程序本体；--watchdog 自身不匹配该模式）。
/// 不用 NSRunningApplication：LS 幽灵记录会让它误报「正在运行」/漏掉直接启动的进程。
func monitorPIDs() -> [pid_t] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-f", "MacOS/zzz-monitor$"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return [] }
    let out = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { return [] }
    return parsePIDs(String(data: out, encoding: .utf8) ?? "")
}

func monitorProcessAlive() -> Bool { !monitorPIDs().isEmpty }

/// 看门狗自愈动作（纯函数，可单测）：游戏开但监控没开 → 拉起；游戏已退且本次会话跟随过 → 关闭监控。
/// `followed`: 当前这个监控实例是否是看门狗为游戏拉起的（或游戏运行时已在跑的）。
/// 用户手动打开监控但游戏没开着时（followed = false），不能把用户刚打开的应用关掉。
enum WatchdogAction: Equatable { case none, launch, quit }

func watchdogAction(gameRunning: Bool, monitorAlive: Bool, followed: Bool) -> WatchdogAction {
    if gameRunning { return monitorAlive ? .none : .launch }
    return (followed && monitorAlive) ? .quit : .none
}

/// 看门狗模式（--watchdog，由 LaunchAgent 随登录拉起，KeepAlive 保活）
func runWatchdog() {
    // ⚠️ 不要创建 NSApplication：否则本进程会以同一 Bundle ID 注册为「运行中的应用」，
    //    Launchpad/Finder/open 的启动请求都会被 LS 当作「已运行，激活即可」而静默失效。
    //    这里只需要主 RunLoop 驱动 Timer 与 NSWorkspace 通知。

    func isGame(_ a: NSRunningApplication) -> Bool {
        if isBoundGameApp(a) { return true }   // 用户绑定的应用优先（改名 / 换包名也认）
        return isGameAppName(a.localizedName ?? "", bundleID: a.bundleIdentifier,
                             executableName: a.executableURL?.lastPathComponent ?? "")
    }
    func gameRunning() -> Bool { NSWorkspace.shared.runningApplications.contains(where: isGame) }
    /// 直接运行可执行文件启动监控。
    /// LaunchServices 对本应用曾三次静默失败（幽灵记录/签名评估），一律绕过它。
    func launchMonitor() {
        let p = Process()
        p.executableURL = Bundle.main.executableURL
        do {
            try p.run()
            log(t("🚀 已直接启动监控", "🚀 Monitor launched directly"))
        } catch {
            log(t("❌ 启动监控失败: \(error.localizedDescription)", "❌ Failed to launch the monitor: \(error.localizedDescription)"))
        }
    }
    /// 关闭监控：既用 NSRunningApplication.terminate()，也用 pgrep 拿到的真实 PID 兜底。
    /// 之前只靠 runningApplications(withBundleIdentifier:)：以裸进程拉起的监控不在 LS 列表里，
    /// 结果一个都关不掉、游戏退出后监控一直留着。现在两层都做，未响应 2 秒补 SIGTERM、4 秒补 SIGKILL。
    func quitMonitor() {
        var pids = Set(monitorPIDs())
        for a in NSRunningApplication.runningApplications(withBundleIdentifier: appBundleID)
            where a.processIdentifier != getpid() {
            pids.insert(a.processIdentifier)
        }
        guard !pids.isEmpty else {
            log(t("👋 游戏退出：没有发现正在运行的监控进程", "👋 Game quit: no running monitor process found"))
            return
        }
        let targets = Array(pids)
        for pid in targets {
            if let a = NSRunningApplication(processIdentifier: pid) { a.terminate() }
            else { kill(pid, SIGTERM) }
        }
        log(t("👋 正在关闭监控（PID \(targets.map(String.init).joined(separator: ", "))）",
              "👋 Stopping the monitor (PID \(targets.map(String.init).joined(separator: ", ")))"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            for pid in targets where kill(pid, 0) == 0 {
                kill(pid, SIGTERM)
                log(t("⚠️ 监控未响应退出请求 → 已补发 SIGTERM（pid \(pid)）",
                      "⚠️ Monitor did not quit on request → sent SIGTERM (pid \(pid))"))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                for pid in targets where kill(pid, 0) == 0 {
                    kill(pid, SIGKILL)
                    log(t("⚠️ 监控仍在运行 → 已强制结束（pid \(pid)）", "⚠️ Monitor still alive → SIGKILL (pid \(pid))"))
                }
            }
        }
    }

    /// 当前监控是否属于「跟随游戏」的会话：由看门狗拉起，或游戏运行时已经在跑
    var followedMonitor = false
    if gameRunning() {
        if monitorProcessAlive() {
            followedMonitor = true
            log(t("👀 看门狗启动：云绝区零在运行，监控已运行 → 无需拉起", "👀 Watchdog: game is running and the monitor is alive → nothing to do"))
        } else {
            followedMonitor = true
            log(t("👀 看门狗启动：云绝区零在运行，监控未运行 → 直接启动监控", "👀 Watchdog: game is running but the monitor is not → launching it"))
            launchMonitor()
        }
    } else {
        log(t("👀 看门狗启动：等待云绝区零打开…", "👀 Watchdog started: waiting for the game to launch…"))
    }
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { note in
        guard let a = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              isGame(a) else { return }
        followedMonitor = true
        log(t("👀 检测到云绝区零启动 → 直接启动监控", "👀 Game launched → starting the monitor"))
        if !monitorProcessAlive() { launchMonitor() }
    }
    center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
        guard let a = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              isGame(a) else { return }
        log(t("👋 检测到云绝区零退出 → 同步关闭监控", "👋 Game quit → stopping the monitor"))
        quitMonitor()
        followedMonitor = false
    }
    // 自愈（每 5 秒）：
    //   · 游戏在运行但监控不在 → 补拉起（每 15 秒提示一次，直到成功）；
    //   · 游戏已退出但监控还在（退出通知偶尔漏掉 / 监控没响应退出请求）→ 补关闭。
    // 检测存活必须用 pgrep——幽灵 LS 记录会骗过 NSRunningApplication。
    var missingCycles = 0
    var sinceLastLaunchTry = 0
    Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
        let running = gameRunning()
        let alive = monitorProcessAlive()
        switch watchdogAction(gameRunning: running, monitorAlive: alive, followed: followedMonitor) {
        case .launch:
            missingCycles += 1
            sinceLastLaunchTry += 1
            guard sinceLastLaunchTry >= 3 else { return }   // 约 15 秒试一次
            sinceLastLaunchTry = 0
            log(t("👀 监控未在运行（游戏运行中）→ 直接启动监控（第 \(missingCycles) 次）",
                  "👀 Monitor is not running while the game is → launching it (attempt \(missingCycles))"))
            followedMonitor = true
            launchMonitor()
        case .quit:
            log(t("👋 自愈：游戏已退出但监控仍在运行 → 关闭监控", "👋 Self-heal: game is gone but the monitor is still running → stopping it"))
            quitMonitor()
            followedMonitor = false
            missingCycles = 0
        case .none:
            missingCycles = 0
            sinceLastLaunchTry = 0
            // 游戏在跑且监控在跑 → 视为跟随会话（之后游戏退出要同步关）；游戏不在 → 不跟踪
            followedMonitor = running
        }
    }
    RunLoop.main.run()   // 纯 RunLoop：驱动 Timer 与 NSWorkspace 通知，不注册为应用
}

// MARK: - 提醒效果示意图（手绘 mock，用于设置窗口预览）

@MainActor
enum NotificationMock {
    static func image(for style: NotifyStyle) -> NSImage {
        let pts = NSSize(width: 340, height: 118)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 680, pixelsHigh: 236,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = pts   // 2x 渲染，retina 下清晰
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGradient(colors: [NSColor(red: 0.38, green: 0.49, blue: 0.65, alpha: 1),
                            NSColor(red: 0.19, green: 0.26, blue: 0.40, alpha: 1)])?
            .draw(in: NSRect(origin: .zero, size: pts), angle: -90)
        if style == .banner || style == .both { drawBanner(pts, compact: style == .both) }
        if style == .alert || style == .both { drawAlert(pts, compact: style == .both) }
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: pts)
        img.addRepresentation(rep)
        return img
    }

    private static func text(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular,
                             color: NSColor, at p: NSPoint) {
        NSAttributedString(string: s,
                           attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight),
                                        .foregroundColor: color]).draw(at: p)
    }

    private static func drawBanner(_ area: NSSize, compact: Bool) {
        let w: CGFloat = compact ? 160 : 190, h: CGFloat = compact ? 40 : 48
        let card = NSRect(x: area.width - w - 12, y: area.height - h - 10, width: w, height: h)
        let path = NSBezierPath(roundedRect: card, xRadius: 10, yRadius: 10)
        NSColor(white: 0.12, alpha: 0.9).setFill()
        path.fill()
        NSAttributedString(string: "⏳", attributes: [.font: NSFont.systemFont(ofSize: compact ? 16 : 20)])
            .draw(at: NSPoint(x: card.minX + 10, y: card.midY - (compact ? 9 : 12)))
        text(t("云·绝区零 排队成功 🎮", "ZZZ Cloud · Queue complete 🎮"), size: compact ? 8.5 : 10, weight: .semibold, color: .white,
             at: NSPoint(x: card.minX + (compact ? 30 : 38), y: card.maxY - (compact ? 16 : 19)))
        text(t("已进入游戏，快去登录吧！", "You are in — go log in!"), size: compact ? 7.5 : 9, color: NSColor(white: 1, alpha: 0.75),
             at: NSPoint(x: card.minX + (compact ? 30 : 38), y: card.maxY - (compact ? 28 : 34)))
    }

    private static func drawAlert(_ area: NSSize, compact: Bool) {
        let w: CGFloat = compact ? 190 : 210, h: CGFloat = compact ? 84 : 96
        let card = NSRect(x: compact ? 14 : (area.width - w) / 2, y: 8, width: w, height: h)
        let path = NSBezierPath(roundedRect: card, xRadius: 8, yRadius: 8)
        NSColor(calibratedWhite: 0.95, alpha: 0.98).setFill()
        path.fill()
        NSColor(white: 0.7, alpha: 1).setStroke()
        path.lineWidth = 1
        path.stroke()
        for (i, c) in [NSColor.systemRed, NSColor.systemYellow, NSColor.systemGreen].enumerated() {
            c.setFill()
            NSBezierPath(ovalIn: NSRect(x: card.minX + 9 + CGFloat(i) * 12, y: card.maxY - 14, width: 7, height: 7)).fill()
        }
        text(t("云·绝区零 排队成功 🎮", "ZZZ Cloud · Queue complete 🎮"), size: compact ? 9 : 10.5, weight: .semibold, color: .black,
             at: NSPoint(x: card.minX + 12, y: card.maxY - (compact ? 32 : 36)))
        text(t("已进入游戏，快去登录吧！", "You are in — go log in!"), size: compact ? 8 : 9, color: NSColor(white: 0.25, alpha: 1),
             at: NSPoint(x: card.minX + 12, y: card.maxY - (compact ? 46 : 52)))
        let btn = NSRect(x: card.maxX - 60, y: card.minY + 8, width: 50, height: 18)
        let bp = NSBezierPath(roundedRect: btn, xRadius: 4, yRadius: 4)
        NSColor.controlAccentColor.setFill()
        bp.fill()
        text(t("知道了", "OK"), size: 9, color: .white, at: NSPoint(x: btn.minX + 12, y: btn.minY + 4))
    }
}

// MARK: - 首次绑定（引导从「正在运行的应用」里选择云·绝区零）

/// 绑定列表的一行：只来自常规图形应用（Dock 里看得到的），不是进程列表
struct BindAppRow {
    let name: String
    let bundleID: String
    let path: String
    let pid: pid_t
    let icon: NSImage?
    let isGameLike: Bool
}

/// 列出可供选择的「正在运行的应用」
func selectableRunningApps() -> [BindAppRow] {
    let myPID = getpid()
    let apps = NSWorkspace.shared.runningApplications.filter { a in
        a.processIdentifier != myPID
            && !a.isTerminated
            && a.activationPolicy == .regular        // 只要常规图形应用（排除后台代理 / 系统守护）
            && a.localizedName?.isEmpty == false
            && a.bundleIdentifier != appBundleID
    }
    let rows = apps.map { a -> BindAppRow in
        let name = a.localizedName ?? ""
        let bid = a.bundleIdentifier ?? ""
        let exe = a.executableURL?.lastPathComponent ?? ""
        let gameLike = isGameAppName(name, bundleID: bid, executableName: exe)
            || isCloudGameProcess(a.processIdentifier)
        // 运行中的 iOS 封装应用其 bundleURL 可能指向临时目录（X/…/Wrapper/CloudGame.app），
        // 优先用 LaunchServices 查到的安装位置（/Applications/云·绝区零.app）作为展示/保存路径。
        let stablePath = bid.isEmpty ? nil : NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid)?.path
        return BindAppRow(name: name, bundleID: bid, path: stablePath ?? a.bundleURL?.path ?? "",
                          pid: a.processIdentifier, icon: a.icon, isGameLike: gameLike)
    }
    return rows.sorted { a, b in
        if a.isGameLike != b.isGameLike { return a.isGameLike }   // 云·绝区零排最上面
        return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }
}

/// 绑定检测结果（界面展示 + 调试命令共用）
struct BindDetectOutcome {
    let ok: Bool
    let title: String
    let detail: String
}

/// 用与后台监控相同的「截图 + Vision OCR」通路检测选中的应用：
/// 1) 必须是云·绝区零（名称 / 包名 / 云端包名）；
/// 2) 必须正在运行且有窗口；
/// 3) 必须能读到画面（有屏幕录制权限）；能读到文字就报出当前画面类型，读不到也允许绑定但如实提示。
func detectBoundGame(_ row: BindAppRow) async -> BindDetectOutcome {
    let exe = URL(fileURLWithPath: row.path).lastPathComponent
    let identity = row.isGameLike
        || isGameAppName(row.name, bundleID: row.bundleID, executableName: exe)
        || row.bundleID.lowercased().contains("cloudgames")
    guard identity else {
        return BindDetectOutcome(
            ok: false,
            title: t("「\(row.name)」不是云·绝区零", "\"\(row.name)\" is not ZZZ Cloud"),
            detail: t("请从列表里选择名字带「云·绝区零」的应用；选其他软件时后台不会去抓它的画面。",
                      "Pick the app named “云·绝区零”. Other apps are not captured by the monitor."))
    }
    guard let app = NSRunningApplication(processIdentifier: row.pid), !app.isTerminated else {
        return BindDetectOutcome(
            ok: false,
            title: t("「\(row.name)」已经退出", "\"\(row.name)\" has quit"),
            detail: t("重新打开它，等列表刷新后再点「检测并绑定」。",
                      "Reopen it, wait for the list to refresh, then click “Detect & Bind” again."))
    }
    guard let win = primaryWindow(for: row.pid) else {
        return BindDetectOutcome(
            ok: false,
            title: t("没有找到「\(row.name)」的窗口", "No window found for \"\(row.name)\""),
            detail: t("请把游戏窗口打开并留在当前桌面（不要最小化、不要关窗），再点一次「检测并绑定」。",
                      "Open the game window and keep it on the current desktop (not minimized, not closed), then try again."))
    }
    guard CGPreflightScreenCaptureAccess() else {
        return BindDetectOutcome(
            ok: false,
            title: t("还没有「屏幕录制」权限", "Screen Recording permission is missing"),
            detail: t("系统设置 › 隐私与安全性 › 屏幕录制 → 勾选「云绝区零排队监控」。授权后应用会自动重启，回来再点一次检测。",
                      "System Settings › Privacy & Security › Screen Recording → enable “ZZZ Queue Monitor”. The app restarts automatically; try again afterwards."))
    }
    var img = await withTimeout(seconds: 12) { try? await captureWindowCore(win) }
    if img == nil {
        // 窗口刚出现 / 过滤器未就绪时容易首抓失败，稍等重试一次
        try? await Task.sleep(for: .milliseconds(600))
        img = await withTimeout(seconds: 12) { try? await captureWindowCore(win) }
    }
    guard let img else {
        let why = win.isOnScreen
            ? t("画面读取失败：请确认 系统设置 › 隐私与安全性 › 屏幕录制 已允许本应用，然后重试。",
                "Could not read the screen: make sure Screen Recording is allowed for this app, then retry.")
            : t("游戏窗口不在当前桌面（其他桌面 / 全屏应用遮住 / 已最小化）。把它切回当前桌面后再点检测。",
                "The game window is not on the current desktop (other desktop / full-screen app / minimized). Bring it back and retry.")
        return BindDetectOutcome(ok: false, title: t("没有读到「\(row.name)」的画面", "Could not capture \"\(row.name)\""), detail: why)
    }
    let ocr = recognizeTextWithTimeout(img)
    let text = ocr?.text ?? ""
    let state = classify(text)
    if text.isEmpty || state == .unreadable {
        return BindDetectOutcome(
            ok: true,
            title: t("已检测到「\(row.name)」的窗口，但暂时没有文字", "Found \"\(row.name)\" and captured it, but no text yet"),
            detail: t("画面可能是黑屏 / 加载中 / 过场动画。可以完成绑定；等登录页或排队界面出现后会自动识别。",
                      "The screen may be black or still loading. You can finish binding; the login or queue screen will be recognised once it appears."))
    }
    let what: String
    switch state {
    case .queueing:
        let items = ocr?.observations ?? []
        what = t("正在排队", "queueing") + queueSummary(count: extractQueueCount(items: items),
                                                       eta: extractQueueETA(items: items))
    case .game:
        // 只有读到登录页强特征（点击进入游戏 / 切换账号 / 手机号登录…）才敢说是登录页；
        // 其余「像游戏画面」的多数是加载/过渡，别给用户错误印象。
        what = gameStrongKeywords.contains(where: text.contains)
            ? t("游戏登录页 / 游戏内", "game login / in game")
            : t("游戏画面（加载或过渡中）", "in-game screen (loading/transition)")
    case .launcherHome:  what = t("云游戏启动器主页", "cloud game launcher")
    case .queueAborted:  what = t("排队已中止弹窗", "queue-aborted dialog")
    case .unreadable:    what = t("无可读文字", "no readable text")
    }
    return BindDetectOutcome(
        ok: true,
        title: t("已检测到游戏画面：\(what)", "Game screen detected: \(what)"),
        detail: t("截图 \(img.width)×\(img.height) · OCR 识别成功。绑定后随游戏自动启动、退出自动关闭。",
                  "Captured \(img.width)×\(img.height) · OCR succeeded. The monitor will start and stop with the game."))
}

@MainActor
final class BindingWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = BindingWindow()
    /// 绑定成功后回调（GUI 里用于装看门狗、立即检查、刷新界面）
    var onBound: (() -> Void)?
    private var window: NSWindow?
    private var rows: [BindAppRow] = []
    private var tableView: NSTableView!
    private var statusTitle: NSTextField!
    private var statusDetail: NSTextField!
    private var checkButton: NSButton!
    private var refreshTimer: Timer?
    private var checking = false
    private var demoMode = false

    /// 文档截图 / 布局检查用的示例应用（不展示本机真实软件列表）
    private static let demoRows: [BindAppRow] = [
        BindAppRow(name: "云·绝区零", bundleID: "com.miHoYo.cloudgames.Nap", path: "/Applications/云·绝区零.app",
                   pid: 0, icon: NSImage(systemSymbolName: "gamecontroller.fill", accessibilityDescription: nil), isGameLike: true),
        BindAppRow(name: "Safari 浏览器", bundleID: "com.apple.Safari", path: "/Applications/Safari.app",
                   pid: 0, icon: NSImage(systemSymbolName: "safari", accessibilityDescription: nil), isGameLike: false),
        BindAppRow(name: "访达", bundleID: "com.apple.finder", path: "/System/Library/CoreServices/Finder.app",
                   pid: 0, icon: NSImage(systemSymbolName: "face.smiling", accessibilityDescription: nil), isGameLike: false),
        BindAppRow(name: "微信", bundleID: "com.tencent.xinWeChat", path: "/Applications/WeChat.app",
                   pid: 0, icon: NSImage(systemSymbolName: "message.fill", accessibilityDescription: nil), isGameLike: false),
    ]

    func show() {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            refreshList(userInitiated: false)
            return
        }
        demoMode = false
        let w = makeWindow()
        window = w
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshList(userInitiated: false)
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.checking else { return }
                self.refreshList(userInitiated: false)
            }
        }
    }

    func closeWindow() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        refreshTimer?.invalidate()
        refreshTimer = nil
        window = nil
        checking = false
    }

    private func noteLabel(_ text: String, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 11)
        l.textColor = color
        l.lineBreakMode = .byWordWrapping
        l.preferredMaxLayoutWidth = 400
        l.isSelectable = false
        return l
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 440),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = t("绑定游戏 · 云绝区零排队监控", "Bind game · ZZZ Queue Monitor")
        w.isReleasedWhenClosed = false
        w.delegate = self
        build(w.contentView!)
        w.setContentSize(NSSize(width: 440, height: 430))
        return w
    }

    private func build(_ root: NSView) {
        let title = NSTextField(labelWithString: t("绑定云·绝区零", "Bind 云·绝区零"))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let desc = noteLabel(t("首次使用：从下面「正在运行的应用」里选出云·绝区零，再点「检测并绑定」。列表每 2 秒自动刷新——如果先装了监控、还没装/没打开游戏，打开游戏后它会自动出现在最上面。",
                               "First run: pick 云·绝区零 from the running apps below, then click “Detect & Bind”. The list refreshes every 2 seconds — if the game isn’t open yet, just launch it and it will appear at the top."))

        tableView = NSTableView()
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.rowHeight = 46
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.doubleAction = #selector(checkTapped)
        tableView.target = self
        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 190).isActive = true
        scroll.widthAnchor.constraint(equalToConstant: 400).isActive = true

        statusTitle = NSTextField(labelWithString: t("尚未选择游戏", "No game selected yet"))
        statusTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        statusTitle.lineBreakMode = .byWordWrapping
        statusTitle.preferredMaxLayoutWidth = 400
        statusDetail = noteLabel(t("从上面选一个应用，然后点「检测并绑定」。", "Pick an app above, then click “Detect & Bind”."))

        let skipBtn = NSButton(title: t("稍后再说", "Later"), target: self, action: #selector(skipTapped))
        skipBtn.bezelStyle = .rounded
        let refreshBtn = NSButton(title: t("刷新列表", "Refresh"), target: self, action: #selector(refreshTapped))
        refreshBtn.bezelStyle = .rounded
        checkButton = NSButton(title: t("检测并绑定", "Detect & Bind"), target: self, action: #selector(checkTapped))
        checkButton.bezelStyle = .rounded
        checkButton.keyEquivalent = "\r"
        let buttonRow = NSStackView(views: [skipBtn, NSView(), refreshBtn, checkButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        buttonRow.distribution = .fill
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        buttonRow.widthAnchor.constraint(equalToConstant: 400).isActive = true

        var views: [NSView] = [title, desc]
        let bundlePath = Bundle.main.bundlePath
        let inAppsFolder = bundlePath.hasPrefix("/Applications/") || bundlePath.hasPrefix(NSHomeDirectory() + "/Applications/")
        if !inAppsFolder {
            views.append(noteLabel(t("提示：请先把本应用拖进「应用程序」文件夹再绑定，否则移动应用后「随游戏自动启动 / 退出」会指向旧位置。",
                                     "Tip: move this app into Applications before binding — otherwise the auto start/stop link points to the old location."),
                                   color: .systemOrange))
        }
        views += [scroll, statusTitle, statusDetail, buttonRow]
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -14),
        ])
    }

    // MARK: 列表

    private func selectedRow() -> BindAppRow? {
        let i = tableView.selectedRow
        return (i >= 0 && i < rows.count) ? rows[i] : nil
    }

    private func selectFirstGameIfAny() {
        if let i = rows.firstIndex(where: { $0.isGameLike }) {
            tableView.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        }
    }

    private func refreshList(userInitiated: Bool) {
        guard window != nil, !demoMode, !checking else { return }
        let fresh = selectableRunningApps()
        let sig = fresh.map { "\($0.bundleID)|\($0.pid)|\($0.name)" }.joined(separator: "§")
        let old = rows.map { "\($0.bundleID)|\($0.pid)|\($0.name)" }.joined(separator: "§")
        if sig != old {
            let prev = selectedRow()?.bundleID
            rows = fresh
            tableView.reloadData()
            if let prev, let i = rows.firstIndex(where: { $0.bundleID == prev }) {
                tableView.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
            } else {
                selectFirstGameIfAny()
            }
            updateSelectionStatus()
        } else if userInitiated {
            updateSelectionStatus(force: true)
        }
    }

    private func updateSelectionStatus(force: Bool = false) {
        guard let st = statusTitle, let sd = statusDetail else { return }
        if checking && !force { return }
        st.textColor = .labelColor
        if let r = selectedRow() {
            if r.isGameLike {
                st.stringValue = t("已选择：\(r.name)", "Selected: \(r.name)")
                sd.stringValue = t("点「检测并绑定」截图并识别一次，确认能正常读到游戏画面。",
                                   "Click “Detect & Bind” to capture and OCR once, verifying the game screen is readable.")
            } else {
                st.stringValue = t("已选择：\(r.name)（看起来不是云·绝区零）", "Selected: \(r.name) (not ZZZ Cloud)")
                sd.stringValue = t("请改选名字带「云·绝区零」的应用（它排在列表最上面）。",
                                   "Choose the app named “云·绝区零” (it is sorted to the top).")
            }
        } else if rows.contains(where: { $0.isGameLike }) {
            st.stringValue = t("请选择云·绝区零", "Pick ZZZ Cloud")
            sd.stringValue = t("在列表最上面，点一下选中，再点「检测并绑定」。",
                               "It is at the top of the list — select it, then click “Detect & Bind”.")
        } else {
            st.stringValue = t("还没看到「云·绝区零」", "Cloud ZZZ is not running yet")
            sd.stringValue = t("先在 Dock 里打开云·绝区零；它出现后会自动列在最上面，再选中并点「检测并绑定」。也可以稍后再说，主界面「绑定游戏…」里随时能再打开。",
                               "Open 云·绝区零 from the Dock first; it will appear at the top automatically. You can also click Later and reopen this from “Bind game…” on the dashboard.")
        }
    }

    // MARK: 列表代理

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < rows.count else { return nil }
        let r = rows[row]
        let cell = NSTableCellView()
        let iv = NSImageView()
        iv.image = r.icon ?? NSImage(systemSymbolName: r.isGameLike ? "gamecontroller.fill" : "app.fill",
                                    accessibilityDescription: nil)
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.translatesAutoresizingMaskIntoConstraints = false
        let name = NSTextField(labelWithString: r.isGameLike ? "\(r.name)  \(t("（云游戏客户端）", "(cloud game client)"))" : r.name)
        name.font = .systemFont(ofSize: 13, weight: r.isGameLike ? .semibold : .regular)
        name.lineBreakMode = .byTruncatingTail
        name.textColor = .labelColor
        let sub = NSTextField(labelWithString: r.bundleID.isEmpty ? r.path : r.bundleID)
        sub.font = .systemFont(ofSize: 10)
        sub.textColor = .secondaryLabelColor
        sub.lineBreakMode = .byTruncatingMiddle
        let texts = NSStackView(views: [name, sub])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 1
        texts.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(iv)
        cell.addSubview(texts)
        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 26),
            iv.heightAnchor.constraint(equalToConstant: 26),
            texts.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 8),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -8),
            texts.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateSelectionStatus()
    }

    // MARK: 动作

    @objc private func refreshTapped() {
        refreshList(userInitiated: true)
    }

    @objc private func skipTapped() {
        Settings.shared.onboardDismissed = true
        log(t("⏭️ 已跳过绑定；之后可在主界面「绑定游戏…」重新选择", "⏭️ Binding skipped; use “Bind game…” on the dashboard anytime"))
        closeWindow()
    }

    @objc private func checkTapped() {
        guard !checking, window != nil else { return }
        guard let row = selectedRow() else {
            statusTitle.stringValue = t("请先在列表里选择云·绝区零", "Select ZZZ Cloud in the list first")
            statusTitle.textColor = .systemOrange
            statusDetail.stringValue = t("点一下列表里最上面带游戏手柄图标的「云·绝区零」。",
                                         "Click “云·绝区零” at the top of the list.")
            return
        }
        checking = true
        checkButton.isEnabled = false
        statusTitle.textColor = .labelColor
        statusTitle.stringValue = t("正在读取「\(row.name)」的画面…", "Reading the screen of \"\(row.name)\"…")
        statusDetail.stringValue = t("使用与后台监控相同的后台截图 + OCR（不会把它切到前台）。",
                                     "Uses the same background capture + OCR as monitoring (never brings it to the front).")
        Task { @MainActor in
            let result = await detectBoundGame(row)
            self.checking = false
            self.checkButton.isEnabled = true
            if result.ok {
                self.statusTitle.stringValue = "✅ " + result.title
                self.statusTitle.textColor = .systemGreen
                self.statusDetail.stringValue = result.detail
                saveGameBinding(name: row.name, bundleID: row.bundleID, path: row.path)
                log(t("🔗 已绑定「\(row.name)」：\(row.bundleID)（\(row.path)）→ 之后只跟随这个应用",
                      "🔗 Bound to \"\(row.name)\": \(row.bundleID) (\(row.path)) → following this app only"))
                log(t("   \(result.title)", "   \(result.title)"))
                let cb = self.onBound
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    if self.window != nil { self.closeWindow() }
                    cb?()
                }
            } else {
                self.statusTitle.stringValue = "❌ " + result.title
                self.statusTitle.textColor = .systemRed
                self.statusDetail.stringValue = result.detail
                log(t("❌ 绑定检测没通过：\(result.title) — \(result.detail)", "❌ Binding check failed: \(result.title) — \(result.detail)"))
            }
        }
    }

    /// 离屏渲染（--ui-snapshot 用）：用示例列表，展示「已检测到游戏画面」的状态
    func renderSnapshot(to path: String) {
        demoMode = true
        let w = makeWindow()
        window = w
        rows = Self.demoRows
        tableView.reloadData()
        tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        updateSelectionStatus()
        statusTitle.stringValue = t("✅ 已检测到游戏画面：正在排队", "✅ Game screen detected: queueing")
        statusTitle.textColor = .systemGreen
        statusDetail.stringValue = t("截图 1728×1080 · OCR 识别成功。绑定后随游戏自动启动、退出自动关闭。",
                                     "Captured 1728×1080 · OCR succeeded. The monitor starts and stops with the game.")
        w.contentView?.layoutSubtreeIfNeeded()
        if let v = w.contentView { snapshotPNG(of: v, to: path) }
        window = nil
        rows = []
        demoMode = false
    }
}

// MARK: - 设置窗口

@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    static let shared = SettingsWindow()
    private var window: NSWindow?
    private var preview: NSImageView!
    private var caption: NSTextField!
    private var intervalLabel: NSTextField!
    private var authLabel: NSTextField!
    private var contentStack: NSStackView?
    private var intervalSlider: NSSlider!
    private var pendingInterval: Int?
    private var nearCheckbox: NSButton!
    private var nearStepper: NSStepper!
    private var nearLabel: NSTextField!
    private var fastCheckbox: NSButton!
    private var fastThresholdStepper: NSStepper!
    private var fastIntervalStepper: NSStepper!
    private var fastThresholdValue: NSTextField!
    private var fastIntervalValue: NSTextField!
    private var fastTextLabels: [NSTextField] = []
    private var bindLabel: NSTextField!

    override init() {
        super.init()
        NotificationCenter.default.addObserver(forName: .notifyAuthChanged, object: nil,
                                               queue: .main) { [weak self] _ in
            self?.refreshAuth()
        }
    }

    func show() {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            refreshAuth()
            return
        }
        let w = makeWindow()
        window = w
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshAuth()
        refreshBinding()
        AppNotifications.refresh()
    }

    /// 建窗 + 按内容自适应高度（避免底部大片空白）
    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 486),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = t("云绝区零排队监控 · 设置", "ZZZ Queue Monitor · Settings")
        w.isReleasedWhenClosed = false
        w.delegate = self
        build(w.contentView!)
        let needed = (contentStack?.fittingSize.height ?? 440) + 40
        w.setContentSize(NSSize(width: 400, height: max(380, needed)))
        return w
    }

    func windowWillClose(_ notification: Notification) {
        window = nil   // 下次打开按最新设置重建
    }

    private func authText() -> String {
        switch AppNotifications.status {
        case .authorized, .provisional:
            return t("✅ 已允许通知，横幅可用", "✅ Notifications allowed, banners available")
        case .denied:
            return t("❌ 通知已被拒绝：横幅不可用（提醒会自动改用弹窗，不会漏）",
                       "❌ Notifications denied: banners unavailable (alerts fall back to a panel)")
        case .notDetermined:
            return t("⏳ 尚未授权：点「请求权限」开启横幅", "⏳ Not authorized yet: click Request to enable banners")
        default:
            return t("⚠️ 通知状态未知：横幅可能不可用", "⚠️ Unknown authorization: banners may be unavailable")
        }
    }

    func refreshAuth() {
        guard window != nil, let l = authLabel else { return }
        l.stringValue = authText()
        l.textColor = AppNotifications.authorized ? .secondaryLabelColor : .systemOrange
    }

    func refreshBinding() {
        guard window != nil, let l = bindLabel else { return }
        let s = Settings.shared
        if s.hasBinding {
            l.stringValue = t("已绑定：\(s.boundGameName)（\(s.boundGameBundleID)）", "Bound: \(s.boundGameName) (\(s.boundGameBundleID))")
            l.textColor = .secondaryLabelColor
        } else {
            l.stringValue = t("尚未绑定（仍会自动匹配标题带「绝区零」的窗口）", "Not bound yet (still matches windows titled 绝区零)")
            l.textColor = .systemOrange
        }
    }

    /// 离屏渲染设置窗口（--ui-snapshot 用，不显示到屏幕）
    func renderSnapshot(to path: String) {
        let w = makeWindow()
        window = w
        w.contentView?.layoutSubtreeIfNeeded()
        refreshAuth()
        refreshBinding()
        w.contentView?.layoutSubtreeIfNeeded()
        if let v = w.contentView { snapshotPNG(of: v, to: path) }
        window = nil
    }

    private func section(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 12, weight: .semibold)
        return l
    }

    private func note(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 10)
        l.textColor = .secondaryLabelColor
        l.lineBreakMode = .byWordWrapping
        l.preferredMaxLayoutWidth = 368
        return l
    }

    private func captionText(_ style: NotifyStyle) -> String {
        switch style {
        case .banner: return t("示意图：系统横幅 —— 屏幕右上角滑出，数秒后自动收起（可在通知中心回看）",
                               "Preview: system banner — slides in at the top-right and auto-dismisses (still in Notification Center)")
        case .alert:  return t("示意图：浮动弹窗 —— 置顶显示、不自动消失，点「知道了」关闭（挂机防错过）",
                               "Preview: floating panel — always on top, stays until dismissed (hard to miss)")
        case .both:   return t("示意图：横幅 + 弹窗同时出现，双保险",
                               "Preview: banner + panel together, double coverage")
        }
    }

    private func build(_ root: NSView) {
        let s = Settings.shared

        let styleSeg = NSSegmentedControl(labels: [t("横幅", "Banner"), t("弹窗", "Panel"), t("横幅+弹窗", "Banner + Panel")],
                                          trackingMode: .selectOne, target: self,
                                          action: #selector(styleChanged(_:)))
        styleSeg.selectedSegment = [NotifyStyle.banner, .alert, .both].firstIndex(of: s.notifyStyle) ?? 0

        preview = NSImageView()
        preview.image = NotificationMock.image(for: s.notifyStyle)
        preview.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            preview.widthAnchor.constraint(equalToConstant: 340),
            preview.heightAnchor.constraint(equalToConstant: 118),
        ])

        caption = note(captionText(s.notifyStyle))

        let soundBtn = NSButton(checkboxWithTitle: t("提示音（提醒时播放 Glass 音效）", "Sound (Glass effect on alerts)"),
                                target: self, action: #selector(soundChanged(_:)))
        soundBtn.state = s.soundOn ? .on : .off

        intervalLabel = NSTextField(labelWithString: "\(s.intervalEffective) " + t("秒", "s"))
        intervalSlider = NSSlider(value: Double(s.intervalEffective), minValue: 15, maxValue: 300,
                                  target: self, action: #selector(intervalChanged(_:)))
        intervalSlider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([intervalSlider.widthAnchor.constraint(equalToConstant: 150)])
        let applyBtn = NSButton(title: t("应用更改", "Apply"), target: self, action: #selector(applyIntervalTapped))
        applyBtn.bezelStyle = .rounded
        applyBtn.controlSize = .small

        let intervalRow = NSStackView(views: [section(t("识别间隔", "Interval")), intervalSlider, intervalLabel, applyBtn])
        intervalRow.spacing = 8

        nearCheckbox = NSButton(checkboxWithTitle: t("临近提醒：快到号时额外提醒一次", "Near-turn alert: one extra alert when you are close"),
                                target: self, action: #selector(nearToggled(_:)))
        nearCheckbox.state = s.nearAlertEnabled ? .on : .off

        nearStepper = NSStepper()
        nearStepper.minValue = 1
        nearStepper.maxValue = 99
        nearStepper.increment = 1
        nearStepper.doubleValue = Double(s.nearAlertCount)
        nearStepper.target = self
        nearStepper.action = #selector(nearCountChanged(_:))
        nearStepper.controlSize = .small
        nearLabel = NSTextField(labelWithString: t("前方少于 \(s.nearAlertCount) 位时提醒", "Alert when fewer than \(s.nearAlertCount) ahead"))
        nearLabel.font = .systemFont(ofSize: 11)
        nearLabel.textColor = .secondaryLabelColor
        let nearRow = NSStackView(views: [nearStepper, nearLabel])
        nearRow.spacing = 8

        fastCheckbox = NSButton(checkboxWithTitle: t("人数少时自动加快识别", "Speed up polling when close"),
                                target: self, action: #selector(fastToggled(_:)))
        fastCheckbox.state = s.fastEnabled ? .on : .off

        fastThresholdStepper = NSStepper()
        fastThresholdStepper.minValue = 1
        fastThresholdStepper.maxValue = 99
        fastThresholdStepper.increment = 1
        fastThresholdStepper.doubleValue = Double(s.fastThreshold)
        fastThresholdStepper.target = self
        fastThresholdStepper.action = #selector(fastThresholdChanged(_:))
        fastThresholdStepper.controlSize = .small

        fastIntervalStepper = NSStepper()
        fastIntervalStepper.minValue = 5
        fastIntervalStepper.maxValue = 120
        fastIntervalStepper.increment = 5
        fastIntervalStepper.doubleValue = Double(s.fastInterval)
        fastIntervalStepper.target = self
        fastIntervalStepper.action = #selector(fastIntervalChanged(_:))
        fastIntervalStepper.controlSize = .small

        let fastLabelA = NSTextField(labelWithString: t("少于", "when <"))
        let fastLabelB = NSTextField(labelWithString: t("位时，每", "ahead, every"))
        let fastLabelC = NSTextField(labelWithString: t("秒识别一次", "s"))
        fastThresholdValue = NSTextField(labelWithString: "\(s.fastThreshold)")
        fastIntervalValue = NSTextField(labelWithString: "\(s.fastInterval)")
        for l in [fastLabelA, fastLabelB, fastLabelC, fastThresholdValue!, fastIntervalValue!] {
            l.font = .systemFont(ofSize: 11)
            l.textColor = .secondaryLabelColor
        }
        fastThresholdValue.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        fastIntervalValue.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        fastThresholdValue.textColor = .labelColor
        fastIntervalValue.textColor = .labelColor
        fastTextLabels = [fastLabelA, fastLabelB, fastLabelC]
        let fastRow = NSStackView(views: [fastLabelA, fastThresholdValue, fastThresholdStepper,
                                          fastLabelB, fastIntervalValue, fastIntervalStepper,
                                          fastLabelC])
        fastRow.spacing = 5

        let followBtn = NSButton(checkboxWithTitle: t("跟随云绝区零：游戏打开自动启动监控，退出同步关闭", "Follow the game: start/stop with it"),
                                 target: self, action: #selector(followChanged(_:)))
        followBtn.state = s.followGame ? .on : .off

        let powerBtn = NSButton(checkboxWithTitle: t("监控期间防止 Mac 空闲休眠（合盖仍会睡）", "Prevent idle sleep while monitoring"),
                                target: self, action: #selector(powerChanged(_:)))
        powerBtn.state = s.keepAwake ? .on : .off

        let guardBtn = NSButton(checkboxWithTitle: t("后台守护：游戏离开桌面 / 被挂起时提醒，一次只响一次",
                                                     "Background guard: alert when the game leaves the desktop or gets suspended — once per incident"),
                                target: self, action: #selector(guardChanged(_:)))
        guardBtn.state = s.guardEnabled ? .on : .off

        let tryBtn = NSButton(title: t("试一试当前效果", "Test current alert"), target: self, action: #selector(tryNotify))
        tryBtn.bezelStyle = .rounded

        let langSeg = NSSegmentedControl(labels: [t("自动", "Auto"), "中文", "English"],
                                         trackingMode: .selectOne, target: self,
                                         action: #selector(langChanged(_:)))
        langSeg.selectedSegment = ["auto", "zh", "en"].firstIndex(of: s.languageMode) ?? 0
        langSeg.controlSize = .small
        let restartBtn = NSButton(title: t("重启应用", "Restart"), target: self, action: #selector(restartTapped))
        restartBtn.bezelStyle = .rounded
        restartBtn.controlSize = .small

        authLabel = NSTextField(labelWithString: authText())
        authLabel.font = .systemFont(ofSize: 11)
        authLabel.textColor = AppNotifications.authorized ? .secondaryLabelColor : .systemOrange
        authLabel.lineBreakMode = .byWordWrapping
        authLabel.preferredMaxLayoutWidth = 368

        let requestBtn = NSButton(title: t("请求权限", "Request"), target: self, action: #selector(requestAuthTapped))
        requestBtn.bezelStyle = .rounded
        requestBtn.controlSize = .small
        let sysBtn = NSButton(title: t("打开系统通知设置", "Open notification settings"), target: self,
                              action: #selector(openNotifySettingsTapped))
        sysBtn.bezelStyle = .rounded
        sysBtn.controlSize = .small

        bindLabel = NSTextField(labelWithString: "")
        bindLabel.font = .systemFont(ofSize: 11)
        bindLabel.lineBreakMode = .byWordWrapping
        bindLabel.preferredMaxLayoutWidth = 260
        let bindBtn = NSButton(title: t("绑定游戏…", "Bind game…"), target: self, action: #selector(bindTapped))
        bindBtn.bezelStyle = .rounded
        bindBtn.controlSize = .small
        let bindRow = NSStackView(views: [bindLabel, bindBtn])
        bindRow.spacing = 8

        let stack = NSStackView(views: [
            section(t("提醒方式", "Delivery")),
            styleSeg,
            preview,
            caption,
            intervalRow,
            section(t("临近提醒", "Near-turn alert")),
            nearCheckbox,
            nearRow,
            note(t("低于阈值只提醒一次；临近时的识别频率由下方「加速识别」控制。",
                   "Fires once per queue; polling speed near the end is controlled by Speed-up below.")),
            section(t("加速识别", "Speed-up")),
            fastCheckbox,
            fastRow,
            note(t("人数进入设定范围后自动提速；不会比基础间隔更慢。",
                   "Polls faster within the range; never slower than the base interval.")),
            soundBtn,
            section(t("系统通知权限", "Notification permission")),
            authLabel,
            NSStackView(views: [requestBtn, sysBtn]),
            followBtn,
            powerBtn,
            note(t("关闭防休眠可省电，但系统睡着时无法识别（合盖不受本开关控制）。",
                   "Turning it off saves power, but nothing is detected while the Mac sleeps (lid close is unaffected).")),
            guardBtn,
            note(t("云·绝区零是 iOS 应用：排队时窗口一旦不在当前桌面（其他桌面 / 别的应用全屏 / 最小化），约 1 分钟后会被 macOS 挂起并中止排队，监控无法阻止。让游戏窗口留在你正在用的桌面上即可，被其他窗口完全盖住没关系；常切桌面可在程序坞把它「指定给 → 所有桌面」。",
                   "ZZZ Cloud is an iOS app: while queueing, as soon as its window leaves the current desktop (another desktop / a full-screen app / minimized), macOS suspends it within ~1 min and the queue aborts — the monitor cannot prevent that. Just keep the window on the desktop you are using; it may be fully covered by other windows. If you switch desktops a lot, set the game to All Desktops from its Dock icon.")),
            NSStackView(views: [tryBtn, note(t("用当前设置真实发一条提醒", "Fire one real alert with current settings"))]),
            section(t("游戏绑定", "Game binding")),
            bindRow,
            note(t("从「正在运行的应用」里选云·绝区零并检测画面；绑定后按这个应用精确跟随（打开即启动、退出即关闭）。",
                   "Pick 云·绝区零 from running apps and verify its screen; the monitor then follows exactly that app.")),
            NSStackView(views: [section(t("语言", "Language")), langSeg, restartBtn]),
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentStack = stack
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
        ])
        updateNearEnabled()
        updateFastEnabled()
        refreshBinding()
    }

    @objc private func bindTapped() { BindingWindow.shared.show() }

    @objc private func styleChanged(_ sender: NSSegmentedControl) {
        let style = [NotifyStyle.banner, .alert, .both][sender.selectedSegment]
        Settings.shared.notifyStyle = style
        preview.image = NotificationMock.image(for: style)
        caption.stringValue = captionText(style)
    }

    @objc private func soundChanged(_ sender: NSButton) {
        Settings.shared.soundOn = sender.state == .on
    }

    @objc private func intervalChanged(_ sender: NSSlider) {
        let v = Int((sender.doubleValue / 5).rounded() * 5)
        pendingInterval = v
        intervalLabel.stringValue = "\(v) " + t("秒（未应用）", "s (not applied)")
        intervalLabel.textColor = .systemOrange
    }

    @objc private func applyIntervalTapped() {
        let v = pendingInterval ?? Int(intervalSlider.doubleValue.rounded())
        Settings.shared.storedInterval = v
        pendingInterval = nil
        intervalLabel.stringValue = "\(v) " + t("秒", "s")
        intervalLabel.textColor = .labelColor
        log(t("识别间隔已改为 \(v) 秒（立即生效）", "Interval set to \(v)s (applied immediately)"))
        // 打断当前长睡眠：马上按新间隔跑一轮，主界面同步刷新
        StatusUI.current?.monitor?.requestCheckNow()
        MainWindow.shared.refreshDetail()
    }

    @objc private func nearToggled(_ sender: NSButton) {
        Settings.shared.nearAlertEnabled = sender.state == .on
        updateNearEnabled()
    }

    @objc private func nearCountChanged(_ sender: NSStepper) {
        Settings.shared.nearAlertCount = Int(sender.doubleValue)
        nearLabel.stringValue = t("前方少于 \(Settings.shared.nearAlertCount) 位时提醒",
                                  "Alert when fewer than \(Settings.shared.nearAlertCount) ahead")
        MainWindow.shared.refreshDetail()
    }

    @objc private func fastToggled(_ sender: NSButton) {
        Settings.shared.fastEnabled = sender.state == .on
        updateFastEnabled()
        MainWindow.shared.refreshDetail()
    }

    @objc private func fastThresholdChanged(_ sender: NSStepper) {
        Settings.shared.fastThreshold = Int(sender.doubleValue)
        fastThresholdValue?.stringValue = "\(Settings.shared.fastThreshold)"
        MainWindow.shared.refreshDetail()
    }

    @objc private func fastIntervalChanged(_ sender: NSStepper) {
        Settings.shared.fastInterval = Int(sender.doubleValue)
        fastIntervalValue?.stringValue = "\(Settings.shared.fastInterval)"
        MainWindow.shared.refreshDetail()
    }

    private func updateFastEnabled() {
        let on = (fastCheckbox?.state ?? .off) == .on
        fastThresholdStepper?.isEnabled = on
        fastIntervalStepper?.isEnabled = on
        fastThresholdValue?.textColor = on ? .labelColor : .tertiaryLabelColor
        fastIntervalValue?.textColor = on ? .labelColor : .tertiaryLabelColor
        for l in fastTextLabels { l.textColor = on ? .secondaryLabelColor : .tertiaryLabelColor }
    }

    @objc private func langChanged(_ sender: NSSegmentedControl) {
        Settings.shared.languageMode = ["auto", "zh", "en"][sender.selectedSegment]
        log(t("语言已切换，重启应用后生效", "Language saved — restart the app to apply"))
    }

    @objc private func restartTapped() {
        relaunchApplication()
        exit(0)
    }

    @objc private func powerChanged(_ sender: NSButton) {
        Settings.shared.keepAwake = sender.state == .on
        GUIApp.applyPowerSetting()
        log(t("电源设置已更新：\(sender.state == .on ? "监控期间防止空闲休眠" : "允许空闲休眠")",
              "Power setting updated: \(sender.state == .on ? "prevent idle sleep" : "allow idle sleep")"))
    }

    @objc private func guardChanged(_ sender: NSButton) {
        Settings.shared.guardEnabled = sender.state == .on
        StatusUI.current?.monitor?.requestCheckNow()   // 让守护在下一轮立即按新设置生效
        log(t("后台守护已\(sender.state == .on ? "开启" : "关闭")",
              "Background guard \(sender.state == .on ? "enabled" : "disabled")"))
    }

    private func updateNearEnabled() {
        let on = (nearCheckbox?.state ?? .off) == .on
        nearStepper?.isEnabled = on
        nearLabel?.textColor = on ? .secondaryLabelColor : .tertiaryLabelColor
    }

    @objc private func followChanged(_ sender: NSButton) {
        let on = sender.state == .on
        Settings.shared.followGame = on
        if on { GameFollow.install() } else { GameFollow.uninstall() }
    }

    @objc private func tryNotify() {
        deliverNotification(title: t("云绝区零监控 · 测试", "ZZZ Queue Monitor · Test"),
                            message: t("这就是当前设置的提醒效果 ✅", "This is what alerts look like with your current settings ✅"))
        log(t("测试提醒已按当前设置发送（\(Settings.shared.notifyStyle.description)）",
              "Test alert sent with current settings (\(Settings.shared.notifyStyle.description))"))
    }

    @objc private func requestAuthTapped() {
        AppNotifications.requestAgain()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.refreshAuth() }
    }

    @objc private func openNotifySettingsTapped() {
        AppNotifications.openSystemSettings()
    }
}

// MARK: - 主界面窗口（状态仪表盘 + 实时日志 + 快捷操作）

@MainActor
final class MainWindow: NSObject, NSWindowDelegate {
    static let shared = MainWindow()
    weak var monitor: Monitor?
    private var window: NSWindow?
    private var logObserver: NSObjectProtocol?
    private var statusIcon: NSImageView!
    private var statusTitle: NSTextField!
    private var statusDetail: NSTextField!
    private var authHint: NSTextField!
    private var bindHint: NSTextField!
    private var logView: NSTextView!

    private var logFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/云绝区零排队监控.log")
    }

    func show() {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 460),
                         styleMask: [.titled, .closable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = t("云绝区零排队监控", "ZZZ Queue Monitor")
        w.isReleasedWhenClosed = false
        w.delegate = self
        build(w.contentView!)
        window = w
        if let s = StatusUI.current?.lastStatus {
            applyStatus(status: s.text, detail: s.detail, symbol: s.symbol)
        }
        loadHistoryLog()
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshAuthHint()
        refreshBindingHint()
        logObserver = NotificationCenter.default.addObserver(
            forName: .monitorLogLine, object: nil, queue: .main) { [weak self] note in
            guard let self, let line = note.userInfo?["line"] as? String else { return }
            self.appendLog(line)
        }
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        if let o = logObserver { NotificationCenter.default.removeObserver(o) }
        logObserver = nil
    }

    func applyStatus(status: String, detail: String, symbol: String) {
        guard window != nil else { return }
        statusTitle.stringValue = status
        statusDetail.stringValue = detail
        statusIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: status)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 34, weight: .regular))
    }

    /// 设置变更后立即刷新第二行（不必等下一轮识别）
    func refreshDetail() {
        guard window != nil, let m = monitor else { return }
        statusDetail.stringValue = m.currentDetailText()
    }

    private func loadHistoryLog() {
        // 按「字节回退 + 丢弃被截断的首行」读取，最后用容错解码。
        // 旧写法 String(data: suffix(12000), encoding: .utf8) 会因截断多字节中文而返回 nil → 历史区全空。
        guard let fh = try? FileHandle(forReadingFrom: logFileURL) else { return }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        let want: UInt64 = 12000
        let start = size > want ? size - want : 0
        try? fh.seek(toOffset: start)
        var data = fh.readDataToEndOfFile()
        if start > 0, let nl = data.firstIndex(of: 0x0A) {
            data = data.subdata(in: data.index(after: nl)..<data.endIndex)   // 丢掉半行
        }
        logView.string = String(decoding: data, as: UTF8.self)
        logView.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        logView.textColor = .labelColor
        scrollToEnd()
    }

    /// 横幅不可用时在界面上直说，避免用户以为「提醒坏了」
    func refreshAuthHint() {
        guard window != nil, let hint = authHint else { return }
        let wantsBanner = Settings.shared.notifyStyle != .alert
        if AppNotifications.authorized || !wantsBanner {
            hint.isHidden = true
        } else {
            hint.isHidden = false
            hint.stringValue = t("⚠️ 系统通知未授权：横幅不可用，提醒会自动改用弹窗（设置… 里可一键开启）",
                                 "⚠️ Notifications not authorized: banners unavailable, alerts fall back to a panel (enable in Settings)")
        }
    }

    /// 绑定状态行（已绑定 / 尚未绑定）
    func refreshBindingHint() {
        guard window != nil, let hint = bindHint else { return }
        let s = Settings.shared
        if s.hasBinding {
            hint.stringValue = t("🎯 已绑定：\(s.boundGameName)（\(s.boundGameBundleID)）",
                                 "🎯 Bound: \(s.boundGameName) (\(s.boundGameBundleID))")
            hint.textColor = .secondaryLabelColor
        } else {
            hint.stringValue = t("🎯 还没绑定游戏：点「绑定游戏…」从正在运行的应用里选择云·绝区零",
                                 "🎯 No game bound yet: click “Bind game…” and pick 云·绝区零 from running apps")
            hint.textColor = .systemOrange
        }
    }

    /// 离屏渲染主界面（--ui-snapshot 用，不显示到屏幕）
    func renderSnapshot(to path: String) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 460),
                         styleMask: [.titled, .closable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = t("云绝区零排队监控", "ZZZ Queue Monitor")
        build(w.contentView!)
        window = w
        // 文档截图用示例日志（不读取真实日志，避免把个人排队信息带进开源仓库）
        logView.string = t("""
        [20:03:41] 🚶 排队中（前方 213 位）｜截图 53ms · OCR 312ms
        [20:04:41] ⚡️ 前方少于 10 位，识别间隔自动加快到 30 秒
        [20:04:41] 🚶 排队中（前方 9 位）｜截图 51ms · OCR 305ms
        [20:05:11] ⏰ 临近提醒：前方 4 位（阈值：少于 5 位），已发送
        [20:06:11] 🔍 首次检测到疑似游戏画面 → 提高识别频率与分辨率（2560px）确认
        [20:06:16] 🎉 排队成功，已进入游戏！提醒已发送（弹窗，登录页特征确认）。
        [20:06:16] 💤 已休眠：游戏运行期间不再截图与 OCR。
        """, """
        [20:03:41] 🚶 Queueing (213 ahead) | capture 53ms · OCR 312ms
        [20:04:41] ⚡️ Fewer than 10 ahead — polling every 30s
        [20:04:41] 🚶 Queueing (9 ahead) | capture 51ms · OCR 305ms
        [20:05:11] ⏰ Almost your turn: 4 ahead (threshold: <5), alert sent
        [20:06:11] 🔍 Possible game screen detected → confirming at 2560px
        [20:06:16] 🎉 Queue complete! Alert sent (panel, login-screen match).
        [20:06:16] 💤 Dormant: no capture or OCR while in game.
        """)
        applyStatus(status: t("排队中（前方 9 位）", "Queueing (9 ahead)"),
                    detail: t("每 180 秒检查 · 加速 30s · 上次 20:04:41",
                              "every 180s · fast 30s · last 20:04:41"), symbol: "hourglass")
        refreshAuthHint()
        authHint.isHidden = true   // 文档截图不展示本机通知授权状态
        bindHint.stringValue = t("🎯 已绑定：云·绝区零（com.miHoYo.cloudgames.Nap）",
                                 "🎯 Bound: 云·绝区零 (com.miHoYo.cloudgames.Nap)")
        bindHint.textColor = .secondaryLabelColor
        w.contentView?.layoutSubtreeIfNeeded()
        if let v = w.contentView { snapshotPNG(of: v, to: path) }
        window = nil
    }

    private func appendLog(_ line: String) {
        logView.textStorage?.append(NSAttributedString(
            string: line + "\n",
            attributes: [.font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
                         .foregroundColor: NSColor.labelColor]))
        trimOldLines(400)
        scrollToEnd()
    }

    private func trimOldLines(_ keep: Int) {
        guard let storage = logView.textStorage else { return }
        let s = storage.string as NSString
        var breaks = 0
        var idx = s.length
        while idx > 0, breaks <= keep {
            idx -= 1
            if s.character(at: idx) == 0x0A { breaks += 1 }
        }
        if breaks > keep { storage.deleteCharacters(in: NSRange(location: 0, length: idx + 1)) }
    }

    private func scrollToEnd() {
        logView.scrollRangeToVisible(NSRange(location: (logView.string as NSString).length, length: 0))
    }

    private func build(_ root: NSView) {
        statusIcon = NSImageView()
        statusIcon.image = NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 34, weight: .regular))
        statusTitle = NSTextField(labelWithString: t("启动中…", "Starting…"))
        statusTitle.font = .systemFont(ofSize: 16, weight: .semibold)
        statusDetail = NSTextField(labelWithString: " ")
        statusDetail.font = .systemFont(ofSize: 11)
        statusDetail.textColor = .secondaryLabelColor

        let titleBlock = NSStackView(views: [statusTitle, statusDetail])
        titleBlock.orientation = .vertical
        titleBlock.alignment = .leading
        titleBlock.spacing = 3
        let header = NSStackView(views: [statusIcon, titleBlock])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 12

        authHint = NSTextField(labelWithString: " ")
        authHint.font = .systemFont(ofSize: 10)
        authHint.textColor = .systemOrange
        authHint.lineBreakMode = .byWordWrapping
        authHint.preferredMaxLayoutWidth = 440
        authHint.isHidden = true

        bindHint = NSTextField(labelWithString: " ")
        bindHint.font = .systemFont(ofSize: 10)
        bindHint.textColor = .secondaryLabelColor
        bindHint.lineBreakMode = .byWordWrapping
        bindHint.preferredMaxLayoutWidth = 440

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        logView = NSTextView()
        logView.isEditable = false
        logView.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        logView.autoresizingMask = [.width]
        logView.isVerticallyResizable = true
        logView.isHorizontallyResizable = false
        logView.textContainer?.widthTracksTextView = true
        logView.backgroundColor = .textBackgroundColor
        scroll.documentView = logView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let checkBtn = NSButton(title: t("立即检查", "Check now"), target: self, action: #selector(checkNowTapped))
        checkBtn.bezelStyle = .rounded
        let bindBtn = NSButton(title: t("绑定游戏…", "Bind game…"), target: self, action: #selector(bindGameTapped))
        bindBtn.bezelStyle = .rounded
        let testBtn = NSButton(title: t("测试提醒", "Test alert"), target: self, action: #selector(testNotifyTapped))
        testBtn.bezelStyle = .rounded
        let settingsBtn = NSButton(title: t("设置…", "Settings…"), target: self, action: #selector(settingsTapped))
        settingsBtn.bezelStyle = .rounded
        let logBtn = NSButton(title: t("打开日志文件", "Open log"), target: self, action: #selector(logFileTapped))
        logBtn.bezelStyle = .rounded
        let buttons = NSStackView(views: [checkBtn, bindBtn, testBtn, settingsBtn, logBtn])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let stack = NSStackView(views: [header, authHint, bindHint, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 260),
        ])
    }

    @objc private func checkNowTapped() {
        monitor?.requestCheckNow()
        log(t("已请求立即检查", "Check requested"))
    }

    @objc private func testNotifyTapped() {
        deliverNotification(title: "云绝区零监控 · 测试", message: "这就是当前设置的提醒效果 ✅")
    }

    @objc private func settingsTapped() { SettingsWindow.shared.show() }

    @objc private func bindGameTapped() { BindingWindow.shared.show() }

    @objc private func logFileTapped() { NSWorkspace.shared.open(logFileURL) }
}

// MARK: - 菜单栏 UI（图形模式）

@MainActor
final class StatusUI: NSObject {
    static var current: StatusUI?
    let opts: Options
    var monitor: Monitor?
    private(set) var lastStatus: (text: String, detail: String, symbol: String)?
    private var item: NSStatusItem!
    private var statusLine: NSMenuItem!
    private var detailLine: NSMenuItem!

    init(opts: Options) {
        self.opts = opts
        super.init()
    }

    func install() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "questionmark.circle",
                                     accessibilityDescription: t("云绝区零排队监控", "ZZZ Queue Monitor"))
        let menu = NSMenu()
        menu.autoenablesItems = false
        statusLine = NSMenuItem(title: t("状态：启动中…", "Status: Starting…"), action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        detailLine = NSMenuItem(title: " ", action: nil, keyEquivalent: "")
        detailLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(detailLine)
        menu.addItem(.separator())
        let main = NSMenuItem(title: t("主界面", "Dashboard"), action: #selector(showMainTapped), keyEquivalent: "m")
        main.target = self
        main.isEnabled = true
        menu.addItem(main)
        let bind = NSMenuItem(title: t("绑定游戏…", "Bind game…"), action: #selector(bindGameTapped), keyEquivalent: "")
        bind.target = self
        bind.isEnabled = true
        menu.addItem(bind)
        let check = NSMenuItem(title: t("立即检查", "Check now"), action: #selector(checkNowTapped), keyEquivalent: "r")
        check.target = self
        check.isEnabled = true
        let test = NSMenuItem(title: t("测试提醒", "Test alert"), action: #selector(testNotifyTapped), keyEquivalent: "t")
        test.target = self
        test.isEnabled = true
        let settings = NSMenuItem(title: t("设置…", "Settings…"), action: #selector(openSettingsTapped), keyEquivalent: ",")
        settings.target = self
        settings.isEnabled = true
        let quit = NSMenuItem(title: t("退出", "Quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.isEnabled = true
        menu.addItem(check)
        menu.addItem(test)
        menu.addItem(settings)
        menu.addItem(.separator())
        menu.addItem(quit)
        item.menu = menu
    }

    func update(status: String, detail: String, symbol: String) {
        statusLine.title = t("状态：", "Status: ") + status
        detailLine.title = detail
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: status)
        lastStatus = (status, detail, symbol)
        MainWindow.shared.applyStatus(status: status, detail: detail, symbol: symbol)
    }

    @objc private func showMainTapped() { MainWindow.shared.show() }

    @objc private func checkNowTapped() { monitor?.requestCheckNow() }

    @objc private func testNotifyTapped() {
        deliverNotification(title: t("云绝区零监控 · 测试", "ZZZ Queue Monitor · Test"),
                            message: t("这就是当前设置的提醒效果 ✅", "This is what alerts look like with your current settings ✅"))
        log(t("测试提醒已按当前设置发送（\(Settings.shared.notifyStyle.description)）",
              "Test alert sent with current settings (\(Settings.shared.notifyStyle.description))"))
    }

    @objc private func openSettingsTapped() {
        SettingsWindow.shared.show()
    }

    @objc private func bindGameTapped() {
        BindingWindow.shared.show()
    }
}

/// 单实例锁：flock 在进程退出时自动释放，不会残留死锁（比查运行应用列表更可靠）
/// 保存 fd 供「授权后自重启」时主动释放，避免新旧实例互相把对方顶掉。
private var instanceLockFD: Int32 = -1

private func acquireSingleInstanceLock() -> Bool {
    let dir = NSHomeDirectory() + "/Library/Application Support"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let suffix = ProcessInfo.processInfo.environment["ZZZ_INSTANCE_SUFFIX"] ?? ""
    let path = dir + "/云绝区零排队监控.instance\(suffix).lock"
    let fd = open(path, O_CREAT | O_RDWR, 0o644)
    guard fd >= 0 else { return true }   // 打不开就不阻塞启动
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        close(fd)
        return false
    }
    instanceLockFD = fd
    return true   // fd 保持打开，持锁至进程退出
}

/// 释放单实例锁（仅用于「退出前把接力棒交给新实例」）
private func releaseSingleInstanceLock() {
    guard instanceLockFD >= 0 else { return }
    flock(instanceLockFD, LOCK_UN)
    close(instanceLockFD)
    instanceLockFD = -1
}

/// 重启自身：先释放单实例锁，再直接 exec。
/// 语言切换、权限生效等场景共用；不走 LaunchServices（本项目 LS 有静默失败史）。
func relaunchApplication() {
    guard Bundle.main.bundleURL.pathExtension == "app",
          let exe = Bundle.main.executableURL else { return }
    releaseSingleInstanceLock()
    let p = Process()
    p.executableURL = exe
    do {
        try p.run()
        Thread.sleep(forTimeInterval: 0.5)   // 给新实例抢锁的时间
    } catch {
        log(t("❌ 自动重启失败: \(error.localizedDescription)（请手动重新打开应用）",
              "❌ Relaunch failed: \(error.localizedDescription) (please reopen the app manually)"))
    }
}

// MARK: - 图形模式入口（菜单栏应用，无 Dock 图标）

@MainActor
enum GUIApp {
    static let bundleID = appBundleID
    static var activity: NSObjectProtocol?   // 防 App Nap，保持定时准确

    /// 重新申请电源断言：把「防 App Nap」和「是否阻止空闲休眠」分开控制
    static func applyPowerSetting() {
        if let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
        let options: ProcessInfo.ActivityOptions = Settings.shared.keepAwake
            ? [.userInitiated]                              // 含 idleSystemSleepDisabled
            : [.userInitiatedAllowingIdleSystemSleep]       // 只防 App Nap，允许空闲休眠
        activity = ProcessInfo.processInfo.beginActivity(options: options,
                                                         reason: "云绝区零排队监控")
    }

    static func run(opts: Options) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        // 已有实例在跑：请它亮出主界面，自己静默退出（不弹框不抢焦点）
        guard acquireSingleInstanceLock() else {
            DistributedNotificationCenter.default().post(
                name: Notification.Name("\(appBundleID).showMain"), object: nil)
            exit(0)
        }

        applyPowerSetting()   // 按设置申请电源断言（防 App Nap；可选防系统休眠）
        log(t("电源策略：\(Settings.shared.keepAwake ? "监控期间防止空闲休眠" : "允许空闲休眠")",
                  "Power policy: \(Settings.shared.keepAwake ? "prevent idle sleep while monitoring" : "allow idle sleep")"))
        runningAsGUIApp = true
        if ProcessInfo.processInfo.environment["ZZZ_TEST"] != "1",
           Settings.shared.followGame { GameFollow.installIfNeeded() }   // 幂等：仅在缺失/路径变化时重装

        let monitor = Monitor(opts: opts, gui: true)
        let ui = StatusUI(opts: opts)
        ui.monitor = monitor
        monitor.ui = ui
        ui.install()
        StatusUI.current = ui
        MainWindow.shared.monitor = monitor
        // 启动必亮主界面（手动点开或跟随游戏启动，都有可见反馈）；模拟时可关闭
        if ProcessInfo.processInfo.environment["ZZZ_NO_UI"] != "1" {
            MainWindow.shared.show()
        }
        // 通知权限要在应用已经可见/激活之后再请求，否则系统弹窗可能被吞掉
        AppNotifications.bootstrap()
        // 绑定完成后的动作：装看门狗、立即检查一轮、刷新界面状态
        BindingWindow.shared.onBound = {
            if Settings.shared.followGame { GameFollow.installIfNeeded() }
            StatusUI.current?.monitor?.requestCheckNow()
            MainWindow.shared.refreshBindingHint()
            SettingsWindow.shared.refreshBinding()
            log(t("🎯 绑定完成：之后游戏打开自动启动监控，退出自动关闭",
                  "🎯 Binding active: the monitor now starts and stops with the game"))
        }
        // 用户去系统设置改过通知权限 → 回到应用时刷新状态与界面提示
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            AppNotifications.refresh()
            MainWindow.shared.refreshAuthHint()
        }
        // 别的实例请求亮窗（重复启动时转交给本实例）
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("\(appBundleID).showMain"), object: nil, queue: .main) { _ in
            MainWindow.shared.show()
        }
        // 外部触发一条真实测试提醒（用于调试：notifyutil -p <bundle-id>.testNotify）
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("\(appBundleID).testNotify"), object: nil, queue: .main) { _ in
            log(t("🧪 收到外部测试提醒请求", "🧪 External test-alert request received"))
            deliverNotification(title: "云绝区零监控 · 测试", message: "这就是当前设置的提醒效果 ✅")
        }
        Task.detached { await monitor.run() }
        // 首次使用：引导从「正在运行的应用」里选择云·绝区零并检测画面。
        // 已绑定 / 用户点过「稍后再说」→ 不再自动弹（主界面与菜单里随时可重新打开）。
        if !Settings.shared.hasBinding, !Settings.shared.onboardDismissed,
           ProcessInfo.processInfo.environment["ZZZ_SKIP_BIND"] != "1",
           ProcessInfo.processInfo.environment["ZZZ_NO_UI"] != "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                BindingWindow.shared.show()
                log(t("🧭 首次使用：已打开「绑定游戏」引导（从正在运行的应用里选择云·绝区零）",
                      "🧭 First run: opened the Bind game guide (pick 云·绝区零 from running apps)"))
            }
        }
        app.run()
    }
}

// MARK: - 超时保护

/// 给可能永久挂起的异步调用（尤其是 SCScreenshotManager）套一层超时。
/// 不能用 TaskGroup：group 返回前会等待所有子任务结束，若 SCK 真卡死（不响应取消），
/// 即使超时分支先返回也出不来。这里用「谁先到谁恢复」的一次性 continuation：超时立即返回，
/// 被放弃的调用即使稍后才返回也会被丢弃。
func withTimeout<T>(seconds: Double, operation: @escaping () async -> T?) async -> T? {
    let gate = OnceGate<T?>()
    return await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
        gate.attach(cont)
        Task {
            let r = await operation()
            gate.resume(with: r)
        }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            gate.resume(with: nil)
        }
    }
}

/// 一次性闸门：只让第一个到达的结果恢复 continuation（跨线程安全）。
private final class OnceGate<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Never>?
    private var finished = false

    func attach(_ c: CheckedContinuation<T, Never>) {
        lock.lock(); cont = c; lock.unlock()
    }

    func resume(with value: T) {
        lock.lock()
        guard !finished, let c = cont else { lock.unlock(); return }
        finished = true
        cont = nil
        lock.unlock()
        c.resume(returning: value)
    }
}

/// OCR 也加超时：Vision 在极端情况下可能长时间不返回，阻塞整轮识别。
func recognizeTextWithTimeout(_ img: CGImage, seconds: Double = 20)
    -> (text: String, observations: [OCRItem])? {
    let sem = DispatchSemaphore(value: 0)
    var out: (text: String, observations: [OCRItem])?
    DispatchQueue.global(qos: .userInitiated).async {
        out = try? recognizeText(img)
        sem.signal()
    }
    if sem.wait(timeout: .now() + seconds) == .success { return out }
    return nil
}

/// 同步读取通知授权状态（自检等同步上下文用，避免在 async 里直接 wait 信号量）
func notificationStatusSync(timeout: TimeInterval = 3) -> UNAuthorizationStatus {
    guard AppNotifications.isAvailable else { return .notDetermined }
    var st: UNAuthorizationStatus = .notDetermined
    let sem = DispatchSemaphore(value: 0)
    UNUserNotificationCenter.current().getNotificationSettings { s in
        st = s.authorizationStatus
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + timeout)
    return st
}

// MARK: - 监控主循环

final class Monitor {
    let opts: Options
    let gui: Bool
    weak var ui: StatusUI?

    // 截图缓存：复用 SCContentFilter，避免每轮重新枚举全部可共享窗口
    private var cachedSC: (windowID: CGWindowID, filter: SCContentFilter)?

    private let checkNowFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    private var nextDelayOverride: TimeInterval?

    private var permissionOK = CGPreflightScreenCaptureAccess()
    private var permissionPrompted = false
    private var permissionWasRevoked = false   // 运行期间权限被收回过（重新授予后需重启才稳定生效）
    private var seenQueue = false            // 本轮是否已观察到排队弹窗
    private var lastCount: Int?              // 最近一次前方人数
    private var lastETA: String?             // 最近一次预计等待（读不到为 nil）
    private var layoutWarned = false         // 已就「排队页读不到人数」提示过一次（UI 改版排查用）
    private var notified = false             // 本轮是否已通知
    private var confirming = false           // 排队弹窗消失后的快速确认阶段
    private var confirmHits = 0
    private var confirmDeadline = Date.distantFuture
    private var lastGray: [UInt8]?
    private var minimizedWarned = false
    private var dormant = false               // 排队成功进游戏后：停止一切截图与 OCR
    private var nearNotified = false          // 本次排队是否已发过「临近提醒」
    private var nearLowHits = 0               // 连续读到「低于阈值」的次数（防 OCR 单帧误读）
    private var gameTextHits = 0              // 确认阶段连续读到「登录页强特征」的次数
    private var noQueueGameHits = 0           // 无排队记录却持续识别到游戏画面（更新/重启后已在游戏中）
    private var postQueueDeadline: Date?      // 排队弹窗消失后的观察期（防止瞬时启动器页清掉排队状态）
    private var networkNotified = false       // 本次排队是否已提示过网络异常
    private var queueGoneSince: Date?         // 首次看到“排队页面消失”的时间（2 秒复检）
    private var fastModeLogged = false        // 是否已记录「临近加速」
    private(set) var lastCheckAt: Date?       // 最近一轮检查时间（界面展示用）
    // —— 后台守护（v1.2，见 guardPoll）——
    private var abortNotified = false            // 本次排队是否已提示「排队已中止」弹窗
    private var guardWindowID: CGWindowID = 0     // 最近一轮找到的游戏窗口
    private var guardGamePID: pid_t = 0           // 游戏进程（读取挂起计数用）
    private var guardAlertAt: Date?              // 最近一次「已被系统挂起」报警的时间（中止提醒据此避免二次响铃）
    private var guardEpisode = GuardEpisode()    // 当前这段「不在当前桌面」时间内已经提醒过什么
    private var captureFailStreak = 0            // 截图连续失败次数（用来压低刷屏日志）
    /// 供主线程读的守护快照（hidden = 窗口不可见且在排队，suspended = 已被系统挂起）
    private let guardState = OSAllocatedUnfairLock<(hidden: Bool, suspended: Bool)>(initialState: (false, false))

    init(opts: Options, gui: Bool = false) {
        self.opts = opts
        self.gui = gui
    }

    func requestCheckNow() {
        checkNowFlag.withLock { $0 = true }
    }

    /// 本轮实际使用的间隔：人数少于阈值时自动加快（阈值/间隔均可设置）
    func effectiveInterval() -> Int {
        let s = Settings.shared
        let base = s.intervalEffective
        guard seenQueue, !notified else { return base }
        return acceleratedInterval(base: base, fastThreshold: s.fastThreshold,
                                   fastInterval: s.fastInterval, enabled: s.fastEnabled,
                                   count: lastCount)
    }

    /// 主界面状态卡第二行（设置变更后可立即刷新，无需等下一轮）
    func currentDetailText() -> String {
        let base = Settings.shared.intervalEffective
        let actual = effectiveInterval()
        let speed = actual < base ? t(" · 加速 \(actual)s", " · fast \(actual)s") : ""
        let last = lastCheckAt.map { logFormatter.string(from: $0) } ?? "—"
        let g = guardState.withLock { $0 }
        var guardText = ""
        if g.suspended { guardText = t(" · 游戏已被系统挂起 ⚠️", " · game suspended by macOS ⚠️") }
        else if g.hidden { guardText = t(" · 游戏不在当前桌面", " · game off the current desktop") }
        return t("每 \(base) 秒检查\(speed) · 上次 \(last)", "every \(base)s\(speed) · last \(last)") + guardText
    }

    func run() async {
        if !permissionOK && !gui {
            log(t("❌ 缺少「屏幕录制」权限，无法后台截图。", "❌ Screen Recording permission is missing; cannot capture in the background."))
            log(t("   系统设置 › 隐私与安全性 › 屏幕录制 → 勾选运行本程序的终端/应用，然后重新运行。",
                      "   System Settings › Privacy & Security › Screen Recording → tick the terminal/app, then rerun."))
            exit(2)
        }
        log(t("监控启动：每 \(Settings.shared.intervalEffective) 秒后台识别一次「\(opts.windowFilter)」窗口（不会把游戏带到前台）",
                  "Monitoring every \(Settings.shared.intervalEffective)s in the background (never brings the game to the front)"))
        if Settings.shared.hasBinding {
            log(t("🎯 绑定应用：\(Settings.shared.boundGameName)（\(Settings.shared.boundGameBundleID)）→ 只跟随并识别这个应用",
                  "🎯 Bound app: \(Settings.shared.boundGameName) (\(Settings.shared.boundGameBundleID)) → following this app only"))
        }
        if !gui { AppNotifications.loadStatusSync() }   // CLI 模式也读取真实授权状态，避免误判「横幅不可用」
        prewarmOCR()
        while true {
            nextDelayOverride = nil
            if dormant {
                // 休眠：零截图、零 OCR；轻睡等待「立即检查」唤醒
                if await sleepInterruptible(2) {
                    log(t("💤 休眠中被手动唤醒，执行一轮识别…", "💤 Woken from dormancy, running one check…"))
                    let exitAfter = await tick()
                    if exitAfter { break }
                }
                continue
            }
            let exitAfter = await tick()
            if exitAfter { break }
            let sleepSec = nextDelayOverride ?? (confirming ? 5 : TimeInterval(effectiveInterval()))
            await sleepInterruptible(sleepSec)
        }
    }

    /// 预热 Vision 中文模型：首次 OCR 冷启动可能 20s+（模型装载），预热后首轮恢复 ~300ms
    private func prewarmOCR() {
        DispatchQueue.global(qos: .utility).async {
            guard let ctx = CGContext(data: nil, width: 64, height: 24, bitsPerComponent: 8, bytesPerRow: 256,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 24))
            guard let img = ctx.makeImage() else { return }
            _ = try? recognizeText(img)
            log(t("🔥 Vision 中文模型预热完成", "🔥 Vision model prewarmed"))
        }
    }

    /// 可被「立即检查」打断的睡眠；返回是否被打断
    /// 用单调时钟算「还差多久到点」，而不是每轮固定减 0.25：
    /// 后者会因调度开销累积漂移（实测设 30 秒实际 35 秒，设 180 秒实际 213 秒）。
    /// 睡眠期间每 2 秒做一次后台守护轮询（只读系统状态，见 guardPoll）。
    @discardableResult
    private func sleepInterruptible(_ sec: TimeInterval) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(sec * 1000)))
        var sincePoll = ContinuousClock.Duration.seconds(10)   // 刚进入睡眠时先轮询一次
        while true {
            let now = checkNowFlag.withLock { state -> Bool in
                let v = state
                state = false
                return v
            }
            if now { return true }
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining <= .zero { return false }
            if sincePoll >= .seconds(2) {
                await guardPoll()
                sincePoll = .zero
            }
            let slice = min(remaining, .milliseconds(250))
            try? await Task.sleep(for: slice)
            sincePoll += slice
        }
    }

    /// 后台守护轮询（排队期间每 2 秒一次）：只读「窗口是否在当前桌面 / 进程是否被挂起」，不改动任何窗口、不抢焦点。
    /// 声音规则——一次事故只响一次：
    /// · 窗口离开当前桌面满 20 秒 → 静音横幅一次（还没出事，不发声）；
    /// · 真的被系统挂起 → 按用户的提醒方式响一次，之后不重复（见 GuardEpisode）；
    /// · 窗口回到当前桌面并恢复运行 → 清零，并收掉还挂着的「已被系统挂起」弹窗。
    private func guardPoll() async {
        guard Settings.shared.guardEnabled, seenQueue, !notified, !dormant, !confirming,
              guardWindowID != 0, guardGamePID != 0 else {
            let was = guardState.withLock { $0 }
            guardState.withLock { $0 = (false, false) }
            if was != (false, false) { await MainActor.run { MainWindow.shared.refreshDetail() } }
            return
        }
        let was = guardState.withLock { $0 }
        let visible = windowIsOnScreen(guardWindowID)
        // 挂起与否每次都读，不和「窗口可见」绑定：万一系统在窗口仍在屏时挂起它，同样要立刻报
        let suspended = (taskSuspendCount(pid: guardGamePID) ?? 0) > 0
        let event = guardEpisode.poll(visible: visible, suspended: suspended, now: .now)
        guardState.withLock { $0 = (!visible, suspended) }
        if was != (!visible, suspended) { await MainActor.run { MainWindow.shared.refreshDetail() } }
        if ProcessInfo.processInfo.environment["ZZZ_GUARD_DEBUG"] == "1" {
            // 排查守护问题用的逐次轮询日志（默认关闭）
            log("🧪 guardPoll visible=\(visible) suspended=\(suspended) hidden=\(guardEpisode.hiddenSince.map { Double($0.duration(to: .now).components.seconds) } ?? 0)s invisibleNotified=\(guardEpisode.invisibleNotified) suspendedNotified=\(guardEpisode.suspendedNotified) → \(event)")
        }
        let tail = lastCount.map { t("（最后：前方 \($0) 位）", " (last seen: \($0) ahead)") } ?? ""
        switch event {
        case .none:
            break
        case .suspended:
            guardAlertAt = Date()
            log(t("⛔ 后台守护：游戏已被 macOS 挂起，排队即将中断\(tail)——把游戏窗口切回当前桌面可立即恢复运行（本次只提醒这一次）",
                  "⛔ Guard: macOS has suspended the game; the queue is about to abort\(tail) — bring its window back to the current desktop to resume (alerted once for this episode)"))
                await MainActor.run {
                    deliverNotification(title: t("云·绝区零 已被系统挂起 ⛔", "ZZZ Cloud · Suspended by macOS ⛔"),
                                        message: t("游戏窗口不在当前桌面，已被 macOS 挂起，排队即将中断。尽快点 Dock 上的「云·绝区零」切回来，越快越可能保住排队。",
                                                   "The game window is off the current desktop and macOS has suspended it; the queue is about to abort. Click “ZZZ Cloud” in the Dock to switch back as soon as possible.") + tail)
                }
        case .invisible:
            // 还没被挂起：离开桌面满 20 秒静音提示一次（只有画面，不弹窗、不发声）
            log(t("⚠️ 后台守护：游戏窗口离开当前桌面已 20 秒 → 约 1 分钟后 macOS 会挂起它（已静音提示一次）",
                  "⚠️ Guard: the game window has been off the current desktop for 20s → macOS will suspend it in ~1 min (silent heads-up shown once)"))
                await MainActor.run {
                    showSilentBanner(title: t("云·绝区零 不在当前桌面 ⚠️", "ZZZ Cloud · Off the current desktop ⚠️"),
                                     message: t("游戏窗口在其他桌面 / 全屏应用后面 / 已最小化，约 1 分钟后 macOS 会挂起它并中止排队。把它放回当前桌面即可，被其他窗口盖住没关系。",
                                                "The game window is on another desktop / behind a full-screen app / minimized; macOS will suspend it in ~1 min and abort the queue. Bring it back to the current desktop — it is fine if other windows cover it."))
                }
        }
        // 游戏回来了：挂着的「已被系统挂起」弹窗自动收掉，不用再点「知道了」
        if was.suspended, visible, !suspended {
            await MainActor.run {
                SuccessAlert.shared.dismissIfTitle(hasPrefix: ["云·绝区零 已被系统挂起", "ZZZ Cloud · Suspended by macOS"])
            }
        }
    }

    /// ScreenCaptureKit 按窗口抓取（缓存 SCContentFilter，窗口可被完全遮挡，不会被带到前台）
    /// highRes：确认「是否进入游戏」时提高分辨率（2560px），便于读清登录页的小字
    private func captureWindow(_ win: GameWindow, highRes: Bool = false) async -> CGImage? {
        do {
            if cachedSC?.windowID != win.id {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                guard let scWin = content.windows.first(where: { $0.windowID == win.id }) else {
                    throw CaptureError.windowNotFound
                }
                cachedSC = (win.id, SCContentFilter(desktopIndependentWindow: scWin))
            }
            let cfg = SCStreamConfiguration()
            let maxW: CGFloat = highRes ? 2560 : 1920
            let maxH: CGFloat = highRes ? 1600 : 1280
            let scale = min(2.0, maxW / max(win.bounds.width, 1), maxH / max(win.bounds.height, 1))
            cfg.width = max(2, Int(win.bounds.width * scale))
            cfg.height = max(2, Int(win.bounds.height * scale))
            cfg.showsCursor = false
            cfg.ignoreShadowsSingleWindow = true
            return try await SCScreenshotManager.captureImage(contentFilter: cachedSC!.filter, configuration: cfg)
        } catch {
            cachedSC = nil   // 窗口可能已关闭/变化，下轮重建
            // 连续失败时只在第一次和之后每 6 次记一条，避免息屏 / 最小化期间每 10 秒刷两行
            if captureFailStreak == 0 || (captureFailStreak + 1) % 6 == 0 {
                log(t("截图失败: \(error.localizedDescription)（请检查屏幕录制权限）",
                            "Capture failed: \(error.localizedDescription) (check Screen Recording permission)"))
            }
            return nil
        }
    }

    /// 执行一轮识别；返回 true 表示应退出（--once 模式）
    func tick() async -> Bool {
        lastCheckAt = Date()
        // 屏幕录制权限（每轮都查：系统大版本更新或隐私设置里被关掉时也能发现）
        if !CGPreflightScreenCaptureAccess() {
            if permissionOK { permissionWasRevoked = true }   // 之前能用、现在被收回了
            if gui {
                if !permissionPrompted {
                    permissionPrompted = true
                    let testMode = ProcessInfo.processInfo.environment["ZZZ_TEST"] == "1"
                    log(testMode ? "⏳ 等待「屏幕录制」权限（测试模式，不自动打开系统设置）"
                                 : "⏳ 等待「屏幕录制」权限：已为你打开系统设置对应面板，勾选「云绝区零排队监控」后本应用会自动重启生效")
                    if !testMode,
                       let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(url)
                    }
                }
                nextDelayOverride = 3
                await ui?.update(status: t("等待屏幕录制权限…（授权后自动重启）", "Waiting for Screen Recording… (restarts after granting)"),
                                 detail: t("系统设置 › 隐私与安全性 › 屏幕录制", "System Settings › Privacy & Security › Screen Recording"), symbol: "lock.shield")
                return opts.once
            }
            return opts.once
        }
        if !permissionOK || permissionWasRevoked {
            permissionOK = true
            permissionPrompted = false
            let wasRevoked = permissionWasRevoked
            permissionWasRevoked = false
            log(wasRevoked ? t("✅ 屏幕录制权限已重新授予，自动重启以生效…", "✅ Screen Recording re-granted, restarting to apply…")
                           : t("✅ 屏幕录制权限已就绪，自动重启以生效…", "✅ Screen Recording granted, restarting to apply…"))
            if gui {
                relaunchSelf()
                exit(0)
            }
        }

        guard let win = findGameWindow(filter: opts.windowFilter) else {
            cachedSC = nil
            log(t("未找到匹配「\(opts.windowFilter)」的窗口，稍后重试…（可见窗口：\(windowCandidatesSummary())）",
                        "No window matching \"\(opts.windowFilter)\" yet, will retry… (visible windows: \(windowCandidatesSummary()))"))
            seenQueue = false
            confirming = false
            nextDelayOverride = 10
            // 窗口没了（游戏退出 / 关窗）：守护失去跟踪对象，整段后台状态作废
            guardWindowID = 0
            guardGamePID = 0
            guardEpisode.reset()
            await ui?.update(status: t("未找到游戏窗口（每 10 秒重试）", "Game window not found (retrying every 10s)"),
                             detail: t("打开云·绝区零后自动开始；关键字「\(opts.windowFilter)」",
                                       "Starts automatically once the game is open; keyword \"\(opts.windowFilter)\""), symbol: "xmark.circle")
            return opts.once
        }
        let minimized = !win.isOnScreen
        // 后台守护跟踪的就是这个窗口 / 进程（窗口最小化或在别的桌面时也拿得到）
        guardWindowID = win.id
        guardGamePID = win.pid
        if minimized {
            // 窗口不在当前 Space（其他桌面 / 别的应用全屏 / 最小化）。被同桌面的其他窗口盖住不算，不会走到这里。
            // 这种状态下 ScreenCaptureKit 抓不到有效画面（每次都会报「无法开始流播放」），iOS 应用也会在
            // 约 1 分钟后被系统挂起、排队中止——提示与预警统一由后台守护负责（guardPoll）。
            // 所以这里直接跳过本轮截图 / OCR：既不再刷失败日志，也不空耗电；窗口切回桌面后 10 秒内恢复识别。
            if !minimizedWarned {
                minimizedWarned = true
                log(t("⚠️ 游戏窗口不在当前桌面（其他桌面 / 全屏应用 / 最小化）→ 暂停截图，由后台守护提醒",
                      "⚠️ Game window is not on the current desktop (other desktop / full-screen app / minimized) → capture paused; the background guard takes over"))
            }
            lastGray = nil
            if confirming { confirming = false; confirmHits = 0; gameTextHits = 0 }   // 回到桌面后重新进入确认流程
            nextDelayOverride = 10
            await ui?.update(status: t("游戏不在当前桌面（切回后恢复识别）", "Game is off the current desktop (resumes when back)"),
                             detail: currentDetailText(), symbol: "exclamationmark.triangle")
            return opts.once
        } else {
            minimizedWarned = false
        }

        let t0 = DispatchTime.now()
        let captureTimeout: Double = confirming ? 15 : 12
        let captured = await withTimeout(seconds: captureTimeout) {
            await self.captureWindow(win, highRes: self.confirming)
        }
        guard let img = captured else {
            cachedSC = nil                 // 卡住的那次可能已失效，下轮重建过滤器
            captureFailStreak += 1
            nextDelayOverride = 10
            if captureFailStreak == 1 || captureFailStreak % 6 == 0 {
                log(t("⚠️ 截图超时/失败（SCK 可能卡住）→ 已跳过本轮并重置捕获" + (captureFailStreak > 1 ? "（已连续失败 \(captureFailStreak) 次，仍每 10 秒重试）" : ""),
                          "⚠️ Capture timed out/failed (SCK may be stuck) → skipped this round and reset capture" + (captureFailStreak > 1 ? " (\(captureFailStreak) in a row; still retrying every 10s)" : "")))
            }
            await ui?.update(status: t("截图超时/失败，重试中", "Capture timed out or failed, retrying"),
                             detail: t("已自动跳过本轮，稍后重试", "Skipped this round, will retry"), symbol: "exclamationmark.triangle")
            return opts.once
        }
        if captureFailStreak >= 6 { log(t("✅ 截图恢复（此前连续失败 \(captureFailStreak) 次）", "✅ Capture recovered (after \(captureFailStreak) failures)")) }
        captureFailStreak = 0
        let captureMs = msSince(t0)
        let gray = grayBytes(img)

        let t1 = DispatchTime.now()
        let ocrResult = recognizeTextWithTimeout(img)
        let ocrMs = msSince(t1)
        let timing = "｜截图 \(captureMs)ms · OCR \(ocrMs)ms" + (confirming ? " · 确认高清" : "")
        let text = ocrResult?.text ?? ""
        let state = classify(text)
        let strongGame = state == .game && gameStrongKeywords.contains(where: text.contains)
        // 通用触发：只要排队页面消失（变成登录页 / 启动器 / 网络提示 / 黑屏都算），
        // 复检确认后直接发「进入游戏」提醒——用户不用猜是不是排到了。
        let gone = queueGoneDecision(seenQueue: seenQueue, notified: notified, state: state,
                                     since: queueGoneSince, now: Date())
        if state == .queueing {
            queueGoneSince = nil
        } else if gone.start {
            queueGoneSince = Date()
            nextDelayOverride = 2
            log(t("👀 排队页面消失，2 秒后复检…", "👀 Queue screen is gone — rechecking in 2s…"))
        } else if gone.fire {
            notified = true
            queueGoneSince = nil
            let tail = lastCount.map { t("（最后：前方 \($0) 位）", " (last seen: \($0) ahead)") } ?? ""
            let netHit = networkPrompt(in: text)
            let kind = queueGoneAlertKind(strongGame: strongGame, networkHit: netHit)
            let title: String
            let msg: String
            switch kind {
            case .loginScreen:
                title = t("云·绝区零 排队结束，已到登录界面 🎮", "ZZZ Cloud · Queue finished — at the login screen 🎮")
                msg = t("排队界面已消失，已检测到游戏登录界面，快去登录吧！",
                        "The queue screen is gone and the game login screen is detected — go log in!")
            case .networkPrompt(let hit):
                title = t("云·绝区零 排队结束，游戏提示网络异常 ⚠️", "ZZZ Cloud · Queue finished, but the game shows a network alert ⚠️")
                msg = t("排队界面已消失（排队已结束），但画面出现「\(hit)」。请查看游戏窗口，通常重新连接即可进入游戏。",
                        "The queue screen is gone (the queue finished), but the game shows \"\(hit)\". Check the game window — reconnecting usually takes you in.")
            case .changed:
                title = t("云·绝区零 排队结束，正在进入游戏 🎮", "ZZZ Cloud · Queue finished — entering the game 🎮")
                msg = t("已检测不到排队界面（排队已结束），正在进入游戏，请查看游戏窗口。",
                        "The queue screen is no longer detected (the queue finished) — entering the game; check the game window.")
            }
            await MainActor.run { deliverNotification(title: title, message: msg + tail) }
            let why: String
            switch kind {
            case .loginScreen: why = "登录界面"
            case .networkPrompt(let hit): why = "网络提示：\(hit)"
            case .changed: why = "画面变化"
            }
            log(t("🔔 排队界面消失 → 已发「进入游戏」提醒（\(why)）",
                  "🔔 Queue screen gone → sent “entering the game” alert (\(why))"))
        } else if queueGoneSince != nil, state != .queueing, state != .queueAborted {
            nextDelayOverride = 2   // 还没到判定时间（如读不到文字需 4 秒）→ 保持 2 秒一轮复检
        }

        // 排队页仍在时的网络提示（早于页面消失的报错，单独提示一次）
        if state == .queueing, seenQueue, !networkNotified, let hit = networkPrompt(in: text) {
            networkNotified = true
            await MainActor.run {
                deliverNotification(title: t("云·绝区零 网络提示 ⚠️", "ZZZ Cloud · Network alert ⚠️"),
                                    message: t("画面出现「\(hit)」，请查看游戏窗口。",
                                               "The game shows \"\(hit)\" — please check the window."))
            }
            log(t("⚠️ 网络提示：\(hit)，已发送", "⚠️ Network prompt: \(hit), alert sent"))
        }
        let queueCountRaw: Int? = state == .queueing ? extractQueueCount(items: ocrResult?.observations ?? []) : nil
        let queueETA: String? = state == .queueing ? extractQueueETA(items: ocrResult?.observations ?? []) : nil
        var queueCount = queueCountRaw
        if !gui, let sim = opts.simulateCount, state == .queueing {
            queueCount = sim
            log(t("🧪 调试：伪造排队人数为 \(sim) 位（仅用于验证临近提醒）",
                        "🧪 Debug: faking queue count as \(sim) (near-turn alert test only)"))
        }

        switch state {
        case .queueing:
            if !seenQueue {
                // 新一次排队：上一次排队（可能中途关窗/退出过）遗留的状态一律清零，
                // 否则临近提醒、网络提示、加速记录等会沿用旧值，导致这次排队不再提醒。
                layoutWarned = false
                abortNotified = false
                guardAlertAt = nil
                guardEpisode.reset()
                lastCount = nil
                lastETA = nil
                nearNotified = false
                nearLowHits = 0
                networkNotified = false
                fastModeLogged = false
                gameTextHits = 0
                noQueueGameHits = 0
                confirming = false
                confirmHits = 0
                queueGoneSince = nil
                postQueueDeadline = nil
            }
            lastETA = queueETA
            // 读不到人数时留一条可诊断的日志（只记一次）：下次 UI 再改版，直接从日志看原始 OCR
            if queueCount == nil, !layoutWarned {
                layoutWarned = true
                log(t("⚠️ 识别到排队弹窗，但没读到人数（UI 可能改版）→ 原始 OCR：\(preview(text, limit: 220))",
                      "⚠️ Queue popup detected but no count found (UI may have changed) → raw OCR: \(preview(text, limit: 220))"))
            }
            if let c = queueCount {
                lastCount = c
                // 临近提醒：低于阈值并连续两次确认才提醒一次（同一次排队不重复）
                let th = Settings.shared.nearAlertCount
                let up = nearAlertUpdate(count: c, threshold: th, lowHits: nearLowHits,
                                         alreadyNotified: nearNotified,
                                         enabled: Settings.shared.nearAlertEnabled)
                nearLowHits = up.hits
                if up.fire {
                    nearNotified = true
                    await MainActor.run {
                        deliverNotification(title: t("云·绝区零 快排到了 ⏳", "ZZZ Cloud · Almost your turn ⏳"),
                                            message: t("前方仅剩 \(c) 位，准备进游戏吧！", "Only \(c) ahead — get ready!"))
                    }
                    log(t("⏰ 临近提醒：前方 \(c) 位（阈值：少于 \(th) 位），已发送",
                        "⏰ Near-turn alert: \(c) ahead (threshold: <\(th)), sent"))
                }
                if c >= th + 5 { nearNotified = false; nearLowHits = 0 }   // 人数明显回升 → 允许下次再提醒
            }
            seenQueue = true
            notified = false
            confirming = false
            confirmHits = 0
            noQueueGameHits = 0
            postQueueDeadline = nil
            dormant = false
            let actual = effectiveInterval()
            if actual < Settings.shared.intervalEffective, !fastModeLogged {
                fastModeLogged = true
                log(t("⚡️ 前方少于 \(Settings.shared.fastThreshold) 位，识别间隔自动加快到 \(actual) 秒",
                          "⚡️ Fewer than \(Settings.shared.fastThreshold) ahead — polling every \(actual)s"))
            } else if actual >= Settings.shared.intervalEffective {
                fastModeLogged = false
            }
            log(t("🚶 排队中", "🚶 Queueing") + queueSummary(count: queueCount, eta: queueETA)
                + t("｜画面: ", " | screen: ") + "\(preview(text))\(timing)")

        case .queueAborted:
            // 「游戏启动失败 / 排队已中止」弹窗：云游戏在后台被 macOS 挂起、心跳中断，服务器判排队失效。
            // 这次排队已经结束——立刻提醒（带声音），清状态回到待命；用户重新排队后会重新开始跟踪。
            confirming = false
            confirmHits = 0
            gameTextHits = 0
            noQueueGameHits = 0
            dormant = false
            postQueueDeadline = nil
            queueGoneSince = nil
            if !abortNotified {
                abortNotified = true
                // 10 分钟内已经为同一次事故响过「已被系统挂起」→ 这次不再发声，只留一条静音横幅（一次事故只响一次）
                let alreadyRung = guardAlertAt.map { Date().timeIntervalSince($0) < 600 } ?? false
                let tail = lastCount.map { t("（最后：前方 \($0) 位）", " (last seen: \($0) ahead)") } ?? ""
                // 按云·绝区零 3.4 客户端真实文案区分中止原因（用户退出 / 其他设备 / 人数已满 / 一般中止）
                let reason = queueAbortReason(of: text)
                let title: String, message: String, why: String
                switch reason {
                case .userExit:
                    title = t("云·绝区零 已退出排队", "ZZZ Cloud · Queue exited")
                    message = t("画面显示已退出排队，本次排队结束。", "The screen shows you left the queue; this queue session has ended.")
                    why = t("已退出排队", "left the queue")
                case .otherDevice:
                    title = t("云·绝区零 排队已中止（账号在其他设备排队）", "ZZZ Cloud · Queue aborted (queued on another device)")
                    message = t("账号已在其他设备开始排队，当前设备已退出排队。", "This account started queueing on another device; this device left the queue.")
                    why = t("账号在其他设备开始排队", "queued on another device")
                case .full:
                    title = t("云·绝区零 无法排队（排队人数已满）", "ZZZ Cloud · Cannot queue (queue is full)")
                    message = t("当前处于游戏高峰期，排队人数已满或等待时间过长，请稍后重试。", "Peak hours: the queue is full or the wait is too long — please try again later.")
                    why = t("排队人数已满/等待过长", "queue full / wait too long")
                case .aborted:
                    title = t("云·绝区零 排队已中止 ⚠️", "ZZZ Cloud · Queue aborted ⚠️")
                    message = t("游戏提示「游戏启动失败 / 排队已中止」，需要重新排队。",
                                "The game shows “Launch failed / queue aborted” — please queue again.")
                    why = t("游戏启动失败/排队已中止", "launch failed / queue aborted")
                }
                let hint = reason == .aborted ? t("多为排队期间游戏窗口不在当前桌面、被 macOS 挂起所致。", "Usually caused by the game window being off-screen and suspended by macOS.") : ""
                log(t("🛑 排队已中止（原因：\(reason.rawValue)）：识别到「\(why)」→ 已提醒\(alreadyRung ? "（挂起时已响过铃，这次静音）" : "")。\(hint)\(tail)",
                      "🛑 Queue aborted (reason: \(reason.rawValue)): detected “\(why)” → alert sent\(alreadyRung ? " (silently — the suspension alert already rang)" : ""). \(hint)\(tail)"))
                await MainActor.run {
                    let fullMessage = message + tail
                    if alreadyRung { showSilentBanner(title: title, message: fullMessage) }
                    else { deliverNotification(title: title, message: fullMessage) }
                }
            }
            seenQueue = false
            notified = false
            nearNotified = false
            nearLowHits = 0
            fastModeLogged = false
            networkNotified = false

        case .launcherHome:
            // 排队结束的瞬间，云流常会先闪一帧启动器主页，再切到游戏登录页。
            // 这里不能立刻清掉 seenQueue，否则下一帧登录页会被当成「本来就在游戏中」而漏报。
            let act = postQueueAction(seenQueue: seenQueue, notified: notified,
                                      deadline: postQueueDeadline, now: Date())
            if act.needsDeadline {
                postQueueDeadline = Date().addingTimeInterval(600)
                log(t("排队弹窗消失 → 进入 10 分钟观察期：若进入游戏仍会正常提醒",
                      "Queue popup is gone → 10-minute grace period: entering the game will still alert"))
            } else if act.expired {
                seenQueue = false
                postQueueDeadline = nil
                nearNotified = false
                nearLowHits = 0
                fastModeLogged = false
                log(t("10 分钟内未进入游戏 → 重新待命", "Not in game after 10 minutes → back to standby"))
            } else if act.keepQueue {
                let left = Int(((postQueueDeadline?.timeIntervalSinceNow ?? 0) / 60).rounded(.up))
                log(t("启动器主页（等待进入游戏，观察期剩余约 \(left) 分钟）",
                      "Launcher home (waiting for the game, about \(left) min left in the grace period)"))
            } else {
                seenQueue = false
                postQueueDeadline = nil
                nearNotified = false        // 重新排队时允许再次提醒
                nearLowHits = 0
                fastModeLogged = false
                networkNotified = false
            }
            confirming = false
            confirmHits = 0
            gameTextHits = 0
            noQueueGameHits = 0
            dormant = false
            log("🏠 \(state)\(timing)")

        case .game:
            if seenQueue && !notified {
                if !confirming {
                    confirming = true
                    confirmHits = 0
                    gameTextHits = 0
                    confirmDeadline = Date().addingTimeInterval(180)
                    log(t("🔍 首次检测到疑似游戏画面 → 提高识别频率与分辨率（2560px）确认",
                        "🔍 Possible game screen detected → confirming at 2560px with a faster interval"))
                }
                // 登录页真实锚点（点击进入游戏/点击登录/切换账号…）比「画面在动」更可靠：
                // 登录页可能是静态的，只靠动画会一直确认不了。
                gameTextHits = strongGame ? gameTextHits + 1 : 0
                let animated = isAnimated(img)
                if animated { confirmHits += 1 }
                // 用户要求「队列界面消失就立刻弹」：登录页强特征一次命中即提醒；
                // 没有文字时仍用 3 帧动效兜底，避免纯加载动画误报。
                if gameTextHits >= 1 || confirmHits >= 3 {
                    let extra = lastCount.map { t("（最后一次排队：前方 \($0) 位）", " (last seen: \($0) ahead)") } ?? ""
                    let style = Settings.shared.notifyStyle.description
                    await MainActor.run {
                        deliverNotification(title: t("云·绝区零 排队成功 🎮", "ZZZ Cloud · Queue complete 🎮"),
                                            message: t("已进入游戏，快去登录吧！", "You are in — go log in!") + extra)
                    }
                    dormant = true   // 已进游戏：停止一切截图与 OCR，直到手动唤醒或游戏重启
                    log(t("🎉 排队成功，已进入游戏！提醒已发送（\(style)，\(strongGame ? "登录页特征" : "画面动画")确认）。",
                        "🎉 Queue complete, game entered! Alert sent (\(style), confirmed by \(strongGame ? "login-screen text" : "frame animation"))."))
                    log(t("💤 已休眠：游戏运行期间不再截图与 OCR。", "💤 Dormant: no capture or OCR while in game."))
                    log(t("   退出游戏 → 看门狗同步关闭本应用；再次排队 → 点「立即检查」唤醒，或重启游戏自动重新监控。",
                        "   Quit the game → the watchdog stops this app; queue again → click Check now, or relaunch the game to restart monitoring."))
                    notified = true
                    seenQueue = false
                    postQueueDeadline = nil
                    queueGoneSince = nil
                    confirming = false
                    confirmHits = 0
                    gameTextHits = 0
                    nearNotified = false
                    nearLowHits = 0
                    fastModeLogged = false
                    networkNotified = false
                } else if Date() > confirmDeadline {
                    log(t("确认超时，回到常规监控", "Confirmation timed out; back to normal monitoring"))
                    confirming = false
                    confirmHits = 0
                    gameTextHits = 0
                    seenQueue = false
                } else {
                    log(t("❓ 疑似进入游戏，确认中 登录页特征 \(gameTextHits) · 动画 \(confirmHits)/3\(timing)",
                        "❓ Possible game screen, confirming: login text \(gameTextHits) · animation \(confirmHits)/3\(timing)"))
                }
            } else {
                if notified {
                    dormant = true   // 手动唤醒的那一轮：仍确认在游戏中 → 回到休眠
                    log(t("🎮 仍在游戏中 → 保持休眠（不截图/OCR）", "🎮 Still in game → staying dormant (no capture/OCR)"))
                } else if !seenQueue && strongGame && !loginPageSignal(in: text) {
                    // 游戏更新/电脑重启后，监控可能是在「已经进入游戏」的状态下被拉起：
                    // 连续两次命中游戏内锚点就判定已在游戏中，直接休眠，避免每 3 分钟空跑一次 OCR。
                    noQueueGameHits += 1
                    if noQueueGameHits >= 2 {
                        dormant = true
                        log(t("🎮 已在游戏中（无排队记录）→ 休眠，不再截图/OCR", "🎮 Already in game (no queue seen) → dormant, no capture/OCR"))
                        log(t("   点「立即检查」可唤醒重新监控。", "   Click Check now to wake it up again."))
                    } else {
                        log(t("🎮 疑似已在游戏中，再确认一次…\(timing)", "🎮 Looks like we are already in game — confirming once more…\(timing)"))
                    }
                } else if !seenQueue && strongGame {
                    // 登录页 / 进入游戏页（Windows 版打开后先看到米哈游登录页）：不是「已经在游戏中」，不休眠，等用户登录后继续监控排队
                    noQueueGameHits = 0
                    log(t("🔐 登录页 / 进入游戏页（等待进入游戏，继续监控）\(timing)", "🔐 Login / enter-game page (waiting for the game, still monitoring)\(timing)"))
                } else {
                    noQueueGameHits = 0
                    log("🎮 \(state) " + t("（持续监控中）", "(monitoring)") + "\(timing)")
                }
            }

        case .unreadable:
            noQueueGameHits = 0
            if seenQueue, let d = postQueueDeadline, Date() > d {
                seenQueue = false
                postQueueDeadline = nil
                log(t("10 分钟内未进入游戏 → 重新待命", "Not in game after 10 minutes → back to standby"))
            }
            log("…… \(state) " + t("（启动/加载中？）", "(starting/loading?)") + "\(timing)")
            if confirming && Date() > confirmDeadline {
                log(t("确认超时，回到常规监控", "Confirmation timed out; back to normal monitoring"))
                confirming = false
                confirmHits = 0
                gameTextHits = 0
                seenQueue = false
            }
        }

        let sym: String
        var statusText: String
        var detailText = currentDetailText()
        switch state {
        case .queueing:
            sym = "hourglass"
            statusText = t("排队中", "Queueing") + queueSummary(count: queueCount, eta: queueETA)
        case .queueAborted:
            sym = "exclamationmark.triangle"
            statusText = t("排队已中止 ⚠️", "Queue aborted ⚠️")
        case .launcherHome:
            sym = "desktopcomputer"
            statusText = "\(state)"
        case .game:
            sym = "gamecontroller"
            if confirming { statusText = t("疑似进入游戏，确认中 \(confirmHits)/3", "Confirming game screen \(confirmHits)/3") }
            else if notified { statusText = t("游戏中（已通知 ✅）", "In game (notified ✅)") }
            else { statusText = "\(state)" }
        case .unreadable:
            sym = "questionmark.circle"
            statusText = "\(state)"
        }
        if dormant {
            statusText = t("游戏中（监控已休眠 💤）", "In game (monitor asleep 💤)")
            detailText = t("已停止截图与 OCR · 点「立即检查」唤醒", "Capture and OCR paused · click Check now to wake")
        }
        await ui?.update(status: statusText, detail: detailText, symbol: sym)
        lastGray = gray
        return opts.once
    }

    private func isAnimated(_ img: CGImage) -> Bool {
        guard let cur = grayBytes(img) else { return false }
        guard let prev = lastGray else { return true }
        return meanAbsDiff(prev, cur) >= 2.0
    }

    private func preview(_ text: String, limit: Int = 60) -> String {
        String(text.replacingOccurrences(of: "\n", with: " ").prefix(limit))
    }

    /// 授权后自动重启（TCC 权限对新启动的进程才稳定生效）
    /// 注意：必须先释放单实例锁再拉新实例，否则新实例会以为「已有实例在跑」而自己退出 → 两个都退掉。
    private func relaunchSelf() { relaunchApplication() }
}

// MARK: - 调试工具（离屏快照 / 通知诊断）

/// 把视图离屏渲染成 PNG（不显示窗口、不抢焦点）
@MainActor
func snapshotPNG(of view: NSView, to path: String) {
    guard view.bounds.width > 1, view.bounds.height > 1,
          let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    // 先铺一层不透明背景，避免深色外观的文字画到透明画布上（看起来像空白）
    if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        NSColor.white.setFill()
        NSRect(origin: .zero, size: view.bounds.size).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
    view.cacheDisplay(in: view.bounds, to: rep)
    guard let data = rep.representation(using: .png, properties: [:]) else { return }
    try? data.write(to: URL(fileURLWithPath: path))
    print("已输出 \(path)（\(Int(view.bounds.width))×\(Int(view.bounds.height))）")
}

/// 把三个界面离屏渲染成 PNG，用于检查布局/遮挡（不打扰前台）
@MainActor
func runUISnapshot(to dir: String) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.appearance = NSAppearance(named: .aqua)   // 统一浅色外观，快照可读
    AppNotifications.loadStatusSync()             // 读取真实授权状态，截图才有意义
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    SettingsWindow.shared.renderSnapshot(to: dir + "/settings.png")
    MainWindow.shared.renderSnapshot(to: dir + "/main.png")
    BindingWindow.shared.renderSnapshot(to: dir + "/binding.png")
    SuccessAlert.shared.renderSnapshot(to: dir + "/alert.png")
    BannerAlert.shared.renderSnapshot(to: dir + "/banner.png")
    print("界面快照完成 → \(dir)")
}

/// 独立验证提醒效果：不占单实例锁、不启动监控，只按当前设置弹一次提醒后退出
@MainActor
func runUITest() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    AppNotifications.loadStatusSync()
    print("提醒方式: \(Settings.shared.notifyStyle.description)")
    print("提示音: \(Settings.shared.soundOn ? "开" : "关") ｜ Glass 音效可用: \(NSSound(named: "Glass") != nil)")
    print("系统横幅授权: \(AppNotifications.describe(AppNotifications.status))（未授权时会自动兜底）")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
        deliverNotification(title: "云绝区零监控 · 测试", message: "这就是当前设置的提醒效果 ✅")
        print("已发出测试提醒，注意屏幕")
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 9) { NSApp.terminate(nil) }
    app.run()
}

/// 打印通知授权状态；--ask 会真的请求一次（系统可能弹窗）
func runNotifyDiag(ask: Bool) {
    print("=== 通知权限诊断 ===")
    print("Bundle ID: \(Bundle.main.bundleIdentifier ?? "nil")")
    print("Bundle 路径: \(Bundle.main.bundlePath)")
    guard AppNotifications.isAvailable else {
        print("⚠️ 当前是裸二进制（不在 .app 包内），通知中心不可用；请在应用包内运行：")
        print("   /Applications/云绝区零排队监控.app/Contents/MacOS/zzz-monitor --diag-notify")
        exit(2)
    }
    let center = UNUserNotificationCenter.current()
    let sem = DispatchSemaphore(value: 0)
    var st: UNAuthorizationStatus = .notDetermined
    center.getNotificationSettings { s in
        st = s.authorizationStatus
        sem.signal()
    }
    if sem.wait(timeout: .now() + 3) == .timedOut { print("⚠️ 读取授权状态超时") }
    print("当前授权状态: \(AppNotifications.describe(st))（rawValue \(st.rawValue)）")
    guard ask else {
        print("提示：加 --ask 可请求一次授权")
        return
    }
    let sem2 = DispatchSemaphore(value: 0)
    center.requestAuthorization(options: [.alert, .sound]) { granted, error in
        print("请求结果: granted=\(granted)，error=\(error?.localizedDescription ?? "无")")
        sem2.signal()
    }
    _ = sem2.wait(timeout: .now() + 10)
    let sem3 = DispatchSemaphore(value: 0)
    var st2: UNAuthorizationStatus = .notDetermined
    center.getNotificationSettings { s in st2 = s.authorizationStatus; sem3.signal() }
    _ = sem3.wait(timeout: .now() + 3)
    print("请求后状态: \(AppNotifications.describe(st2))（rawValue \(st2.rawValue)）")
}

/// 调试：列出正在运行的应用并对云·绝区零跑一遍与界面相同的绑定检测。
/// `save` 为 true 时把检测通过的绑定写入设置（用于命令行/自动化验证首次绑定流程）。
func runBindTest(save: Bool) async {
    print("=== 绑定检测（与界面「检测并绑定」同一通路）===")
    let rows = selectableRunningApps()
    print("正在运行的应用（共 \(rows.count) 个；云·绝区零排最前）：")
    for r in rows.prefix(15) {
        print("  \(r.isGameLike ? "🎮" : "·") \(r.name)  [\(r.bundleID)]")
    }
    guard let target = rows.first(where: { $0.isGameLike }) else {
        print("❌ 列表里没有云·绝区零：请先打开游戏（给它 1~2 秒出现窗口）再运行")
        exit(2)
    }
    let result = await detectBoundGame(target)
    print("选中：\(target.name)  \(target.bundleID)  \(target.path)")
    print("\(result.ok ? "✅" : "❌") \(result.title)")
    print("   \(result.detail)")
    if result.ok, save {
        saveGameBinding(name: target.name, bundleID: target.bundleID, path: target.path)
        print("💾 已写入绑定：\(target.name)（\(target.bundleID)）→ \(target.path)")
    }
    exit(result.ok ? 0 : 2)
}

// MARK: - 自检

enum SelfTest {
    /// 自检用的真实排队截图：先看当前目录，再看打包产物附近
    static func defaultTestImage() -> String? {
        let candidates = [
            FileManager.default.currentDirectoryPath + "/tests/queue_screen.png",
            (Bundle.main.bundleURL.deletingLastPathComponent().path) + "/tests/queue_screen.png",
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    static func run(opts: Options) async {
        print("=== 云·绝区零 排队监控 · 自检 ===")
        var ok = true

        print("\n[1/7] 系统环境")
        print("  macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        // 后台守护靠 task 挂起计数判断「游戏是否被系统挂起」，先确认这台机器上读得到
        let selfSuspend = taskSuspendCount(pid: getpid())
        let passSuspend = selfSuspend == 0
        ok = ok && passSuspend
        print("  \(passSuspend ? "✅" : "❌") 进程挂起计数可读（自身 = \(selfSuspend.map(String.init) ?? "nil")，后台守护依赖它）")

        print("\n[2/7] 屏幕录制权限")
        if CGPreflightScreenCaptureAccess() {
            print("  ✅ 已授予（后台截图可用）")
        } else {
            print("  ❌ 未授予 → 系统设置 › 隐私与安全性 › 屏幕录制，勾选运行本程序的终端/应用后重跑")
            ok = false
        }

        print("\n[3/7] 状态分类器 + 几何人数提取（单元测试）")
        let cases: [(String, ScreenState, String)] = [
            ("排队中… 云服务器资源紧张，进入游戏后将使用免费时长。前方排队人数 341 位 预计等待时间 >90 分钟 退出排队",
             .queueing, "排队弹窗"),
            ("排队中⋯ 前方排队人数① ◆ 预计等待时间① >90分钟", .queueing, "排队弹窗（无数字也不误判）"),
            ("排队中⋯ 云服务器资源紧张，进入游戏后将使用免费时长。免费时长队列 前方2025人在排 约等122分钟 排队中 使用邦邦点可更快排到！0人在排 使用畅玩卡可立刻开玩！开始游戏",
             .queueing, "排队弹窗（新版 UI：前方 2025 人在排）"),
            ("正在排队 · 免费时长队列 · 前方 0 人 · 约等 3 分钟", .queueing, "排队弹窗（新版文案变体）"),
            ("排队失败，请稍后重试", .game, "排队失败（不算排队页面）"),
            // v1.2：真实 OCR（2026-12-06 09:20 日志）——中止弹窗叠在启动器主页上，
            // 旧版被主页的「不限时长 / 免费时长」误判成「排队中（预计 0 分钟）」，几小时都不报错。
            ("全端支持-畅享PC画质 开通畅玩卡 不限时长 免费时长 600 分钟 游戏启动失败 排队已中止，后台排队或设备息屏可能导致网络断开，请确保排队期间应用处于打开状态。 好的 开始游戏",
             .queueAborted, "排队已中止弹窗（叠在启动器主页上）"),
            ("游戏启动失败 排队已中止 好的", .queueAborted, "排队已中止弹窗（OCR 截断）"),
            ("游戏启动失败，请稍后重试", .game, "普通启动失败（没有「排队」字样，不算中止弹窗）"),
            ("全端支持·畅享PC画质 购买典藏计划 开通畅玩卡 不限时长 秒速开玩 免费时长 517 分钟 开始游戏",
             .launcherHome, "启动器主页"),
            ("点击进入游戏 适龄提示 16+ CADPA 点击登录 切换账号 CNPRODWin3.0.0_R17093596",
             .game, "游戏登录页（真实锚点）"),
            ("全端支持 开始游戏 畅玩卡 点击进入游戏 适龄提示",
             .game, "登录页与启动器词共存 → 判游戏"),
            ("点击进入 适龄提示：适合16周岁以上玩家 使用当前账号登入", .game, "游戏登录界面"),
            ("手机号注册/登录 短信验证码 已同意《用户协议》和《隐私政策》 进入游戏", .game, "米游社账号登录页"),
            ("点击屏幕开始 已登录账号 登出账号 选择服务器", .game, "登录后的选择服务器页"),
            ("网络异常 请检查网络后重试 确定", .game, "排队结束后的网络提示（不算排队）"),
            ("", .unreadable, "空白/加载中"),
        ]
        for (text, expected, name) in cases {
            let got = classify(text)
            let pass = got == expected
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") \(name) → \(got)")
        }

        // 来自云·绝区零 3.4 客户端真实文案（v3.4.0 zh-Hans Localizable.strings）
        print("  —— 客户端真实文案（3.4.0 Localizable.strings）——")
        let realCases: [(String, ScreenState, String)] = [
            ("目前正排在第12名, 共有30名玩家正在排队。", .queueing, "正排在第 N 名（旧/备用队列文案）"),
            ("目前正排在第 12 名 预计等待 3 分钟", .queueing, "正排在第 N 名 + 预计等待"),
            ("这条队列已排到 5 位，退出后进度会清空", .queueing, "已排到 N 位"),
            ("快速队列排队中", .queueing, "快速队列排队中"),
            ("优先排队中…", .queueing, "优先排队中"),
            ("队列准备中(3s)", .queueing, "队列准备中"),
            ("您已退出排队", .queueAborted, "用户主动退出排队"),
            ("账号已在其他设备开始排队，当前设备该账号退出排队", .queueAborted, "账号在其他设备排队"),
            ("抱歉，当前处于游戏高峰期，排队人数爆满，建议您在非高峰期体验", .queueAborted, "排队人数爆满"),
            ("当前队列异常，请重新排队，如有问题请联系客服。", .queueAborted, "当前队列异常"),
            ("游戏启动失败 请重新开启游戏", .queueAborted, "游戏启动失败（请重新开启游戏）"),
            ("点击任意处开始游戏", .game, "点击任意处开始游戏（登录/进入页）"),
            ("立即登录 退出登录", .game, "立即登录 / 退出登录"),
            ("网络不给力，请稍后再试", .game, "网络不给力（不作排队）"),
            ("连接超时，请更换网络或稍后再试", .game, "连接超时"),
            ("当前网络较差，建议切换到更流畅的网络。", .game, "当前网络较差"),
            ("登录已失效，请重新登录", .game, "登录已失效"),
            ("游戏启动中，黑屏时间可能较长，请耐心等待~", .game, "游戏启动中"),
        ]
        for (text, expected, name) in realCases {
            let got = classify(text)
            let pass = got == expected
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 真实文案·\(name) → \(got)（期望 \(expected)）")
        }
        let cnt1 = extractQueueCount(items: [OCRItem(text: "目前正排在第12名, 共有30名玩家正在排队。",
                                                   box: CGRect(x: 0.3, y: 0.5, width: 0.4, height: 0.03))])
        let passCnt1 = cnt1 == 12
        ok = ok && passCnt1
        print("  \(passCnt1 ? "✅" : "❌") 真实文案·「正排在第12名」人数 → \(cnt1.map(String.init) ?? "nil")")
        let cnt2 = extractQueueCount(items: [OCRItem(text: "这条队列已排到 5 位，退出后进度会清空",
                                                    box: CGRect(x: 0.3, y: 0.5, width: 0.4, height: 0.03))])
        let passCnt2 = cnt2 == 5
        ok = ok && passCnt2
        print("  \(passCnt2 ? "✅" : "❌") 真实文案·「已排到 5 位」人数 → \(cnt2.map(String.init) ?? "nil")")
        let etaReal = extractQueueETA(items: [OCRItem(text: "目前正排在第 12 名 预计等待 3 分钟",
                                                     box: CGRect(x: 0.3, y: 0.5, width: 0.4, height: 0.03))])
        let passEtaReal = etaReal == "3 分钟"
        ok = ok && passEtaReal
        print("  \(passEtaReal ? "✅" : "❌") 真实文案·「预计等待 3 分钟」→ \(etaReal ?? "nil")")
        let netRealCases: [(String, Bool)] = [
            ("网络不给力，请稍后再试", true),
            ("当前网络异常,请稍后重试", true),
            ("服务器出现异常，请稍后重试", true),
            ("网络已恢复", false),
        ]
        for (text, wantHit) in netRealCases {
            let hit = networkPrompt(in: text)
            let pass = (hit != nil) == wantHit
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 真实文案·网络提示「\(text)」→ \(hit.map { "命中「\($0)」" } ?? "不命中")")
        }
        let abortReasonCases: [(String, QueueAbortReason)] = [
            ("您已退出排队", .userExit),
            ("账号已在其他设备开始排队", .otherDevice),
            ("排队人数爆满", .full),
            ("排队已中止，后台排队或设备息屏可能导致网络断开", .aborted),
        ]
        for (text, want) in abortReasonCases {
            let got = queueAbortReason(of: text)
            let pass = got == want
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 真实文案·中止原因「\(text.prefix(12))」→ \(got.rawValue)（期望 \(want.rawValue)）")
        }
        print("  —— Windows 版客户端（云·绝区零 PC：Zenless Zone Zero Cloud.exe）——")
        let winLoginText = "进入游戏 账号密码 TapTap 输入手机号 验证码 发送 保留登录记录 已同意《用户协议》和《隐私政策》 +86"
        let winLoginState = classify(winLoginText)
        let passWinLogin = winLoginState == .game && gameStrongKeywords.contains(where: winLoginText.contains) && loginPageSignal(in: winLoginText)
        ok = ok && passWinLogin
        print("  \(passWinLogin ? "✅" : "❌") Windows 登录页 → 状态「\(winLoginState)」/ 强游戏锚点命中 / 登录页信号=真（不会误判为已在游戏中而休眠）")
        let winQueueErr = classify("云游戏排队异常 确定")
        let passWinQueueErr = winQueueErr == .queueAborted
        ok = ok && passWinQueueErr
        print("  \(passWinQueueErr ? "✅" : "❌") Windows 文案「云游戏排队异常」→ \(winQueueErr)（期望 Queue aborted）")
        let passMacLogin = loginPageSignal(in: "点击进入游戏 切换账号 适龄提示 16+")
        let passInGame = !loginPageSignal(in: "云·绝区零 游戏内 任务完成 获得奖励 退出副本")
        let passQueuePopup = !loginPageSignal(in: "免费时长队列 前方2025人在排 约等122分钟 排队中 退出排队")
        ok = ok && passMacLogin && passInGame && passQueuePopup
        print("  \(passMacLogin ? "✅" : "❌") macOS 登录页 → 登录页信号=真")
        print("  \(passInGame ? "✅" : "❌") 游戏内画面 → 登录页信号=假")
        print("  \(passQueuePopup ? "✅" : "❌") 排队弹窗 → 登录页信号=假")

        print("  —— 日志脱敏（账号 ID 不落盘）——")
        let masked1 = maskSensitive("通行证ID：423233042 全端支持")
        let pass1 = masked1.contains("***") && !masked1.contains("423233042")
        ok = ok && pass1
        print("  \(pass1 ? "✅" : "❌") 通行证 ID → \(masked1)")
        let masked2 = maskSensitive("纯数字 1234567890123 结尾")
        let pass2 = !masked2.contains("1234567890123")
        ok = ok && pass2
        print("  \(pass2 ? "✅" : "❌") 长数字 → \(masked2)")

        print("  —— 几何人数提取（与 OCR 读取顺序无关）——")
        func mk(_ text: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> OCRItem {
            OCRItem(text: text, box: CGRect(x: x, y: y, width: w, height: h))   // 原点左下
        }
        let row: CGFloat = 0.42, rh: CGFloat = 0.016
        let geoCases: [(String, [OCRItem], Int?)] = [
            ("同行右侧数值（正常布局）", [
                mk("✦ 前方排队人数 ⓘ", 0.36, row, 0.2, rh),
                mk("预计等待时间 ⓘ >90分钟", 0.36, 0.47, 0.22, rh),
                mk("259位", 0.60, row, 0.06, rh),
            ], 259),
            ("同行右侧数值（逆序排列，模拟 OCR 乱序）", [
                mk("259位", 0.60, row, 0.06, rh),
                mk("预计等待时间 ⓘ >90分钟", 0.36, 0.47, 0.22, rh),
                mk("✦ 前方排队人数 ⓘ", 0.36, row, 0.2, rh),
            ], 259),
            ("图标噪声同行（ⓘ/① 不干扰）", [
                mk("✦ 前方排队人数 ⓘ", 0.36, row, 0.2, rh),
                mk("①", 0.56, row, 0.012, rh),
                mk("259位", 0.60, row, 0.06, rh),
            ], 259),
            ("标签数值连读", [
                mk("✦ 前方排队人数 ⓘ 259位", 0.36, row, 0.32, rh),
            ], 259),
            ("无数值 → 不编造", [
                mk("✦ 前方排队人数 ⓘ", 0.36, row, 0.2, rh),
                mk("预计等待时间 ⓘ >90分钟", 0.36, 0.47, 0.22, rh),
            ], nil),
            ("无标签 → nil", [
                mk("开始游戏", 0.4, 0.5, 0.1, rh),
                mk("259位", 0.6, 0.5, 0.06, rh),
            ], nil),
            // 2026-12 新版 UI：标题仍是「排队中」，人数行改成「前方2025人在排」，
            // 且邦邦点/畅玩卡行也写「0人在排」——必须读 2025 而不是 0。
            ("新版 UI「前方2025人在排」（付费行 0 人在排 作干扰）", [
                mk("｛免费时长队列", 0.323, 0.564, 0.086, 0.030),
                mk("前方2025人在排", 0.516, 0.585, 0.090, 0.021),
                mk("约等122分钟", 0.544, 0.560, 0.063, 0.021),
                mk("排队中", 0.645, 0.575, 0.032, 0.019),
                mk("0人在排", 0.562, 0.445, 0.044, 0.021),
                mk("• PC画质", 0.312, 0.444, 0.051, 0.021),
                mk("购买邦邦点", 0.635, 0.447, 0.054, 0.021),
            ], 2025),
            ("新版 UI·付费行只有干扰项时不冒充人数", [
                mk("使用邦邦点可更快排到！", 0.312, 0.476, 0.149, 0.034),
                mk("0人在排", 0.562, 0.445, 0.044, 0.021),
                mk("• PC画质", 0.312, 0.444, 0.051, 0.021),
            ], nil),
            ("多个弱候选不同值 → 不猜", [
                mk("120人在排", 0.5, 0.5, 0.06, 0.02),
                mk("35人在排", 0.5, 0.3, 0.06, 0.02),
            ], nil),
        ]
        for (name, items, want) in geoCases {
            let got = extractQueueCount(items: items)
            let pass = got == want
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 几何提取·\(name) → \(got.map { "前方 \($0) 位" } ?? "nil")")
        }

        print("  —— 预计等待时间解析（只作展示，读不到不影响人数）——")
        let etaCases: [(String, [OCRItem], String?)] = [
            ("新版「约等122分钟」", [mk("约等122分钟", 0.54, 0.56, 0.06, 0.02)], "122 分钟"),
            ("旧版「>90分钟」", [mk("预计等待时间 ⓘ >90分钟", 0.36, 0.47, 0.22, rh)], ">90 分钟"),
            ("小时 + 分钟", [mk("预计等待 1小时30分", 0.36, 0.47, 0.22, rh)], "1 小时 30 分"),
            ("排队弹窗的「约等122分钟」优先于背后启动器页的「免费时长 577分钟」", [
                mk("约等122分钟", 0.54, 0.56, 0.06, 0.02),
                mk("免费时长", 0.305, 0.092, 0.045, 0.021),
                mk("577分钟", 0.305, 0.061, 0.073, 0.023),
            ], "122 分钟"),
            ("读不到 → nil", [mk("排队中", 0.3, 0.6, 0.1, rh)], nil),
        ]
        for (name, items, want) in etaCases {
            let got = extractQueueETA(items: items)
            let pass = got == want
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 等待时间·\(name) → \(got ?? "nil")")
        }

        print("  —— 临近提醒判定（少于阈值只提醒一次）——")
        let nearCases: [(count: Int, threshold: Int, notified: Bool, enabled: Bool, want: Bool)] = [
            (4, 5, false, true, true),    // 4 < 5 → 提醒
            (5, 5, false, true, false),   // 等于阈值不提醒
            (0, 5, false, true, true),    // 0 位也提醒
            (4, 5, true, true, false),    // 已提醒过 → 不重复
            (4, 5, false, false, false),  // 关闭 → 不提醒
        ]
        for c in nearCases {
            let got = shouldNearAlert(count: c.count, threshold: c.threshold,
                                      alreadyNotified: c.notified, enabled: c.enabled)
            let pass = got == c.want
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 临近提醒·\(c.count) 位/阈值 \(c.threshold)"
                  + "\(c.notified ? "·已提醒" : "")\(c.enabled ? "" : "·已关闭") → \(got)")
        }

        print("  —— 临近提醒·连续两次确认（防 OCR 单帧误读）——")
        let hitCases: [(count: Int, threshold: Int, hits: Int, notified: Bool,
                        enabled: Bool, wantHits: Int, wantFire: Bool)] = [
            (4, 5, 0, false, true, 1, false),   // 第 1 次低值 → 只累计
            (4, 5, 1, false, true, 2, true),    // 连续第 2 次 → 触发
            (5, 5, 2, false, true, 0, false),   // 回到阈值 → 计数清零
            (4, 5, 1, true, true, 2, false),    // 已提醒过 → 不重复
            (4, 5, 1, false, false, 2, false),  // 已关闭 → 不提醒
            (3, 5, 1, false, true, 2, true),    // 3 位，连续第 2 次 → 触发
        ]
        for c in hitCases {
            let r = nearAlertUpdate(count: c.count, threshold: c.threshold, lowHits: c.hits,
                                    alreadyNotified: c.notified, enabled: c.enabled)
            let pass = r.hits == c.wantHits && r.fire == c.wantFire
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 连续确认·\(c.count) 位/已累计 \(c.hits) → 累计 \(r.hits)、触发 \(r.fire)")
        }

        print("  —— 排队页面消失判定（任意非排队画面）——")
        let qgNow = Date()
        let qgCases: [(Bool, Bool, ScreenState, Date?, Bool, Bool)] = [
            (true, false, .queueing, nil, false, false),                       // 还在排队
            (true, false, .game, nil, true, false),                            // 第一次消失 → 等 2 秒
            (true, false, .launcherHome, qgNow.addingTimeInterval(-2), false, true), // 复检仍消失 → 弹
            (true, false, .unreadable, qgNow.addingTimeInterval(-2), false, false),  // 黑屏只 2 秒不够：防 OCR 单帧瞬断
            (true, false, .unreadable, qgNow.addingTimeInterval(-5), false, true),   // 连续 4 秒读不到 → 弹
            (true, true, .game, nil, false, false),                            // 已提醒
            (false, false, .game, nil, false, false),                          // 没排过队
            (true, false, .queueAborted, nil, false, false),                   // 中止弹窗走专门分支，不走「界面已变化」
        ]
        for c in qgCases {
            let r = queueGoneDecision(seenQueue: c.0, notified: c.1, state: c.2, since: c.3, now: qgNow)
            let pass = r.start == c.4 && r.fire == c.5
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 页面消失·\(c.2) → start=\(r.start) fire=\(r.fire)")
        }

        print("  —— 网络提示识别（避免误伤页脚）——")
        let netCases: [(String, Bool)] = [
            ("网络异常，正在重新连接…", true),
            ("连接已断开，请检查网络", true),
            ("排队失败：云服务器资源不足", true),
            ("网络不佳，请切换网络后重试", true),
            ("与服务器断开连接，请重新登录", true),
            ("网络文化经营许可证 沪网文〔2024〕", false),
            ("点击进入游戏 适龄提示", false),
        ]
        for c in netCases {
            let got = networkPrompt(in: c.0) != nil
            let pass = got == c.1
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 网络提示·\(c.0.prefix(14)) → \(got ? "命中" : "不命中")")
        }

        print("  —— 排队界面消失后发哪种「进入游戏」提醒 ——")
        let qaCases: [(Bool, String?, QueueGoneAlertKind)] = [
            (true, nil, .loginScreen),                         // 读到登录页强特征
            (false, "网络异常", .networkPrompt("网络异常")),      // 排队结束但弹出网络提示 → 照样提醒进入游戏
            (false, nil, .changed),                            // 启动器 / 加载 / 黑屏 → 提示正在进入游戏
        ]
        for c in qaCases {
            let got = queueGoneAlertKind(strongGame: c.0, networkHit: c.1)
            let pass = got == c.2
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 排队结束提醒·登录特征=\(c.0) 网络提示=\(c.1 ?? "无") → \(got)")
        }

        print("  —— 排队后观察期（防瞬时启动器页漏报）——")
        let now = Date()
        let pqCases: [(Bool, Bool, Date?, Bool, Bool, Bool)] = [
            (true, false, nil, true, true, false),                    // 刚消失 → 建观察期
            (true, false, now.addingTimeInterval(60), true, false, false), // 期内 → 继续等
            (true, false, now.addingTimeInterval(-1), false, false, true), // 超时 → 放弃
            (false, false, nil, false, false, false),                 // 本来就没排队
            (true, true, nil, false, false, false),                   // 已提醒过
        ]
        for c in pqCases {
            let r = postQueueAction(seenQueue: c.0, notified: c.1, deadline: c.2, now: now)
            let pass = r.keepQueue == c.3 && r.needsDeadline == c.4 && r.expired == c.5
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 观察期·seened=\(c.0) deadline=\(c.2 == nil ? "nil" : "有") → keep=\(r.keepQueue) set=\(r.needsDeadline) expired=\(r.expired)")
        }

        print("  —— 人数少时自动加速（阈值/间隔可设置）——")
        let accelCases: [(base: Int, threshold: Int, fast: Int, count: Int?, enabled: Bool, want: Int)] = [
            (180, 10, 30, 9, true, 30),    // 少于 10 位 → 30 秒
            (180, 10, 30, 10, true, 180),  // 等于阈值不加速
            (180, 10, 30, 9, false, 180),  // 关闭 → 不加速
            (180, 10, 30, nil, true, 180), // 人数未知 → 不加速
            (20, 10, 30, 3, true, 20),     // 基础间隔本来更快 → 不拖慢
        ]
        for c in accelCases {
            let got = acceleratedInterval(base: c.base, fastThreshold: c.threshold,
                                          fastInterval: c.fast, enabled: c.enabled, count: c.count)
            let pass = got == c.want
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 加速·基准 \(c.base)s / 少于 \(c.threshold) 位 → \(got)s"
                  + (c.enabled ? "" : "（已关闭）") + (c.count == nil ? "（人数未知）" : ""))
        }

        print("  —— 后台守护决策（排队中：被挂起立刻提醒、不看窗口可见性；离开桌面满 20 秒轻提示一次，各只一次）——")
        let gdCases: [(name: String, queueing: Bool, enabled: Bool, visible: Bool, suspended: Bool,
                       hidden: TimeInterval, invisibleNotified: Bool, suspendedNotified: Bool, want: GuardEvent)] = [
            ("窗口在当前桌面且在运行 → 不提醒", true, true, true, false, 300, false, false, .none),
            ("没在排队（启动器主页）→ 不提醒", false, true, false, false, 300, false, false, .none),
            ("守护已关闭 → 不提醒", true, false, false, false, 300, false, false, .none),
            ("刚离开桌面 5 秒 → 先不打扰", true, true, false, false, 5, false, false, .none),
            ("离开桌面满 20 秒 → 轻提示一次", true, true, false, false, 20, false, false, .invisible),
            ("已轻提示过 → 不重复", true, true, false, false, 40, true, false, .none),
            ("已被系统挂起 → 立刻提醒", true, true, false, true, 12, false, false, .suspended),
            ("被挂起时不受 20 秒门槛限制", true, true, false, true, 0, false, false, .suspended),
            ("窗口仍在屏却被挂起（盖住 / 其他原因）→ 同样立刻提醒", true, true, true, true, 0, false, false, .suspended),
            ("挂起已提醒过 → 不重复", true, true, false, true, 60, true, true, .none),
        ]
        for c in gdCases {
            let got = guardDecision(queueing: c.queueing, enabled: c.enabled, visible: c.visible,
                                    suspended: c.suspended, hiddenSeconds: c.hidden,
                                    invisibleNotified: c.invisibleNotified,
                                    suspendedNotified: c.suspendedNotified)
            let pass = got == c.want
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 守护·\(c.name) → \(got)")
        }

        // 「只响一次」：按真实轮询序列验证 GuardEpisode（每 2 秒一轮）
        let t0 = ContinuousClock.now
        func at(_ sec: Double) -> ContinuousClock.Instant { t0.advanced(by: .milliseconds(Int(sec * 1000))) }
        func count(_ target: GuardEvent, in events: [GuardEvent]) -> Int { events.filter { $0 == target }.count }
        do {
            // 1) 离开桌面 10 分钟、始终没被挂起：只在 20 秒那一轮静音提示 1 次
            var ep = GuardEpisode()
            let ev = stride(from: 0.0, through: 600, by: 2).map { ep.poll(visible: false, suspended: false, now: at($0)) }
            let pass = count(.invisible, in: ev) == 1 && count(.suspended, in: ev) == 0 && ev[10] == .invisible
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 只响一次·离开桌面 10 分钟 → 静音提示 \(count(.invisible, in: ev)) 次（应为 1，且在第 20 秒）")
        }
        do {
            // 2) 被挂起并持续 2 小时：报警恰好 1 次
            var ep = GuardEpisode()
            let ev = (0..<3600).map { ep.poll(visible: false, suspended: true, now: at(Double($0) * 2)) }
            let pass = count(.suspended, in: ev) == 1 && ev[0] == .suspended && count(.invisible, in: ev) == 0
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 只响一次·持续挂起 2 小时 → 报警 \(count(.suspended, in: ev)) 次（应为 1）")
        }
        do {
            // 3) 挂起 → 被系统短暂唤醒又挂起，来回 5 次，窗口始终没回来：总共只报 1 次
            var ep = GuardEpisode()
            var ev: [GuardEvent] = [], clock = 0.0
            for _ in 0..<5 {
                ev.append(ep.poll(visible: false, suspended: true, now: at(clock))); clock += 2
                for _ in 0..<5 { ev.append(ep.poll(visible: false, suspended: false, now: at(clock))); clock += 2 }   // 醒着 10 秒
                ev.append(ep.poll(visible: false, suspended: true, now: at(clock))); clock += 2
            }
            let pass = count(.suspended, in: ev) == 1
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 只响一次·挂起后醒来又挂起来回 5 次 → 报警 \(count(.suspended, in: ev)) 次（应为 1）")
        }
        do {
            // 4) 回到桌面并恢复运行 → 清零；再离开又被挂起 → 再报 1 次（新的一段，应该提醒）
            var ep = GuardEpisode()
            var ev: [GuardEvent] = []
            ev.append(ep.poll(visible: false, suspended: true, now: at(0)))
            ev.append(ep.poll(visible: true, suspended: false, now: at(2)))     // 回来了
            ev.append(ep.poll(visible: true, suspended: false, now: at(4)))
            ev.append(ep.poll(visible: false, suspended: true, now: at(6)))     // 又走了
            ev.append(ep.poll(visible: false, suspended: true, now: at(8)))
            let pass = ev[0] == .suspended && ev[1] == .none && ev[2] == .none && ev[3] == .suspended && ev[4] == .none
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 只响一次·回来后再出事 → \(ev.map { "\($0)" }.joined(separator: "/"))（应为 suspended/none/none/suspended/none）")
        }
        do {
            // 5) 窗口刚切回来但进程还没恢复（仍挂起）→ 不算清零，不会多响；真正恢复后才清零
            var ep = GuardEpisode()
            var ev: [GuardEvent] = []
            ev.append(ep.poll(visible: false, suspended: true, now: at(0)))
            ev.append(ep.poll(visible: true, suspended: true, now: at(2)))
            ev.append(ep.poll(visible: false, suspended: true, now: at(4)))     // 抖了一下又不可见
            ev.append(ep.poll(visible: true, suspended: false, now: at(6)))     // 真正恢复
            ev.append(ep.poll(visible: false, suspended: true, now: at(8)))
            let pass = ev[0] == .suspended && ev[1] == .none && ev[2] == .none && ev[3] == .none && ev[4] == .suspended
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 只响一次·刚回来还没恢复时不算清零 → \(ev.map { "\($0)" }.joined(separator: "/"))（应为 suspended/none/none/none/suspended）")
        }

        print("\n[4/7] OCR 通路（真实排队截图）")
        let imgPath = opts.testImage ?? SelfTest.defaultTestImage()
        if let path = imgPath, let img = loadCGImage(path) {
            let ocr = try? recognizeText(img)
            let text = ocr?.text ?? ""
            let state = classify(text)
            let count = state == .queueing ? extractQueueCount(items: ocr?.observations ?? []) : nil
            let eta = state == .queueing ? extractQueueETA(items: ocr?.observations ?? []) : nil
            print("  图片: \(path)")
            print("  完整识别文本:")
            for line in text.split(separator: "\n") { print("    | \(line)") }
            if case .queueing = state {
                print("  ✅ 正确识别为排队中 → \(state)\(queueSummary(count: count, eta: eta))")
            } else {
                print("  ❌ 未识别为排队中（得到: \(state)）")
                ok = false
            }
        } else {
            print("  ⚠️ 找不到测试图（跳过；可用 --test-image 指定路径）")
        }

        print("\n[5/7] 目标窗口定位")
        if let w = findGameWindow(filter: opts.windowFilter) {
            print("  ✅ 命中: 「\(w.title)」 owner=\(w.owner) id=\(w.id) 在屏=\(w.isOnScreen) frame=\(Int(w.bounds.width))×\(Int(w.bounds.height))")
            let suspend = taskSuspendCount(pid: w.pid)
            let live = (suspend ?? 0) == 0
            let passLive = live || !w.isOnScreen   // 可见却被挂起才算异常
            ok = ok && passLive
            print("  \(passLive ? "✅" : "❌") 后台守护：窗口在当前桌面=\(w.isOnScreen) · 进程挂起计数=\(suspend.map(String.init) ?? "读不到")\(live ? "" : "（已被 macOS 挂起：窗口不在当前桌面，约 1 分钟内排队会中止）")")
        } else {
            print("  ⚠️ 未找到匹配「\(opts.windowFilter)」的窗口（游戏没开就正常）。可见窗口: \(windowCandidatesSummary())")
        }
        // 按编号查「是否在当前桌面」（后台守护每 2 秒用一次）：拿系统里真实窗口与系统的在屏列表交叉验证。
        // 曾经这里恒为 true（按编号查询返回的是别的窗口），导致 20 秒预警永远不触发——端到端实测才发现。
        let onTruth = Set(((CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? [])
            .compactMap { $0[kCGWindowNumber as String] as? Int })
        var wiOn = 0, wiOff = 0, wiBad = 0
        for item in layer0Windows().prefix(80) {
            guard let n = item[kCGWindowNumber as String] as? Int, n != 0 else { continue }
            let truth = onTruth.contains(n)
            if truth { wiOn += 1 } else { wiOff += 1 }
            if windowIsOnScreen(CGWindowID(n)) != truth { wiBad += 1 }
        }
        let passWI = wiBad == 0 && wiOn + wiOff > 0
        ok = ok && passWI
        print("  \(passWI ? "✅" : "❌") 后台守护：按编号查「是否在当前桌面」与系统在屏列表一致（在屏 \(wiOn) 个 / 不在屏 \(wiOff) 个 / 不符 \(wiBad) 个）")

        print("\n[6/7] 系统通知通道")
        if AppNotifications.isAvailable {
            let notifyStatus = notificationStatusSync()
            switch notifyStatus {
            case .authorized, .provisional:
                print("  ✅ 应用通知权限：\(AppNotifications.describe(notifyStatus))（横幅可用）")
            case .denied:
                print("  ⚠️ 应用通知权限：已拒绝 → 横幅不可用；应用会自动改用弹窗提醒")
                print("     系统设置 › 通知 ›「云绝区零排队监控」→ 允许通知")
            case .notDetermined:
                print("  ➖ 应用通知权限：尚未询问（GUI 启动时会请求一次）")
            default:
                print("  ⚠️ 应用通知权限：\(AppNotifications.describe(notifyStatus))")
            }
        } else {
            // 不在 .app 包内时访问通知中心会崩溃（macOS 27），自检不能因此跑不完
            print("  ➖ 跳过：当前是裸二进制（不在 .app 包内），通知通道只在应用内可用")
            print("     部署后请用应用菜单里的「测试提醒」验证（或 --ui-test）")
        }
        if opts.testNotify {
            let sent = sendNotification(title: "云绝区零监控 · 自检", message: "看到这条通知说明通知通道正常 ✅")
            print(sent ? "  ✅ 测试通知已发送（注意屏幕右上角）" : "  ❌ 发送失败")
            ok = ok && sent
        } else {
            print("  ➖ 跳过发送测试通知（加 --test-notify）")
        }

        print("\n[7/7] 设置与联动")
        let nameCases: [(String, String?, String, Bool)] = [
            ("云·绝区零", "com.mihoyo.cloudzzz", "云·绝区零", true),
            ("云·绝区零 2.0", "com.miHoYo.cloudgames.Nap", "CloudGame", true),   // 版本后缀
            ("CloudGame", "com.miHoYo.cloudgames.Nap", "CloudGame", true),        // 显示名变了
            ("Zenless Zone Zero Cloud", "com.miHoYo.cloudgames.ZZZ", "CloudGame", true), // 英文名
            ("云绝区零排队监控", appBundleID, "zzz-monitor", false),
            ("Google Chrome", "com.google.Chrome", "Google Chrome", false),
            ("绝区零", "com.miHoYo.ZZZ", "绝区零", false),                        // 原生端不算
            ("原神", "com.miHoYo.GenshinImpact", "Genshin Impact", false),        // 不误伤其他米游
            ("CloudGame", "com.example.CloudGame", "CloudGame", false),           // 同名但非米哈游
        ]
        for (name, bid, exec, want) in nameCases {
            let got = isGameAppName(name, bundleID: bid, executableName: exec)
            let pass = got == want
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 联动匹配「\(name)」 → \(got)")
        }
        print("  —— 游戏绑定匹配（客户端改名 / 升级 / 移动位置仍对得上）——")
        let bindCases: [(String?, String?, Bool)] = [
            ("com.miHoYo.cloudgames.Nap", "/Applications/云·绝区零.app", true),          // 完全一致
            ("com.miHoYo.cloudgames.Nap", "/Users/me/Applications/云·绝区零.app", true),  // 移动了位置（包名一致）
            ("com.miHoYo.cloudgames.Nap.v2", "/Applications/云·绝区零.app", true),        // 客户端更新换了包名（路径一致）
            ("com.google.Chrome", "/Applications/Google Chrome.app", false),              // 其他应用
        ]
        for c in bindCases {
            let got = appMatchesBinding(name: "", bundleID: c.0, bundlePath: c.1, boundName: "云·绝区零",
                                        boundBundleID: "com.miHoYo.cloudgames.Nap",
                                        boundPath: "/Applications/云·绝区零.app")
            let pass = got == c.2
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 绑定匹配·\(c.0 ?? "nil") @ \(c.1 ?? "nil") → \(got)")
        }
        print("  —— 看门狗跟随（游戏开→启动 / 游戏退→关闭；漏通知也能自愈）——")
        let wdCases: [(Bool, Bool, Bool, WatchdogAction)] = [
            (true, false, false, .launch),   // 游戏开、监控没开 → 拉起
            (true, true, false, .none),      // 都在 → 不动
            (true, true, true, .none),
            (false, true, true, .quit),      // 游戏退、监控还在且跟随过 → 关闭
            (false, true, false, .none),     // 用户手动打开、没跟随过 → 不能关
            (false, false, true, .none),
        ]
        for c in wdCases {
            let got = watchdogAction(gameRunning: c.0, monitorAlive: c.1, followed: c.2)
            let pass = got == c.3
            ok = ok && pass
            print("  \(pass ? "✅" : "❌") 看门狗·游戏=\(c.0) 监控=\(c.1) 跟随=\(c.2) → \(got)")
        }
        let pidOut = parsePIDs("1234\n\n  5678 \nbad\n2\n")
        let passPIDs = pidOut == [1234, 5678]
        ok = ok && passPIDs
        print("  \(passPIDs ? "✅" : "❌") pgrep 输出解析 → \(pidOut)")
        let sb = Settings.shared
        if sb.hasBinding {
            print("  ✅ 游戏绑定：\(sb.boundGameName)（\(sb.boundGameBundleID)）@ \(sb.boundGamePath)")
        } else {
            print("  ➖ 游戏绑定：尚未绑定（首次打开应用会弹出「绑定游戏」引导）")
        }
        print("  \(GameFollow.isInstalled ? "✅" : "➖") 看门狗 LaunchAgent: \(GameFollow.isInstalled ? "已安装" : "未安装（设置中可开启跟随游戏）")")
        print("  当前设置: 间隔 \(Settings.shared.intervalEffective) 秒 · 提醒方式 \(Settings.shared.notifyStyle.description) · 提示音 \(Settings.shared.soundOn ? "开" : "关")")
        print("  临近提醒: \(Settings.shared.nearAlertEnabled ? "开（少于 \(Settings.shared.nearAlertCount) 位时提醒）" : "关")")
        print("  电源策略: \(Settings.shared.keepAwake ? "监控期间防止空闲休眠" : "允许空闲休眠")")
        print("  加速识别: \(Settings.shared.fastEnabled ? "开（少于 \(Settings.shared.fastThreshold) 位时每 \(Settings.shared.fastInterval) 秒）" : "关")")
        print("  后台守护: \(Settings.shared.guardEnabled ? "开（排队时游戏在后台 / 被系统挂起会立即预警）" : "关")")

        print("\n自检结果: \(ok ? "通过 ✅" : "存在问题 ❌")")
        exit(ok ? 0 : 2)
    }
}

func loadCGImage(_ path: String) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

// MARK: - 入口

struct Options {
    var interval: TimeInterval = 60
    var windowFilter = "绝区零"
    var testImage: String? = nil
    var selfTest = false
    var testNotify = false
    var once = false
    var watchdog = false
    var intervalSet = false
    var captureImage: String? = nil
    var diagNotify = false
    var askNotify = false
    var uiSnapshot: String? = nil
    var uiTest = false
    var simulateCount: Int? = nil   // 仅调试：伪造排队人数，用于验证临近提醒/加速（仅 CLI 生效）
    var ocrDump: String? = nil      // 仅调试：对指定图片打印逐条 OCR + 解析结果（UI 改版排查）
    var bindTest = false            // 仅调试：列出正在运行的应用并对云·绝区零跑一遍绑定检测
    var bindSave = false            // 仅调试：配合 --bind-test，检测通过后写入绑定

    static func parse(_ args: [String]) -> Options {
        var o = Options()
        var i = 1
        while i < args.count {
            switch args[i] {
            case "-i", "--interval": i += 1; if i < args.count, let v = Double(args[i]) { o.interval = max(5, v); o.intervalSet = true }
            case "-w", "--window":   i += 1; if i < args.count { o.windowFilter = args[i] }
            case "--test-image":     i += 1; if i < args.count { o.testImage = args[i] }
            case "--capture-image":  i += 1; if i < args.count { o.captureImage = args[i] }
            case "--ui-snapshot":    i += 1; if i < args.count { o.uiSnapshot = args[i] }
            case "--simulate-count": i += 1; if i < args.count, let v = Int(args[i]) { o.simulateCount = v }
            case "--ocr-dump":       i += 1; if i < args.count { o.ocrDump = args[i] }
            case "--bind-test":      o.bindTest = true
            case "--bind-save":      o.bindSave = true
            case "--diag-notify": o.diagNotify = true
            case "--ask":         o.askNotify = true
            case "--ui-test":     o.uiTest = true
            case "--self-test":  o.selfTest = true
            case "--test-notify": o.testNotify = true
            case "--once":       o.once = true
            case "--watchdog":   o.watchdog = true
            case "-h", "--help": printHelp(); exit(0)
            default: print("未知参数: \(args[i])（--help 查看用法）"); exit(64)
            }
            i += 1
        }
        return o
    }
}

func printHelp() {
    if L10n.isEN {
        print("""
        ZZZ Queue Monitor — background queue detection with desktop alerts

        Run without arguments = menu-bar app: status icon / settings (delivery, sound, interval, follow) / check now / test alert
        Log: ~/Library/Logs/云绝区零排队监控.log

        Usage: zzz-monitor [options]
          -i, --interval <sec>   polling interval (default: from settings)
          -w, --window <keyword> window title/process keyword (default: 绝区零)
          --once                 run one check and exit
          --self-test            run the self-test
          --test-image <path>    OCR + classify a specific image (with --self-test)
          --capture-image <path> capture through the monitoring path (debug)
          --test-notify          send a test alert with --self-test
          --diag-notify [--ask]  show notification authorization (--ask requests it)
          --ui-test              fire one real alert without touching the running instance
          --bind-test [--bind-save]
                                 debug: list running apps and run the Bind game check on ZZZ Cloud
          --simulate-count N     debug: fake the queue count (CLI + --once)
          --ui-snapshot <dir>    render the UI off-screen to PNG
          --watchdog             watchdog mode (internal)
          -h, --help             help
        """)
        return
    }
    print("""
    云·绝区零 排队监控 —— 后台识别排队状态，进入游戏时系统提醒

    直接运行（无参数）= 菜单栏应用：状态图标 / 设置（提醒方式·提示音·间隔·跟随游戏）/ 立即检查 / 测试提醒
    日志文件：~/Library/Logs/云绝区零排队监控.log

    用法: zzz-monitor [选项]
      -i, --interval <秒>    轮询间隔（默认取设置值 60）
      -w, --window <关键字>  窗口标题/进程名匹配关键字（默认 绝区零）
      --once                 检查一次后退出（无界面）
      --self-test            运行自检（无界面）
      --test-image <路径>    对指定图片执行 OCR+分类（配合 --self-test）
      --ocr-dump <路径>      打印该图片的逐条 OCR（含包围盒）与人数/等待解析（UI 改版排查）
      --capture-image <路径> 用监控同款截图路径保存一张窗口截图（调试用）
      --test-notify          自检时发送一条测试提醒
      --diag-notify [--ask]  打印通知授权状态（--ask 会请求一次授权）
      --ui-test              独立弹一次真实提醒（不影响正在运行的监控）
      --bind-test [--bind-save]
                             仅调试：列出正在运行的应用，并对云·绝区零跑一遍绑定检测（加 --bind-save 写入绑定）
      --simulate-count N     仅调试：伪造排队人数（CLI + --once，用于验证临近提醒）
      --ui-snapshot <目录>   把设置/主界面/弹窗离屏渲染成 PNG（检查布局，不弹窗）
      --watchdog             看门狗模式（LaunchAgent 内部使用，勿手动运行）
      -h, --help             帮助
    """)
}

@main
struct App {
    static func main() async {
        let opts = Options.parse(CommandLine.arguments)
        if opts.intervalSet { Settings.shared.sessionInterval = Int(opts.interval) }
        if opts.bindTest {
            await runBindTest(save: opts.bindSave)
            return
        }
        if opts.diagNotify {
            runNotifyDiag(ask: opts.askNotify)
            return
        }
        if opts.uiTest {
            await runUITest()
            return
        }
        if let dir = opts.uiSnapshot {
            await runUISnapshot(to: dir)
            return
        }
        if let path = opts.ocrDump {
            // UI 改版排查：对任意截图打印逐条 OCR（含包围盒）与解析结论
            guard let img = loadCGImage(path) else { print("❌ 读不到图片: \(path)"); exit(2) }
            guard let ocr = try? recognizeText(img) else { print("❌ OCR 失败"); exit(3) }
            print("图片: \(path)  \(img.width)×\(img.height)")
            print("分类: \(classify(ocr.text))")
            print("人数: \(extractQueueCount(items: ocr.observations).map(String.init) ?? "nil")")
            print("预计: \(extractQueueETA(items: ocr.observations) ?? "nil")")
            print("—— 逐条 OCR（x/y/w/h 归一化，原点左下）——")
            for (i, it) in ocr.observations.enumerated() {
                print(String(format: "%2d x=%.3f y=%.3f w=%.3f h=%.3f | %@",
                             i, it.box.minX, it.box.minY, it.box.width, it.box.height,
                             maskSensitive(it.text)))
            }
            print("—— 完整文本 ——")
            for line in ocr.text.split(separator: "\n") { print("  | \(line)") }
            return
        }
        if let path = opts.captureImage {
            // 调试：用与监控完全相同的截图路径存一张窗口截图
            guard CGPreflightScreenCaptureAccess() else { log("❌ 需要屏幕录制权限"); exit(2) }
            guard let win = findGameWindow(filter: opts.windowFilter) else {
                log("未找到窗口：\(windowCandidatesSummary())"); exit(3)
            }
            guard let img = try? await captureWindowCore(win) else { log("截图失败"); exit(4) }
            let rep = NSBitmapImageRep(cgImage: img)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path))
                log("已保存窗口截图 → \(path)（\(img.width)×\(img.height)）")
            }
            if let ocr = try? recognizeText(img) {
                let state = classify(ocr.text)
                let count = state == .queueing ? extractQueueCount(items: ocr.observations) : nil
                log("识别结果: \(state)\(count.map { "（前方 \($0) 位）" } ?? "")")
                log("完整 OCR 文本:\n\(ocr.text)")
            }
            return
        }
        if opts.watchdog {
            runWatchdog()   // 常驻，不返回
        }
        if opts.selfTest || opts.once {
            if opts.selfTest { await SelfTest.run(opts: opts) }
            await Monitor(opts: opts).run()
            return
        }
        await GUIApp.run(opts: opts)
    }
}
