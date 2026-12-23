<div align="center">

<img src="docs/icon.png" alt="云·绝区零 排队监控" width="150" />

# 云·绝区零 排队监控

**简体中文** · [English](README.en.md)

一个 macOS 菜单栏小工具：后台盯着《云·绝区零》的排队窗口，**快到号时、进入游戏时、排队被系统打断时提醒你**——全程不把游戏窗口带到前台。

[![Release](https://img.shields.io/github/v/release/2792178208-blip/zzz-queue-monitor?label=release&color=2f7d57)](https://github.com/2792178208-blip/zzz-queue-monitor/releases)
[![Downloads](https://img.shields.io/github/downloads/2792178208-blip/zzz-queue-monitor/total?color=4a9f76)](https://github.com/2792178208-blip/zzz-queue-monitor/releases)
[![Stars](https://img.shields.io/github/stars/2792178208-blip/zzz-queue-monitor?color=d6a24a)](https://github.com/2792178208-blip/zzz-queue-monitor/stargazers)
[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-black)](https://www.apple.com/macos/)
[![Language](https://img.shields.io/badge/language-Swift-orange)](https://swift.org/)
[![License](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

[下载最新版](https://github.com/2792178208-blip/zzz-queue-monitor/releases/latest) · [功能特性](#-功能特性) · [安装](#-安装) · [排队时窗口放哪](#-排队时窗口放哪重要) · [常见问题](#-常见问题) · [工作原理](#-工作原理)

</div>

> **非官方工具，与米哈游无关。**《绝区零》《云·绝区零》相关商标与内容归米哈游所有。
> 本工具只做「观察 + 提醒」：不绕过排队、不修改游戏、不自动操作、不读取账号。

![云·绝区零 排队界面（2026-12 新版）](docs/new-ui-2026-12.jpg)

## 💡 它解决什么问题

高峰期《云·绝区零》排队动辄一两个小时。你可以切去干别的，但总得时不时回来看一眼排到没有——切早了浪费时间，切晚了可能错过。

这个工具的做法很克制：**每隔一段时间在后台截一次游戏窗口，用系统 OCR 读出「前方排队人数」**，在快排到、真正进入游戏、以及排队被 macOS 打断时叫你。不抢焦点、不激活窗口、不碰游戏进程；截图只在内存里做识别，不落盘、不上传。

## ✨ 功能特性

- 🖥️ **后台识别，零打扰**：ScreenCaptureKit 按窗口截图（窗口被其他窗口完全遮挡也能抓），全程不激活窗口。截图只在内存中交给系统 Vision OCR，**不落盘、不上传、无任何网络请求**。
- 🔍 **排队人数识别（语义 + 几何双层，UI 改版不慌）**：
  1. 按语义正则读「前方排队人数 341 位」「前方 2025 人在排」「排队人数：N」等写法；
  2. 邦邦点 / 畅玩卡那几行也会写「0 人在排」，按「同一行的付费关键词」整体降权，不会把真人数读成 0；
  3. 标签和数字被 OCR 拆成两条时，用包围盒几何兜底（同一行 + 标签右侧）；
  4. 顺手读出「约等 122 分钟」这类等待时间，状态栏显示「排队中（前方 1746 位 · 预计 96 分钟）」。
  - 读不到就不显示，只往日志写一条原始 OCR 便于排查，**绝不编造**；同分不同值也不猜。
- 🎉 **排到提醒**：连续确认「排队弹窗消失 + 画面是持续变化的视频流」后才提醒；登录页出现「点击进入游戏 / 点击登录 / 切换账号」等特征时同样确认，静止的登录页不会漏。
- 🔔 **临近提醒**：前方人数少于设定值（默认 5，可 1–99 调节、可关闭）时额外提醒一次，同一次排队只提醒一次；连续两次低值确认，防 OCR 误读。
- ⚡ **自动加速**：人数少于设定值（默认 10）时自动把识别间隔压到设定值（默认 30 秒），阈值和间隔都可调，且绝不会比基础间隔更慢。
- 🛡️ **后台守护（v1.2 新增）**：云·绝区零是 iOS 应用，窗口离开当前桌面（最小化 / 别的桌面 / 别的应用原生全屏）约 1 分钟后会被 macOS 挂起、排队中止。排队期间窗口离开当前桌面满 20 秒先发一条**静音**预警；进程一被挂起**立刻按你的提醒方式响一次**——同一次事故只响这一次，被系统短暂唤醒又挂起也不重复；回到桌面恢复后弹窗自动收起；还能认出「游戏启动失败 / 排队已中止」弹窗（10 分钟内已为这次事故响过铃则只静音提醒）。只能预警，**阻止不了**系统挂起。
- 🚀 **跟随云·绝区零**：LaunchAgent 看门狗，游戏打开 → 监控自动启动，游戏退出 → 监控同步关闭，随登录自启，几乎零开销。
- 🌙 **防止空闲休眠**：默认开——监控期间 Mac 不会因空闲自动睡眠（合盖仍会睡），整夜排队也能持续识别；可关闭。
- 🧭 **主界面仪表盘**：大状态卡（状态 + 排队人数 + 最近检查时间）、滚动实时日志，以及「立即检查 / 测试提醒 / 设置… / 打开日志文件」快捷操作。
- 🌏 **中英双语界面**：跟随系统语言，也可在设置里切换（English UI included）。
- 🪶 **零第三方依赖**：只用系统框架（ScreenCaptureKit / Vision / AppKit / UserNotifications），单文件 Swift 源码。
- 🔁 **省电与自愈**：排队成功进入游戏后**停止一切截图与 OCR**（零开销）；单实例防重复启动；看门狗每 15 秒自检，监控意外退出自动拉起，遇到 LaunchServices 幽灵记录会绕过它直接启动。

## 📸 界面预览

| 主界面（仪表盘） | 置顶浮动弹窗 |
|---|---|
| ![主界面](docs/main.png) | ![弹窗](docs/alert.png) |

<details>
<summary>⚙️ 展开查看设置窗口（v1.2.2）</summary>

![设置窗口](docs/settings.png)

</details>

<details>
<summary>🔔 展开查看自绘横幅（系统通知不可用时的兜底）</summary>

![横幅](docs/banner.png)

</details>

## 📋 系统要求

- **macOS 14 Sonoma 或更高**（使用 `SCScreenshotManager`）
- Apple Silicon 或 Intel（源码可自行编译；Release 里的包为 arm64）
- 首次运行需授予**屏幕录制**权限；想用系统横幅还需允许**通知**

## 📦 安装

### 方式一：下载 DMG（推荐）

到 [Releases](https://github.com/2792178208-blip/zzz-queue-monitor/releases/latest) 下载 `ZZZQueueMonitor-v*.dmg`，打开后把「云绝区零排队监控」拖进「应用程序」。

> 应用使用本地自签名（未经过 Apple 公证）。首次打开若被 Gatekeeper 拦截，请右键 → **打开**，或到「系统设置 › 隐私与安全性」点「仍要打开」。

### 方式二：从源码构建

```zsh
xcode-select --install        # 如未安装命令行工具
git clone https://github.com/2792178208-blip/zzz-queue-monitor.git
cd zzz-queue-monitor
./make_app.sh                 # 产出 dist/云绝区零排队监控.app 和 .dmg
open "dist/云绝区零排队监控.app"
```

`make_app.sh` 会优先用钥匙串里名为 `ZZZMonitorLocalSign` 的证书签名，没有则退回 ad-hoc。

> **关于签名**：ad-hoc 签名的身份等于二进制哈希，每次重新构建都要重新授权屏幕录制；自签名证书能让授权跨版本保留。想长期使用，建议在「钥匙串访问 → 证书助理」自建一个代码签名证书，命名为 `ZZZMonitorLocalSign`。
>
> **关于 Bundle ID**：优先取 `BUNDLE_ID` 环境变量，其次读项目根目录的 `.bundleid` 文件，最后回退到 `io.github.zzzqueue.monitor`。换 Bundle ID 等于换应用身份，屏幕录制 / 通知需要重新授权。

## 🚀 首次运行

1. 启动后弹出主界面，并请求**通知**权限（可拒绝，之后可在设置里再开）。
2. 如果没给**屏幕录制**权限，应用会自动打开系统设置对应面板；勾选本应用后它会自动重启生效。
3. 打开《云·绝区零》后，看门狗会自动拉起监控（设置里可关「跟随云绝区零」）。

菜单栏图标随状态变化：⏳ 排队中 / 🎮 游戏中 / ❓ 未找到窗口 / 🔒 等待权限 / ⚠️ 异常。

## ⚙️ 设置详解

菜单栏图标 →「设置…」：

| 设置项 | 说明 |
|---|---|
| **提醒方式** | 横幅（系统通知，自动消失）/ 弹窗（置顶浮动窗口，点「知道了」或 Esc 关闭，跨桌面、全屏游戏上方可见）/ 横幅 + 弹窗。每种方式带示意图预览，点「试一试当前效果」用当前设置真实发一条 |
| **提示音** | 提醒时播放系统 Glass 音效（横幅与弹窗都跟随此开关） |
| **识别间隔** | 15–300 秒，默认 60 秒；拖动后点「应用更改」**立即生效**（打断当前等待，马上识别一轮），主界面第二行同步刷新 |
| **临近提醒** | 前方人数**少于**设定值（默认 5，可 1–99 调节、可关闭）时额外提醒一次，同一次排队只提醒一次；临近时由下方「加速识别」接管识别频率 |
| **加速识别** | 人数少于设定值（默认 10）时，改为每设定秒数（默认 30 秒）识别一次；阈值与间隔都可调，不会比基础间隔更慢 |
| **后台守护** | 默认开：离开当前桌面 20 秒静音预警 / 被挂起立刻响一次 / 同一次事故只响一次 / 识别「排队已中止」弹窗；关闭后不再轮询窗口与挂起状态 |
| **系统通知权限** | 显示当前授权状态，可「请求权限」或直达系统通知设置；被拒绝时自动降级为弹窗 / 自绘横幅，不会静默失败 |
| **跟随云绝区零** | 游戏打开 → 监控自动启动，退出 → 监控关闭（LaunchAgent 看门狗，随登录自启）；关掉即卸载 |
| **防止空闲休眠** | 默认开：监控期间 Mac 不会因空闲自动睡眠（合盖仍会睡）；关闭可省电 |
| **语言** | 自动（跟随系统）/ 中文 / English，切换后点「重启应用」生效 |

设置持久化在 `~/Library/Preferences/com.sunwenzhe.zzzqueue.plist`（随 Bundle ID 而定），GUI 与命令行共享。日志位于 `~/Library/Logs/云绝区零排队监控.log`（4MB 自动轮转）。

## 🪟 排队时窗口放哪（重要）

云·绝区零是 **iOS 应用**，由 macOS 的 RunningBoard 管理生命周期：窗口只要不在你正在看的那个桌面上，约 35~70 秒（实测 34.5 / 41.5 / 67 秒）后就会被系统**挂起**，云游戏心跳断开，服务器判「排队已中止」。后台进程阻止不了这件事（截图、持续低帧率采集、电源断言、辅助功能、事件投递、私有接口都试过，全部无效）。

- ✅ **放在你正在用的桌面上，被其他窗口完全盖住没关系**——识别照常，游戏也不会被挂起（实测：被完全遮挡半小时，全程活跃，排队正常前进）。想全屏看网课 / 视频，用「最大化窗口」而不是绿色按钮的原生全屏。
- ✅ 常切桌面：程序坞里右键游戏图标 → 选项 → 指定给 → **所有桌面**（系统自带功能，原理上窗口始终在当前桌面就不会进后台，本机尚未实测）。
- ❌ **最小化、放到别的桌面、放在别的应用的原生全屏后面**：会被挂起，排队中止。此时识别到的可能只是静帧。
- 🛡️ 开着「后台守护」时：离开当前桌面 20 秒先收到一条静音预警（这时还没被挂起，切回来就没事）；真被挂起会响铃一次——尽快点 Dock 上的游戏切回来，半分钟左右的短暂挂起排队通常还在。同一次事故只响这一次。
- 💤 让 Mac 睡眠（合盖、苹果菜单里的「睡眠」）会直接断网，排队必失败，这不在守护能管的范围内。

> 这其实是本工具最值得先读的一段：**监控只能帮你「知情 + 及时补救」，不能帮你保活。**

## 🔬 工作原理

```
找窗口（标题 / 进程名含「绝区零」）
  → ScreenCaptureKit 按窗口后台截图（可被完全遮挡，不激活窗口，跨轮复用 SCContentFilter）
  → Vision 中文 OCR（本机）
  → 关键词 + 结构分类：排队中 / 启动器主页 / 游戏画面 / 登录页 / 排队已中止 / 无可读文字
  → 状态机：
       排队中：记录人数（语义 + 几何双层）；到阈值发临近提醒；人数少时自动加速
       排队弹窗消失 + 画面持续变化：进入快速确认（连续 3 次，约 10 秒内）
       登录页特征（点击进入游戏 / 点击登录 / 切换账号）或连续动效帧 → 通知 → 休眠
       排队已中止弹窗：按提醒方式提醒一次 → 回到待命
       启动器主页：视为退出排队，重新待命
       后台守护（每 2 秒只读轮询）：窗口离开当前桌面 / 进程被挂起 → 预警 / 报警
```

- 确认阶段会把截图分辨率从 1920px 提到 **2560px**，便于读清登录页小字。
- 防误报：必须同时满足「无排队文字 + 画面持续变化（云游戏是视频流，主页是静态页面）」；识别异常不触发。
- 排队成功进入游戏后**停止一切截图与 OCR**（零开销），同一局里若再排队，点「立即检查」唤醒；重启游戏则看门狗拉起全新会话。
- 识别日志带每轮耗时：`截图 143ms · OCR 478ms`。实测 1920px 下截图 ~140ms + OCR ~450ms，每 60 秒一轮 → **占空比约 1%**；常驻内存 ~160MB，平均 CPU 0.0%。

## 🧰 命令行与调试

```zsh
./zzz-monitor --once                          # 单次识别并退出
./zzz-monitor --self-test                     # 自检（分类器 / 几何提取 / 后台守护决策 / OCR / 窗口 / 权限，共 92 项）
./zzz-monitor --capture-image /tmp/x.png      # 用监控同款路径截图并打印 OCR 全文
./zzz-monitor --ocr-dump /tmp/x.png           # 打印逐条 OCR（含包围盒）+ 人数 / 等待解析（UI 改版排查）
./zzz-monitor --diag-notify [--ask]           # 查看 / 请求通知授权
./zzz-monitor --ui-test                       # 独立弹一次提醒（不占用运行中的实例）
./zzz-monitor --ui-snapshot /tmp/ui           # 把界面离屏渲染成 PNG（检查布局，不弹窗）
./zzz-monitor --simulate-count 3 --once       # 伪造人数，验证临近提醒 / 加速（仅调试）
./zzz-monitor -i 30 -w 绝区零                 # 自定义识别间隔 / 窗口关键字
```

`--self-test` 会读取 `tests/queue_screen.png` 做真实截图回归（该图已脱敏）。测试实例可用环境变量 `ZZZ_LOG_FILE` / `ZZZ_NO_NOTIFY=1` / `ZZZ_INSTANCE_SUFFIX` 避免污染正式日志与通知。

## ❓ 常见问题

**没有收到测试通知 / 横幅不出现？**
先看「设置 › 系统通知权限」。系统通知挂在 Script Editor 名下，可在「系统设置 › 通知」里允许；被 macOS 拒绝时应用会自动改用弹窗 / 自绘横幅，不会漏报。也检查一下「专注模式」。

**双击没反应 / 启动台点了没反应？**
应用是单实例的：已在运行时再次打开只会把主界面叫出来。若确实没有进程却打不开，多是 LaunchServices 的幽灵记录——注销重登，或对应用执行 `lsregister -f` 重新注册。看门狗已内置兜底：巡检发现监控缺席，一次启动失败就绕过 LS 直接拉起。

**刚更新/重装完就识别失败？**
热替换二进制会让运行中实例的屏幕录制授权失效（日志表现为持续「截图失败 TCC」），更新后重启监控即可。看门狗每 15 秒自检，监控意外退出会自动拉起。

**手动打开弹出安全提示？**
应用使用自签名证书 `ZZZMonitorLocalSign`（登录钥匙串，10 年有效期）签名，屏幕录制授权**跨版本保留**。若经微信 / 网盘拷贝后弹提示，右键 →「打开」一次即可。

**游戏或系统更新后，跟随 / 识别会失效吗？**
看门狗不依赖固定路径：按「中文云名 / 云游戏包名（`com.miHoYo.cloudgames.*`）/ `CloudGame` 可执行文件 / 英文云名」多重识别，客户端改名或版本更新仍能匹配；窗口标题变成英文时按进程身份兜底。应用更新后屏幕录制 / 通知授权随稳定签名保留。

**游戏改版后认不出来了？**
先跑 `./zzz-monitor --ocr-dump 截图.png`（或 `--capture-image` 抓一张实时窗口），它会打印逐条 OCR（含包围盒）、分类结果、人数与等待时间，照着重调 `zzz_monitor.swift` 顶部的 `queueKeywords / queueCountPatterns / payRowKeywords` 即可。识别器本身是「语义 + 几何」双层：只要界面还留着「前方 / 人数 / N 人在排」这类写法，多数改版不用改代码。真读不到人数时，日志会留一条 `⚠️ 排队弹窗已识别，但没读到人数（UI 可能改版）→ 原始 OCR：…`。

**我在游戏里点了「退出排队」？**
程序会检测到回到主页并记日志，不会误报「进入游戏」。

**提示「云·绝区零 已被系统挂起」？**
立刻点 Dock 上的「云·绝区零」切回来，越快越可能保住排队；以后排队时把窗口留在当前桌面（被盖住没关系）。详见[排队时窗口放哪](#-排队时窗口放哪重要)。

**为什么监控时 Mac 不休眠？**
有意为之（避免休眠中断识别），可在设置里关闭「防止空闲休眠」。

## 🔒 隐私与安全

- 截图只存在于内存，OCR 完全本地，**没有任何网络请求**。
- 日志只写本机，不含截图；通行证 ID 等 9 位以上数字在写盘前自动打码。
- 不读取账号、不注入游戏、不修改游戏文件、不绕过排队。
- 仓库不含签名证书与任何个人凭据（`.bundleid` 等本机文件已被 `.gitignore` 排除）。

## ⚠️ 已知限制

- 仅支持 macOS 14+，不打算移植到 Windows / Linux。
- 依赖界面文案（已做语义 + 几何容错，彻底改版仍可能需更新 `queueCountPatterns`）。
- 排队时游戏窗口必须留在当前桌面上（可以被遮挡）。最小化、放到别的桌面、原生全屏应用都会让 macOS 挂起游戏、排队中止，监控只能预警、无法阻止；显示器休眠时也可能拿不到实时画面。
- 非官方工具，不保证与未来版本兼容。

## 🛠️ 开发与贡献

单文件源码 `zzz_monitor.swift`（约 3600 行），无第三方依赖：

```zsh
swiftc -O -swift-version 5 -parse-as-library zzz_monitor.swift -o zzz-monitor
./zzz-monitor --self-test
```

欢迎 Issue / PR。提交前请先跑一遍 `--self-test`；反馈识别问题时附上 `--ocr-dump` 输出（注意先脱敏）最有效。

## 🤖 关于 AI 开发

本项目在 AI 助手辅助下完成：需求梳理、代码实现、缺陷排查、文档撰写均有 AI 参与，关键逻辑经过实机验证与自检回归（如后台守护的四种提醒路径均端到端实测）。如果你在意这一点，请自行审阅源码后再使用。

## 🙏 参考与致谢

没有现成的 macOS 云游戏排队监控可抄，方案取自同类项目的标准组合：

- [beautiful-shot](https://github.com/alikimovich/beautiful-shot)：ScreenCaptureKit 截指定窗口不激活的参考；
- [macOCR](https://github.com/schappim/macOCR)：Vision `VNRecognizeTextRequest` 全离线 OCR 的参考；
- [Genshin-Cloud-Auto](https://github.com/nanosan0/Genshin-Cloud-Auto)：Windows 端「截屏检测排队画面 → 清队后推送」的思路参考；
- 系统框架：ScreenCaptureKit、Vision、AppKit、UserNotifications。

README 的版式与写作风格参考了米哈游生态里的开源项目 [MaaPetit](https://github.com/architect9331/MaaPetit)、[ZenlessZoneZero-OneDragon](https://github.com/OneDragon-Anything/ZenlessZoneZero-OneDragon) 与 [March7thAssistant](https://github.com/moesnow/March7thAssistant)，特此致谢。

如果这个项目帮你省下了排队时反复切窗口的时间，欢迎点个 ⭐ Star 支持一下。

## 📄 License

[MIT](LICENSE)

<a href="https://www.star-history.com/#2792178208-blip/zzz-queue-monitor&Date">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=2792178208-blip/zzz-queue-monitor&type=Date&theme=dark" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=2792178208-blip/zzz-queue-monitor&type=Date" />
   <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=2792178208-blip/zzz-queue-monitor&type=Date" />
 </picture>
</a>
