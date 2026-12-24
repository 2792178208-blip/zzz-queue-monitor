<div align="center">

<img src="docs/icon.png" alt="Zenless Zone Zero Cloud Queue Monitor" width="150" />

# Zenless Zone Zero Cloud Queue Monitor

[简体中文](README.md) · **English**

A tiny macOS menu-bar / Windows tray utility that watches the *Zenless Zone Zero* cloud queue in the background and pings you **when your turn is near, when the game actually starts, and when the OS interrupts the queue** — without ever bringing the game window to the foreground.

[![Release](https://img.shields.io/github/v/release/2792178208-blip/zzz-queue-monitor?label=release&color=2f7d57)](https://github.com/2792178208-blip/zzz-queue-monitor/releases)
[![Downloads](https://img.shields.io/github/downloads/2792178208-blip/zzz-queue-monitor/total?color=4a9f76)](https://github.com/2792178208-blip/zzz-queue-monitor/releases)
[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B%20%C2%B7%20Windows%2010%2F11-black)](https://github.com/2792178208-blip/zzz-queue-monitor/releases)
[![Language](https://img.shields.io/badge/language-Swift%20%2F%20C%23-orange)](https://github.com/2792178208-blip/zzz-queue-monitor)
[![License](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

[Download latest](https://github.com/2792178208-blip/zzz-queue-monitor/releases/latest) · [Features](#features) · [Install](#installation) · [Windows version](#windows-version) · [Where to keep the window](#where-to-keep-the-window-while-queueing) · [Compatibility](#compatibility--stability) · [FAQ](#faq)

</div>

> **Unofficial tool, not affiliated with miHoYo.** *Zenless Zone Zero* and *Zenless Zone Zero Cloud* are trademarks of miHoYo.
> This tool only **observes and notifies**: it does not bypass the queue, modify the game, automate anything, or read your account.

![Zenless Zone Zero cloud queue screen (2026-12 redesign)](docs/new-ui-2026-12.jpg)

## Why this exists

At peak hours the *Zenless Zone Zero* cloud queue can easily be one or two hours long. You switch to something else, but you keep coming back to check whether it's your turn — leaving too early wastes time, leaving too late loses your spot.

This tool stays deliberately modest: **it captures the game window in the background every so often and reads "players ahead" with on-device OCR**, then calls you when you're close, when you're actually in, or when macOS interrupts the queue. No focus stealing, no window activation, no touching the game process; screenshots are OCR'd in memory and never written to disk or uploaded.

## Features

- 🖥️ **Background recognition, zero interruption**: window-level capture through ScreenCaptureKit (works even when the window is fully covered by other windows), never activating the window. Frames go straight to the system Vision OCR in memory — **nothing hits the disk, nothing is uploaded, no network requests at all** (the Windows build captures the window with `PrintWindow` and prefers the system OCR, with Tesseract as fallback).
- 🔍 **Queue-position parsing (semantic + geometric, survives UI redesigns)**:
  1. Semantic regexes read `前方排队人数 341 位`, `前方 2025 人在排`, `排队人数: N` and similar wordings;
  2. The booster / pass rows also print `0 人在排`, so candidates sitting on a paid row (邦邦点 / 畅玩卡) are down-weighted as a whole and never beat the real count;
  3. If OCR splits the label and the number into two items, a bounding-box fallback picks the number on the same row, right of the label;
  4. The estimated wait (`约等122分钟`) is read too — without being fooled by the launcher page's "free time 577 min" showing behind the popup. The status line shows `排队中（前方 1746 位 · 预计 96 分钟）`.
  - If nothing can be read, nothing is shown — only a raw-OCR line goes to the log for triage, **never a made-up number**; ties with different values are not guessed either.
- **Queue-success / entering-game alert**: as soon as the queue popup disappears (login screen, launcher, network notice or loading frame) and a recheck confirms it, the app **fires the "queue finished — entering the game" alert**. Login-screen anchors (`点击进入游戏 / 切换账号 / 手机号注册 / 短信验证码`, …) produce "at the login screen"; if a network notice appears after the queue (网络异常 / 网络不稳定 / 重新登录, …) the alert names that phrase, so it is neither missed nor mistaken for still queueing. When no text is readable at all, it waits 4 s before confirming to avoid single-frame OCR glitches.
- **Near-turn alert**: one extra alert when players ahead drops below a threshold (default 5, adjustable 1–99, can be disabled) — once per queue, confirmed by two consecutive low readings to avoid OCR misreads.
- ⚡ **Auto speed-up**: when players ahead is below a threshold (default 10), polling switches to a faster interval (default 30 s). Both values adjustable; never slower than your base interval.
- 🛡️ **Background guard (since v1.2)**: *ZZZ Cloud* is an iOS app. When its window leaves the current desktop (minimized / another desktop / behind a native full-screen app), macOS suspends it after about a minute and the queue aborts. While queueing, the guard sends one **silent** heads-up after the window has been away for 20 s, and alerts **the instant the process is suspended — in your chosen delivery style**. Exactly one audible alert per incident, even if macOS briefly wakes and re-suspends the game; the panel dismisses itself once the game is back; the "Launch failed / queue aborted" dialog is recognised as well (a silent heads-up only if that incident already rang the suspension alarm within 10 minutes). It can only warn — it **cannot stop** the suspension. On Windows the guard is the counterpart: a silent heads-up once the window has been minimised or hidden for 20 s, and an instant alert when the window stops responding.
- 🧩 **First-run game binding**: the first launch opens a "Bind 云·绝区零" guide — pick **云·绝区零 from the running apps** (not a process list), click "Detect & Bind", and the same capture + OCR path as monitoring verifies the game screen is readable. The list refreshes every 2 s, so installing the monitor before the game works too: launch the game and it pops to the top automatically. Binding matches by bundle ID / app path, so a renamed, updated or moved client still matches.
- **Follow the game**: a LaunchAgent watchdog starts monitoring when the game launches and stops it when the game quits. Stopping uses both `NSRunningApplication.terminate()` and the real PIDs from `pgrep`: SIGTERM after 2 s if it hasn't quit, SIGKILL after 4 s; if the quit notification is ever missed, the 5-second sweep still stops it. Starts at login, virtually zero overhead. On Windows the tray process runs this check itself (monitoring starts while the game is running and stops when it quits) and launches at Windows sign-in via `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`.
- **Low power, self-healing**: after a successful entry, all capture and OCR stop (zero overhead); capture pauses while the window is off the current desktop so nothing is wasted; single-instance guard; the watchdog sweeps every 5 s (relaunching about every 15 s if needed) and relaunches monitoring if it dies, falling back to a direct launch if a stale LaunchServices record gets in the way; stale watchdogs left by an older bundle ID are cleaned up automatically.
- 🧭 **Dashboard**: large status card (state + queue position + last check), a binding status line, scrolling live log, and quick actions — Check now / Bind game… / Test alert / Settings… / Open log file.
- 🌏 **Bilingual UI**: follows the system language (Chinese/English) and can be switched in Settings.
- 🪶 **No third-party dependencies**: the macOS build uses only system frameworks (ScreenCaptureKit / Vision / AppKit / UserNotifications) in a single Swift source file; the Windows build is a single C# file (WinForms) with one embedded Tesseract model as the OCR fallback.

## Screenshots

| Dashboard | First-run binding | Floating panel |
|---|---|---|
| ![Dashboard](docs/en/main.png) | ![Bind game](docs/en/binding.png) | ![Panel](docs/en/alert.png) |

<details>
<summary>Settings window</summary>

![Settings window](docs/en/settings.png)

</details>

<details>
<summary>Self-drawn banner (fallback when system notifications are unavailable)</summary>

![Banner](docs/en/banner.png)

</details>

<details>
<summary>Windows version screenshots</summary>

| Dashboard (tray + status) | Settings | First-run binding |
|---|---|---|
| ![Windows dashboard](docs/win-main.png) | ![Windows settings](docs/win-settings.png) | ![Windows binding](docs/win-binding.png) |

![Windows panel](docs/win-alert.png)

</details>

## Requirements

**macOS**

- **macOS 14 Sonoma or later** (uses `SCScreenshotManager`)
- **Universal binary**: the release bundles both Apple Silicon (arm64) and Intel (x86_64) slices; you can also build from source below
- **Screen Recording** permission on first run; **Notifications** permission if you want system banners

**Windows**

- **Windows 10 / 11 x64**: download the single-file exe and run it — see [Windows version](#windows-version)

## Installation

### Option 1: Download the DMG (recommended)

Grab `ZZZQueueMonitor-v*.dmg` from [Releases](https://github.com/2792178208-blip/zzz-queue-monitor/releases/latest), open it and drag 云绝区零排队监控 into *Applications*.

> The app is self-signed and not notarized. If Gatekeeper blocks the first launch, right-click → **Open**, or allow it under System Settings › Privacy & Security → "Open Anyway".

### Option 2: Build from source

```zsh
xcode-select --install        # if Command Line Tools are missing
git clone https://github.com/2792178208-blip/zzz-queue-monitor.git
cd zzz-queue-monitor
./make_app.sh                 # produces dist/云绝区零排队监控.app and .dmg
open "dist/云绝区零排队监控.app"
```

`make_app.sh` compiles for a **macOS 14.0 deployment target** (both arm64 and x86_64, then combines them into a Universal binary; override with `MACOS_MIN`). It prefers a code-signing certificate named `ZZZMonitorLocalSign` in your keychain and falls back to ad-hoc signing.

> **About signing**: an ad-hoc signature is tied to the binary hash, so every rebuild needs Screen Recording granted again. A self-signed certificate keeps the permission across versions. For long-term use, create a code-signing certificate named `ZZZMonitorLocalSign` in Keychain Access → Certificate Assistant.
>
> **About the Bundle ID**: it comes from the `BUNDLE_ID` env var, then a local `.bundleid` file, then falls back to `io.github.zzzqueue.monitor`. Changing it changes the app's identity — Screen Recording / Notifications must be granted again.

## Windows version

Download `ZZZQueueMonitor-v1.2.5-win-x64.exe` from [Releases](https://github.com/2792178208-blip/zzz-queue-monitor/releases/latest) and double-click it — no installation needed.

- **Requirements**: Windows 10 / 11 x64. One exe with the .NET 8 runtime bundled; nothing else to install.
- **First run**: the "Bind 云·绝区零" guide opens — pick 云·绝区零 under running apps, then click "Detect & Bind". The list refreshes every 2 s, so starting the monitor before the game is fine: the game still moves to the top. After that it lives in the tray; the dashboard is a status card, binding line and live log, plus Check now / Bind game… / Settings… / Test alert / Open log.
- **Feature parity**: players-ahead and estimated-wait parsing (the same semantic + geometric two-layer logic), near-turn alert, auto speed-up, entering-game / login screen / network notice / queue-aborted alerts, banner (tray balloon) / topmost panel / both + sound, background guard (silent heads-up after the window has been minimised or hidden for 20 s; instant alert when the window stops responding), follow the game (monitoring starts with the game and stops when it quits; launches at Windows sign-in), keep-awake, Chinese/English UI.
- **SmartScreen**: the exe is unsigned, so SmartScreen may block the first launch — click "More info → Run anyway".
- **Differences from the macOS build**: OCR prefers the system engine (`Windows.Media.Ocr`) and falls back to the bundled Tesseract model when the Chinese OCR language pack is missing or unavailable (extracted on first use to `%LOCALAPPDATA%\ZZZQueueMonitor\runtime`, ~9 MB). Window capture uses `PrintWindow` — it works when the window is covered, falling back to screen capture. Settings live in `%APPDATA%\ZZZQueueMonitor\config.json`; the log is `%LOCALAPPDATA%\ZZZQueueMonitor\monitor.log`.
- **Command line**: `--self-test`, `--once`, `--ocr-test <image>`, `--bind-test`, `--window <keyword>`, `--ocr auto|winrt|tesseract`, `--ui-snapshot <dir>`, `--mock-game <image>` and more — run `--help` for the full list.
- **Client notes**: matched against the Windows Cloud ZZZ client (`Zenless Zone Zero Cloud.exe`, window title「云·绝区零」): its login page（进入游戏 / 账号密码 / 输入手机号 / 验证码) and launcher screen are recognised, and the login page no longer puts the monitor to sleep as “already in game”.

> The Windows build is a port of the macOS one with the same core recognition logic; it has had only basic validation so far. Try it out, and report anything you run into via Issues.

## First run

> This section covers the macOS build; for Windows see [Windows version](#windows-version).

1. The dashboard opens; on first use the **"Bind 云·绝区零" guide** appears — pick 云·绝区零 from running apps, then click "Detect & Bind". Installing the monitor before the game is fine: the list refreshes every 2 s and the game pops to the top once launched. You can also click "Later" and reopen it from "Bind game…" on the dashboard, menu bar or Settings.
2. The app asks for **Notifications** permission (optional; you can enable it later in Settings).
3. Without **Screen Recording** permission the app opens the matching System Settings pane; tick the app and it restarts automatically.
4. Launch *Zenless Zone Zero Cloud* and the watchdog starts monitoring (turn off "Follow the game" in Settings if you don't want that); the monitor stops when the game quits.

The menu-bar icon reflects the state: ⏳ queueing / 🎮 in game / ❓ window not found / 🔒 waiting for permission / ⚠️ error.

## Settings

Menu-bar icon → Settings… (Windows: tray icon → Settings… — the options largely match; for storage paths and differences see [Windows version](#windows-version)):

| Setting | Description |
|---|---|
| **Delivery** | Banner (system notification, auto-dismiss) / Panel (always-on-top floating window, dismiss with "OK" or Esc, visible across desktops and over full-screen games) / Banner + Panel. Each mode has a preview; "Test current alert" fires one real alert with the current settings |
| **Sound** | Play the system Glass sound with alerts (applies to both banner and panel) |
| **Interval** | 15–300 s, default 60 s. Drag, then click **Apply** to take effect immediately (interrupts the current wait and runs a check right away); the dashboard's second line updates too |
| **Near-turn alert** | One extra alert when players ahead is **below** N (default 5, adjustable 1–99, can be disabled) — once per queue; polling speed near the end is controlled by Speed-up below |
| **Speed-up** | When players ahead is below N (default 10), poll every M seconds (default 30). Both adjustable; never slower than the base interval |
| **Background guard** | On by default: silent heads-up at 20 s off-desktop / one audible alert the instant the game is suspended / once per incident / recognises the "queue aborted" dialog. Turn off to stop polling window and suspension state |
| **Notification permission** | Shows the current authorization; request it or jump to System Settings. If denied, the app falls back to a panel / self-drawn banner — never silent failure |
| **Follow the game** | Game launches → monitoring starts; quits → monitoring stops (LaunchAgent watchdog, starts at login); turning it off unloads it |
| **Prevent idle sleep** | On by default: the Mac won't idle-sleep while monitoring (closing the lid still sleeps). Turn off to save power |
| **Game binding** | Shows the bound app; "Bind game…" reruns the first-run guide (pick from running apps + verify the screen) |
| **Language** | Auto (follow system) / 中文 / English; click Restart in Settings to apply |

Settings live in `~/Library/Preferences/com.sunwenzhe.zzzqueue.plist` (follows the Bundle ID) and are shared by the GUI and CLI. Log: `~/Library/Logs/云绝区零排队监控.log` (rotated at 4 MB).

## Where to keep the window while queueing

*ZZZ Cloud* is an **iOS app** whose lifecycle is managed by macOS RunningBoard: whenever its window is not on the desktop you're viewing, it gets **suspended** after about 35–70 s (measured: 34.5 / 41.5 / 67 s), the cloud-gaming heartbeat drops, and the server marks the queue as aborted. No background process can prevent this (screenshots, continuous low-fps capture, power assertions, accessibility queries, event posting and private APIs were all tried — all ineffective).

- **Recommended**: keep it on the desktop you are using; being completely covered by other windows is fine — recognition keeps working and the game is not suspended (verified: fully covered for half an hour, stayed active, the queue kept moving). To watch a lecture or video full-screen, use a maximised window instead of the green button's native full-screen.
- **If you switch desktops a lot**: right-click the game in the Dock → Options → Assign To → **All Desktops** (built into macOS; in theory the window then always stays on the current desktop — not verified on this machine yet).
- **Avoid**: minimizing it, moving it to another desktop, or leaving it behind another app's native full-screen space — the game gets suspended and the queue aborts. Anything captured in that state may just be a frozen frame.
- **With Background guard on**: after 20 s off-desktop you get a silent heads-up (no suspension yet — switching back is enough); the moment it is actually suspended you get one audible alert. Click the game in the Dock right away — after a brief suspension of about half a minute the queue usually survives. One alert per incident.
- **Note**: putting the Mac to sleep (closing the lid, Apple menu → Sleep) drops the network and the queue fails. The guard cannot help with that.

> This is the most important section to read first: **the monitor can only inform you in time — it cannot keep the game alive.**

## How it works

The following describes the macOS build. Windows uses the same state machine; capture switches to `PrintWindow` (falling back to screen capture), OCR prefers the system engine with Tesseract as fallback, and the guard watches window visibility and process responsiveness instead.

```
find window (title / process name contains "绝区零", or process belongs to the cloud game client, or the app bound by the user — bundle ID / path)
  → ScreenCaptureKit window capture (may be fully covered, never activated, reuses SCContentFilter across rounds)
  → Vision OCR (on-device, Chinese)
  → classify by keywords + structure: queueing / launcher home / game / login / queue aborted / unreadable
  → state machine:
       queueing: record count (semantic + geometric); near-turn alert at threshold; speed up when close
       queue popup gone: 2-second recheck (4 s when no text is readable) → "entering the game" alert
         · login anchors (点击进入游戏 / 切换账号 / 手机号注册…) → "queue finished — at the login screen"
         · network notice (网络异常 / 网络不稳定 / 重新登录…) → "queue finished, game shows a network alert", naming the phrase
         · launcher / loading / black frame → "queue finished — entering the game"
       in game → sleep, stop capture and OCR
       queue-aborted dialog: one alert in your delivery style → back to standby
       window off the current desktop: capture paused; background guard (read-only poll every 2 s) takes over
```

- During confirmation the capture resolution is raised from 1920px to **2560px** so small login-screen text can be read.
- Anti-false-positive: a vanished queue popup is only reported after rechecking (1 s for login/launcher/network notice, 4 s when no text is readable); if the queue screen is read again in between, the state resets immediately.
- After a successful entry, **all capture and OCR stop** (zero overhead); if you queue again in the same session, press "Check now" to wake it up; restarting the game makes the watchdog start a fresh session.
- Each log line carries timings: `截图 143ms · OCR 478ms`. Measured at 1920px: capture ~140 ms + OCR ~450 ms, once per 60 s → **~1% duty cycle**; ~160 MB resident memory, 0.0% average CPU.

## CLI / debugging

```zsh
./zzz-monitor --once                          # one check, then exit
./zzz-monitor --self-test                     # self-test (classifier / count & ETA parsing / guard decisions / OCR / window / permissions / follow)
./zzz-monitor --capture-image /tmp/x.png      # capture through the exact monitoring path and print OCR text
./zzz-monitor --ocr-dump /tmp/x.png           # per-item OCR (with bounding boxes) + count / ETA parsing (UI-change triage)
./zzz-monitor --diag-notify [--ask]           # inspect / request notification authorization
./zzz-monitor --ui-test                       # fire one real alert without touching the running instance
./zzz-monitor --ui-snapshot /tmp/ui           # render the UI off-screen to PNG (layout check)
./zzz-monitor --bind-test [--bind-save]       # debug: list running apps and run the binding check (optionally save it)
./zzz-monitor --simulate-count 3 --once       # fake the queue count to test near-turn alert / speed-up
./zzz-monitor -i 30 -w 绝区零                 # custom interval / window keyword
```

`--self-test` uses `tests/queue_screen.png` as a real-screenshot regression fixture (redacted). Test instances can set `ZZZ_LOG_FILE` / `ZZZ_NO_NOTIFY=1` / `ZZZ_INSTANCE_SUFFIX` to keep the real log and notifications clean.

## Compatibility & stability

- **OS versions**: compiled with macOS 14.0 as the minimum deployment target — the build machine's OS version is never baked into the binary. The current release passes the self-test and real-screenshot regression on macOS 27 (Apple Silicon). The Intel slice is built from the same source but was not tested on Intel hardware.
- **System frameworks only**: ScreenCaptureKit, Vision, AppKit, UserNotifications, CoreGraphics; no third-party libraries, no background service, no network requests.
- **Permissions reset by the system**: if a major OS update or a privacy-settings change revokes Screen Recording, the app notices on every round, opens the matching System Settings pane, and restarts itself once re-granted. If notifications are denied, it automatically falls back to a panel / self-drawn banner — never silent failure.
- **Game redesigns or renames**: window and process matching covers the bound app first (bundle ID / path), then the Chinese cloud name, the cloud bundle ID (`com.miHoYo.cloudgames.*`), the `CloudGame` executable and the English name. Login anchors now include miHoYo-account screen text (`手机号注册 / 短信验证码 / 登出账号 / 选择服务器 / 欢迎回来`, …). Count parsing is two-layered (semantic regexes + geometry), so most redesigns need no code change. For a complete overhaul, run `--ocr-dump` to see raw OCR and adjust the keyword tables at the top of `zzz_monitor.swift`.
- **Fallbacks when system interfaces change**: suspension detection reads the system's process suspend count. Even if a future OS restricts that, the 20-second off-desktop heads-up and the "queue aborted" dialog alert keep working — only the instant suspension alarm would be lost. Watchdog install failures are logged; if the system Glass sound is unavailable, alerts fall back to the system beep.
- **Watchdog & self-healing**: starts/stops with the game; a 5-second sweep relaunches a missing monitor while the game runs and stops a leftover monitor after the game quits; stopping uses both `NSRunningApplication.terminate()` and real PIDs from `pgrep` (SIGTERM after 2 s, SIGKILL after 4 s); stale watchdogs from an older bundle ID are cleaned up; the single-instance lock is released by the kernel on exit, so it cannot deadlock.
- **Windows build**: OCR prefers the system `Windows.Media.Ocr` engine (which needs a Chinese OCR language pack) and falls back to the bundled Tesseract 5 + `chi_sim` model when it is missing or unavailable; capture uses `PrintWindow` (works when covered, falling back to screen capture). Recognition and guard logic follow the macOS build. It has had only basic validation so far and has not yet been run for long on real Windows — if you hit something, please share `--ocr-test` output or the log.

## FAQ

**No test notification / no banner?**
Check Settings › Notification permission. System notifications are delivered under Script Editor's name — allow it in System Settings › Notifications. If macOS denies it, the app falls back to a panel / self-drawn banner, so nothing is missed. Also check Do Not Disturb.

**Double-click or Launchpad does nothing?**
The app is single-instance: if it's already running, opening it again just brings the dashboard forward. If no process exists and it still won't open, it's usually a stale LaunchServices record — log out and back in, or run `lsregister -f` on the app. The watchdog also has a fallback: if monitoring is missing, one failed launch makes it bypass LS and launch directly.

**Recognition fails right after an update / reinstall?**
Hot-swapping the binary invalidates Screen Recording for the running instance (the log keeps saying "capture failed: TCC"). Restart monitoring after updating. The watchdog sweeps every 5 s and relaunches monitoring if it exits unexpectedly.

**A security prompt appears when opening manually?**
The app is signed with the self-signed certificate `ZZZMonitorLocalSign` (login keychain, 10-year validity), so Screen Recording survives version updates. If a prompt shows up after copying the app via WeChat / cloud drive, right-click → Open once.

**Will a game or system update break "follow" or recognition?**
The watchdog does not rely on a fixed path: it matches the bound app first (bundle ID / path), then the Chinese cloud name, the cloud bundle ID (`com.miHoYo.cloudgames.*`), the `CloudGame` executable, or the English cloud name — so renames, bundle changes and version bumps still match; when the window title switches to English it falls back to the process identity. Screen Recording / Notification permissions survive app updates thanks to stable signing.

**The game quit, but the monitor stayed open?**
Fixed in v1.2.4: stopping used to call only `NSRunningApplication.terminate()`, and a bare monitor process launched directly by the watchdog is not in the LaunchServices list, so nothing was stopped. Now it also uses the real PIDs from `pgrep`, sends SIGTERM after 2 s and SIGKILL after 4 s if needed, and the 5-second sweep closes it even if the quit notification was missed. If it still happens after upgrading, check the log for `👋 检测到云绝区零退出` / `👋 自愈`.

**No game in the list on first launch, or I installed the monitor before the game?**
The binding list refreshes every 2 s: once 云·绝区零 is running it appears at the top (with a 🎮 icon) — select it and click "Detect & Bind". Binding actually captures and OCRs once to verify the screen; a black/loading screen (no text yet) can still be bound. Reopen the guide anytime via "Bind game…" on the dashboard, menu bar or Settings.

**The queue ended but the game shows "network error" instead of the login screen?**
You still get the "entering the game" alert: a vanished queue screen counts as your turn, and if a network phrase is readable (网络异常 / 网络不稳定 / 重新登录, …) the alert names it and asks you to check the game window and reconnect.

**A game UI redesign broke recognition?**
Run `./zzz-monitor --ocr-dump shot.png` (or `--capture-image` for a live window). It prints every OCR item with its bounding box, the classification, the count and the ETA — then adjust `queueKeywords / queueCountPatterns / payRowKeywords` at the top of `zzz_monitor.swift`. The parser itself is two-layered (semantic regexes + geometry): as long as the screen still says something like "players ahead / N in queue", most redesigns need no code change. If the popup is recognised but no count can be read, the log keeps a line: `⚠️ 排队弹窗已识别，但没读到人数（UI 可能改版）→ 原始 OCR：…`.

**I clicked "Leave queue" in the game?**
As soon as the queue popup disappears the app treats it as "queue finished" and fires one entering-the-game alert in your delivery style; the window is still on the launcher home if you didn't actually enter, and queueing again resumes normal recognition.

**It says "云·绝区零 已被系统挂起" (suspended by the system)?**
Click the game in the Dock right away — the sooner, the better the chance to save the queue; from now on keep the window on the current desktop while queueing (covered is fine). See [Where to keep the window](#where-to-keep-the-window-while-queueing).

**Why doesn't my Mac sleep while monitoring?**
Intentional (sleep would interrupt recognition). Turn off "Prevent idle sleep" in Settings.

## Privacy & security

- Screenshots exist only in memory; OCR is fully on-device; **the app makes no network requests**.
- Logs stay on your machine and contain no screenshots; passport IDs and any 9+ digit numbers are masked before being written.
- No account access, no game injection, no game file modification, no queue bypassing.
- The repository contains no signing certificates or personal credentials (local files such as `.bundleid` are excluded by `.gitignore`).

## Limitations

- The macOS build supports macOS 14+ only; the Windows build supports Windows 10 / 11 x64 (see [Windows version](#windows-version)). No Linux build is planned.
- Recognition depends on UI text (semantic + geometric fallbacks cover most redesigns; a complete overhaul may still require updating `queueCountPatterns`).
- On macOS the game window must stay on the current desktop while queueing (it may be covered), because macOS suspends cloud games that leave it. Minimising it, moving it to another desktop or leaving it behind a native full-screen app makes macOS suspend the game and abort the queue; the monitor can only warn, not prevent. A sleeping display or a locked screen may also prevent real-time capture.
- Unofficial tool; no guarantee of compatibility with future versions.

## Development & contributing

Single-file source `zzz_monitor.swift` (~3,700 lines), no third-party dependencies:

```zsh
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14.0 zzz_monitor.swift -o zzz-monitor
./zzz-monitor --self-test
```

Use `./make_app.sh` for release builds (fixed macOS 14 deployment target, Universal binary). The Windows build lives in `windows/` (C# / .NET 8 WinForms); `windows/build_win.sh` or `dotnet publish` produces the single-file exe — see [windows/README.md](windows/README.md) for build steps, tests and known limitations. Issues and PRs are welcome. Please run `--self-test` before submitting; when reporting recognition problems, attach the `--ocr-dump` output (`--ocr-test` on Windows, redacted) — that helps most.

## References & thanks

There is no existing macOS cloud-gaming queue monitor to borrow from; the approach is assembled from standard pieces of similar projects:

- [beautiful-shot](https://github.com/alikimovich/beautiful-shot): reference for capturing a specific window via ScreenCaptureKit without activating it;
- [macOCR](https://github.com/schappim/macOCR): reference for fully offline OCR with Vision `VNRecognizeTextRequest`;
- [Genshin-Cloud-Auto](https://github.com/nanosan0/Genshin-Cloud-Auto): reference for the Windows-side idea of "detect the queue screen → push a notification once cleared";
- System frameworks: ScreenCaptureKit, Vision, AppKit, UserNotifications.
- Windows build: [Tesseract OCR](https://github.com/tesseract-ocr/tesseract) 5.2.0 (win-x64 native libraries) and the `chi_sim` model from [tessdata_fast](https://github.com/tesseract-ocr/tessdata_fast), embedded in the exe as the OCR fallback (Apache-2.0); everything else is .NET 8 with WinForms / Win32.

The README layout and writing style are inspired by open-source projects in the miHoYo ecosystem — [MaaPetit](https://github.com/architect9331/MaaPetit), [ZenlessZoneZero-OneDragon](https://github.com/OneDragon-Anything/ZenlessZoneZero-OneDragon) and [March7thAssistant](https://github.com/moesnow/March7thAssistant). Many thanks.

If this tool saves you from switching windows while queueing, a Star is appreciated.

## License

[MIT](LICENSE)
