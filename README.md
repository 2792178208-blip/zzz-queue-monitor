# 云·绝区零 排队监控

**简体中文** | [English](README.en.md)

> 一个 macOS 菜单栏小工具：后台盯着《云·绝区零》的排队窗口，**排队快到时 / 进入游戏时提醒你**，全程不把游戏窗口带到前台。
>
> A macOS menu-bar monitor for the *Zenless Zone Zero* cloud queue — local OCR, background capture, no focus stealing.

[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-black)](https://www.apple.com/macos/)
[![Language](https://img.shields.io/badge/language-Swift-orange)](https://swift.org/)
[![License](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

> 非官方工具，与米哈游无关。《绝区零》《云·绝区零》相关商标与内容归米哈游所有。
> 本工具只做「观察 + 提醒」，不绕过排队、不修改游戏、不自动操作。

![设置窗口](docs/settings.png)

## 它解决什么问题

高峰期《云·绝区零》排队动辄一两个小时。你可以切去干别的，但总得时不时回来看一眼排到没有。这个工具在后台隔一段时间截一次游戏窗口、用系统 OCR 认出「前方排队人数」，在快排到和真正进入游戏时用系统通知/浮动弹窗叫你，**不抢焦点、不激活游戏**。

## 功能

- **后台识别，不打扰游戏**：ScreenCaptureKit 按窗口截图（窗口被完全遮挡也能抓），全程不激活窗口；截图只在内存里做 OCR，不落盘、不上传。
- **排队人数识别**：用文字包围盒做几何定位（数值必须与「前方排队人数」同一行且在右侧），不受 OCR 读取顺序影响；识别不到就不显示，绝不编造。
- **排队成功提醒**：连续确认「排队弹窗消失 + 画面是持续变化的视频流」后提醒；登录页出现「点击进入游戏 / 点击登录 / 切换账号」等特征时也会确认，静止的登录页不会漏。
- **临近提醒**：前方人数少于设定值（默认 5，可 1–99 调节、可关闭）时额外提醒一次，同一次排队只提醒一次。
- **自动加速**：人数少于设定值（默认 10）时自动把识别间隔压到设定值（默认 30 秒），阈值和间隔都可调。
- **三种提醒方式**：系统横幅 / 置顶浮动弹窗 / 两者；提示音可关。横幅不可用时自动降级为弹窗或自绘横幅，不会静默失败。
- **跟随游戏**：LaunchAgent 看门狗，游戏打开→监控启动，游戏退出→监控关闭，随登录自启。
- **主界面仪表盘**：状态卡（含排队人数）+ 实时日志 + 立即检查/测试提醒/设置/打开日志。
- **零第三方依赖**：只用系统框架（ScreenCaptureKit / Vision / AppKit / UserNotifications）。
- **中英双语界面**：跟随系统语言，也可在设置里切换（English UI included）。

| 主界面 | 浮动弹窗 |
|---|---|
| ![主界面](docs/main.png) | ![弹窗](docs/alert.png) |

## 系统要求

- macOS 14 Sonoma 或更高（使用 `SCScreenshotManager`）
- Apple Silicon 或 Intel（源码编译；Release 里的包为 arm64）
- 首次运行需要授予**屏幕录制**权限；想用系统横幅还需允许**通知**

## 安装

### 方式一：下载 DMG

到 [Releases](https://github.com/2792178208-blip/zzz-queue-monitor/releases) 下载 `ZZZQueueMonitor-*.dmg`，拖进「应用程序」。

> 应用使用本地自签名（未公证）。首次打开若被 Gatekeeper 拦截，请右键 → 打开，或到
> 系统设置 › 隐私与安全性 里点「仍要打开」。

### 方式二：从源码构建

```zsh
xcode-select --install        # 如未安装命令行工具
git clone https://github.com/2792178208-blip/zzz-queue-monitor.git
cd zzz-queue-monitor
./make_app.sh                 # 产出 dist/云绝区零排队监控.app 和 .dmg
open "dist/云绝区零排队监控.app"
```

`make_app.sh` 会优先用钥匙串里名为 `ZZZMonitorLocalSign` 的证书签名（没有则退回 ad-hoc）。

> **关于签名**：ad-hoc 签名的身份等于二进制哈希，每次重新构建都要重新授权屏幕录制；
> 自签名证书能让授权跨版本保留。想长期使用建议自己建一个代码签名证书（钥匙串 → 证书助理），
> 命名为 `ZZZMonitorLocalSign`。
>
> **关于 Bundle ID**：默认取 `BUNDLE_ID` 环境变量，其次读项目根目录的 `.bundleid` 文件，
> 最后回退到 `io.github.zzzqueue.monitor`。换 Bundle ID 等于换应用身份，屏幕录制/通知需要重新授权。

## 首次运行

1. 启动后会弹出主界面，并请求**通知**权限（可拒绝，之后可在设置里再开）。
2. 如果没给**屏幕录制**权限，应用会自动打开系统设置对应面板；勾选本应用后它会自动重启生效。
3. 打开《云·绝区零》后，看门狗会自动拉起监控（设置里可关「跟随云绝区零」）。

菜单栏图标会随状态变化：⏳ 排队中 / 🎮 游戏中 / ❓ 未找到窗口 / 🔒 等待权限 / ⚠️ 异常。

## 设置

| 设置项 | 说明 |
|---|---|
| **提醒方式** | 横幅（系统通知，自动消失）/ 弹窗（置顶浮动窗口，点「知道了」或 Esc 关闭，跨桌面、全屏游戏上方可见）/ 两者 |
| **提示音** | 提醒时播放系统 Glass 音效 |
| **识别间隔** | 15–300 秒；拖动后点「应用更改」立即生效（会打断当前等待，马上识别一轮） |
| **临近提醒** | 前方少于 N 位（默认 5）时提醒一次；可关闭 |
| **加速识别** | 前方少于 N 位（默认 10）时，改为每 M 秒（默认 30）识别一次；可关闭 |
| **系统通知权限** | 显示当前授权状态，可请求权限或直达系统设置 |
| **跟随云绝区零** | 游戏打开→监控启动，退出→监控关闭（LaunchAgent，随登录自启） |
| **防止空闲休眠** | 默认开：监控期间 Mac 不会因空闲睡眠（合盖仍会睡）；关闭可省电 |

设置保存在 `~/Library/Preferences/<bundle-id>.plist`。

## 工作原理

```
找窗口（标题/进程名含「绝区零」）
  → ScreenCaptureKit 按窗口后台截图（可被完全遮挡，不激活）
  → Vision 中文 OCR（本机）
  → 关键词分类：排队中 / 启动器主页 / 游戏画面 / 无可读文字
  → 状态机：
       排队中：记录人数；到阈值发临近提醒；人数少时自动加速
       弹窗消失 + 画面持续变化：进入 5 秒快速确认
       登录页特征（点击进入游戏/点击登录/切换账号）或连续 3 帧动效 → 通知 → 休眠
       启动器主页：视为退出排队，重新待命
```

- 确认阶段会把截图分辨率从 1920px 提到 **2560px**，便于读清登录页小字。
- 排队成功进入游戏后**停止一切截图与 OCR**（零开销），直到手动「立即检查」或重启游戏。
- 日志：`~/Library/Logs/云绝区零排队监控.log`（4MB 自动轮转）。

## 命令行 / 调试

```zsh
./zzz-monitor --once                          # 单次识别并退出
./zzz-monitor --self-test                     # 自检（分类器/几何提取/OCR/窗口/权限）
./zzz-monitor --capture-image /tmp/x.png      # 用监控同款路径截图并打印 OCR 全文
./zzz-monitor --diag-notify [--ask]           # 查看/请求通知授权
./zzz-monitor --ui-test                       # 独立弹一次提醒（不占用运行中的实例）
./zzz-monitor --ui-snapshot /tmp/ui           # 把界面离屏渲染成 PNG（检查布局）
./zzz-monitor --simulate-count 3 --once       # 伪造人数，验证临近提醒/加速（仅调试）
```

`--self-test` 会读取 `tests/queue_screen.png` 做真实截图回归（该图已脱敏）。

## 常见问题

**横幅不出现？**
先看 设置 › 系统通知权限。被系统拒绝时应用会自动改用弹窗/自绘横幅，不会漏报；也可关闭「专注模式」。

**双击没反应？**
应用是单实例的：已在运行时再次打开只会把主界面叫出来。若确实没有进程却打不开，可能是 LaunchServices 的幽灵记录，注销重登或执行 `lsregister -f` 重新注册。

**窗口最小化还能识别吗？**
会尽量抓后台画面（云游戏通常继续渲染），但最小化时系统可能停止渲染；长时间没结果请取消最小化。

**游戏或系统更新后，跟随/识别会失效吗？**
看门狗不依赖固定路径，按「中文云名 / 云游戏包名（com.miHoYo.cloudgames.*）/ CloudGame 可执行文件 / 英文云名」多重识别，
客户端改名或版本更新仍能匹配；窗口标题变成英文时也会按进程身份兜底。应用更新后屏幕录制/通知授权随稳定签名保留；
系统大版本若重置权限，应用会提示并自动重启。

**游戏改版后认不出来了？**
改 `zzz_monitor.swift` 顶部的 `queueKeywords / gameStrongKeywords / launcherKeywords`，然后跑
`--capture-image` 看真实 OCR 全文再调。自检里的真实截图回归会兜底提醒。

**为什么监控时 Mac 不休眠？**
这是有意为之（避免休眠中断识别），可在设置里关闭。

## 隐私

- 截图只存在于内存，OCR 完全本地，**没有任何网络请求**。
- 日志只写本机，不含截图；通行证 ID 等 9 位以上数字会在写盘前自动打码。
- 不读取账号、不注入游戏、不修改游戏文件。

## 已知限制

- 仅支持 macOS。
- 依赖界面文案，官方改版可能需要更新关键词。
- 云游戏窗口最小化/显示器休眠时可能拿不到实时画面。
- 非官方工具，不保证与未来版本兼容。

## 开发

单文件源码 `zzz_monitor.swift`（约 2400 行），无第三方依赖：

```zsh
swiftc -O -swift-version 5 -parse-as-library zzz_monitor.swift -o zzz-monitor
./zzz-monitor --self-test
```

欢迎 Issue / PR。提交前请跑一遍 `--self-test`。

## 关于 AI 开发

本项目在 AI 助手辅助下完成：需求梳理、代码实现、缺陷排查、文档撰写均有 AI 参与，关键逻辑经过实机验证与自检回归。如果你在意这一点，请自行审阅源码后再使用。

**仅支持 macOS**，不打算移植到 Windows/Linux。

## License

[MIT](LICENSE)
