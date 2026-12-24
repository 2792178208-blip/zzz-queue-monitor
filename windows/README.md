# 云·绝区零 排队监控 · Windows 版

Windows 版由 macOS 版移植而来：识别与守护逻辑沿用同一套，界面换成托盘图标 + WinForms 窗口，打包成单个 exe。使用说明见主 [README](../README.md#windows-版)；本文面向开发者与测试者，只讲构建、测试、资源来源和已知限制。

## 目录结构

```
windows/
├── src/ZZZQueueMonitor/          应用本体（C# / .NET 8 / WinForms，输出单文件 WinExe）
│   ├── Program.cs                入口：GUI 模式 + 命令行（--self-test、--once、--ocr-test、--replay、--ui-snapshot…）
│   ├── Core/
│   │   ├── Parser.cs             状态分类、人数 / 等待时间解析、守护决策、设置模型
│   │   ├── MonitorEngine.cs      监控主循环与状态机（逐条移植自 macOS 版 Monitor）
│   │   ├── Ocr.cs                系统 OCR（Windows.Media.Ocr）+ 内置 Tesseract 兜底
│   │   ├── Win32.cs              窗口枚举、PrintWindow 抓图、进程响应、电源、开机自启、单实例
│   │   ├── LogicTests.cs         纯逻辑用例（macOS 版 --self-test 单测段的移植）
│   │   ├── Log.cs                日志（4MB 轮转）
│   │   └── App.cs
│   ├── UI/                       MainForm（仪表盘 + 托盘 + 跟随游戏）、BindingForm、SettingsForm、Notifier
│   └── Resources/                app.ico、icon.png、内嵌的 Tesseract 原生库与 chi_sim 模型
├── tests/LogicTests/             纯逻辑测试控制台（net8.0，跨平台）
├── build_win.sh                  发布脚本
├── docs/                         界面截图（源文件，复制为仓库 docs/win-*.png）
└── dist/win-x64/                 构建产物（不入库）
```

## 依赖

- **.NET 8 SDK**。工程已设 `EnableWindowsTargeting`，在 macOS / Linux 上也能直接 `dotnet publish -r win-x64`。
- `src/ZZZQueueMonitor` 目标框架 `net8.0-windows10.0.19041.0`，用到 WinForms、Win32 P/Invoke 和 Windows SDK 投影（`Windows.Media.Ocr`）；运行环境 Windows 10 2004（19041）及以上 x64，发布目标写的是 Windows 10 / 11 x64。
- 目标机器无需安装 .NET：`--self-contained true` + 单文件发布，并开启单文件压缩。

## 构建

```sh
./build_win.sh
```

等价于：

```sh
dotnet publish src/ZZZQueueMonitor/ZZZQueueMonitor.csproj -c Release -r win-x64 --self-contained true -o dist/win-x64
```

- 脚本默认用 PATH 里的 `dotnet`；可用 `DOTNET=/path/to/dotnet` 指定可执行文件，或 `DOTNET_ROOT=/path/to/dotnet` 指定解压版 SDK。
- 产物为 `dist/win-x64/ZZZQueueMonitor.exe`，约 77 MB；发布到 Releases 时命名为 `ZZZQueueMonitor-v1.2.5-win-x64.exe`（与 macOS 的 `ZZZQueueMonitor-v1.2.5.dmg` 对应）。

## 测试

**纯逻辑（任意平台，包括 macOS）**——与 macOS 版 `--self-test` 的单测段对应：状态分类、日志脱敏、人数语义与几何提取、等待时间、守护决策与「只响一次」、绑定匹配等。

```sh
dotnet run --project tests/LogicTests
```

**完整自检（Windows 实机）**——在环境检查之外跑同一套逻辑用例，再测 OCR、抓图和提醒。

```powershell
.\dist\win-x64\ZZZQueueMonitor.exe --self-test --test-image tests\queue_screen.png
```

- `--test-image` 指定真实截图做回归（`tests/queue_screen.png` 已脱敏，与 macOS 版共用）；`--out <文件>` 把输出同时写入文件；`--test-notify` 额外发一条真实提醒。

**调试入口**：

| 命令 | 用途 |
|---|---|
| `--ocr-test <图片>` | 对图片做 OCR + 分类，打印引擎、耗时、人数 / 等待时间、逐条 OCR（含包围盒）与原始文本；`--ocr auto\|winrt\|tesseract` 强制引擎 |
| `--once --window <关键字> --capture-file <图片>` | 不开界面跑一轮：按关键字找到窗口后不抓屏，改用指定图片作为截图送进识别（也可用环境变量 `ZZZ_CAPTURE_FILE`） |
| `--replay "a.png,b.png,c.png"` | 依次喂入截图跑完整状态机（排队 → 消失提醒 / 临近提醒 / 加速 / 中止 / 休眠），`-i` 可改回放间隔 |
| `--mock-game <图片>` | 打开一个显示该图片的模拟游戏窗口，没有游戏时用来测绑定、抓图与识别 |
| `--ui-snapshot <目录>` | 离屏渲染主界面 / 设置 / 绑定 / 弹窗为 `main.png`、`settings.png`、`binding.png`、`alert.png` |
| `--bind-test [--bind-save]` | 列出应用窗口并跑一遍绑定检测，可写入配置 |
| `--capture-test <输出路径>` | 分别用 `PrintWindow`（各标志）与屏幕抓取落盘对比（`pw_*.png`、`screen.png`、`captured.png`，存到该路径所在目录），排查抓图通道 |
| `--simulate-count N` | 仅调试：伪造排队人数，验证临近提醒 / 加速 |

其余：`--config-dir <目录>`、`--log-file <文件>`、`--lang zh|en`、`-i / --interval <秒>`、`--minimized`、`--version`、`--help`。

配置在 `%APPDATA%\ZZZQueueMonitor\config.json`，日志在 `%LOCALAPPDATA%\ZZZQueueMonitor\monitor.log`；测试时可用 `--config-dir`、`--log-file` 隔开正式环境。

## 资源来源

`src/ZZZQueueMonitor/Resources/` 下作为内嵌资源打进 exe 的文件：

| 文件 | 来源 | 许可 |
|---|---|---|
| `tesseract50.dll` | Tesseract 5.2.0 官方 win-x64 二进制（原生库） | Apache-2.0 |
| `leptonica-1.82.0.dll` | 同上，Tesseract 5.2.0 win-x64 附带的 Leptonica 1.82.0 | Apache-2.0（Leptonica 自身为 BSD-2-Clause） |
| `chi_sim.traineddata` | [tessdata_fast](https://github.com/tesseract-ocr/tessdata_fast) 的简体中文模型 | Apache-2.0 |
| `app.ico`、`icon.png` | 本仓库 | — |

首次用到 Tesseract 时，这三个文件会解压到 `%LOCALAPPDATA%\ZZZQueueMonitor\runtime`（约 9 MB）。OCR 默认 `auto`：优先 `Windows.Media.Ocr`，没有中文 OCR 语言包或调用失败时自动走 Tesseract。

## Windows 版客户端适配

按官方 Windows 版《云·绝区零》（`ZenlessZoneZeroCloud_pc_3.4.exe` 安装包，3.4.0）实际核对过：

- 进程 `Zenless Zone Zero Cloud.exe`，主窗口标题「云·绝区零」（Qt 5 / QtWebEngine 界面，无系统标题栏），登录后到启动器主页（开始游戏 / 开通畅玩卡 / 免费时长 / 通行证 ID / 公告等，与 macOS 版同一套云游戏文案），随后才是排队弹窗。
- 启动器会额外拦一次「用户协议和隐私政策提示（拒绝 / 接受）」；未登录时先显示米哈游登录页：「进入游戏」按钮、账号密码、TapTap、输入手机号、验证码、发送、保留登录记录、已同意《用户协议》和《隐私政策》、+86。
- 据此做的适配：`Parser.cs` 的 `gameStrongKeywords` 增加 `输入手机号 / 账号密码 / 保留登录记录`；`queueAbortKeywords` 增加 `云游戏排队异常`；新增 `loginPageSignal`，游戏状态命中登录页特征时不再误判为「已在游戏中」而休眠（Windows 版打开后先停在登录页，若休眠会错过随后的排队）。macOS 版同步了同样的改动。
- 绑定向导能直接把 `Zenless Zone Zero Cloud.exe` 的窗口（标题「云·绝区零」，`LooksLikeGame` 命中 `zenless`）排到列表最前并绑定。
- 说明：Windows 客户端是 GPU 渲染的 QtWebEngine 窗口，部分显卡驱动下 `PrintWindow` 可能抓不到内容时程序会自动退回屏幕抓取（窗口需可见、未被完全遮挡）；本机没有原生 Windows 环境，抓图与系统 OCR 只在 Wine 里验证了降级路径，真机表现待实测。

## 已知限制

- 未在原生 Windows 上长期运行（本机只有 macOS）：已做的是 132 项纯逻辑用例、自检、模拟游戏窗口的回放，以及用真实 Windows 客户端画面（登录页 / 启动器主页）做的 OCR 测试。
- 在 Wine 下系统 OCR 与 `PrintWindow` 不可用，只能测到 Tesseract 这条路径；深色插画背景上的 Tesseract 识别率明显低于系统 OCR，原生 Windows 默认走 `Windows.Media.Ocr`。
- 依赖界面文案，且与 macOS 版共用 `Parser.cs` 里的关键词表；游戏彻底改版后两边都要同步调整。
- 未签名，首次运行会被 SmartScreen 拦一下，需要「更多信息 → 仍要运行」。

## English (short)

The Windows build is a C# / .NET 8 WinForms port of the macOS app, published as a single self-contained `win-x64` exe.

- **Build**: `./build_win.sh` (equivalent to `dotnet publish src/ZZZQueueMonitor/ZZZQueueMonitor.csproj -c Release -r win-x64 --self-contained true -o dist/win-x64`). Needs the .NET 8 SDK; cross-publishing from macOS / Linux works (`EnableWindowsTargeting` is set). Override the SDK with `DOTNET=` or `DOTNET_ROOT=`.
- **Tests**: `dotnet run --project tests/LogicTests` runs the platform-independent logic cases on any OS; on Windows, `ZZZQueueMonitor.exe --self-test --test-image tests\queue_screen.png` runs the full self-test. `--ocr-test`, `--once --window X --capture-file shot.png` (feed an image file instead of capturing), `--replay`, `--mock-game` and `--ui-snapshot` cover OCR, state-machine and layout debugging.
- **Resources**: Tesseract 5.2.0 win-x64 native libraries and the `chi_sim` model from `tessdata_fast` (Apache-2.0), embedded in the exe as the OCR fallback; extracted on first use to `%LOCALAPPDATA%\ZZZQueueMonitor\runtime`.
- **Known limitations**: not yet validated over long runs on real Windows; under Wine only the Tesseract path works (system OCR and `PrintWindow` are unavailable).
