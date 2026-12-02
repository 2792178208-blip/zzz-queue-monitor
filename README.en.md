# Zenless Zone Zero Cloud Queue Monitor

> A tiny macOS menu-bar app that watches the *Zenless Zone Zero* cloud queue in the background, then notifies you when your turn is near — or when the game has actually started. It never brings the game window to the front.

[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-black)](https://www.apple.com/macos/)
[![Language](https://img.shields.io/badge/language-Swift-orange)](https://swift.org/)
[![License](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

**English** | [简体中文](README.md)

> Unofficial tool, not affiliated with miHoYo. *Zenless Zone Zero* and *Zenless Zone Zero Cloud* are trademarks of miHoYo.
> This tool only **observes and notifies**. It does not bypass the queue, modify the game, or automate anything.

![Settings window](docs/en/settings.png)

## Why

During peak hours the cloud queue can be one or two hours long. You want to go do something else, but you keep coming back to check whether it's your turn. This app screenshots the game window every so often, runs local OCR to read "players ahead: N", and pings you when you're close and when you're in — **without stealing focus or activating the game**.

## Features

- **Background recognition, zero interruption**: window-level capture via ScreenCaptureKit (works even when the window is fully covered), OCR via the system Vision framework. Screenshots stay in memory; nothing is written to disk or uploaded.
- **Queue position parsing (semantic + geometric, survives UI redesigns)**: (1) semantic regexes read `前方排队人数 341 位`, `前方 2025 人在排`, `排队人数: N` and similar wordings; (2) the booster/pass rows also print `0 人在排`, so candidates sitting on a paid row (邦邦点 / 畅玩卡 / quality switcher) are down-weighted and never win; (3) if OCR splits the label and the number into two items, a bounding-box fallback picks the number on the same row, right of the label; (4) the estimated wait is read too (`约等122分钟`). If nothing can be read, nothing is shown — only a raw-OCR line goes to the log, never a made-up number.
- **Queue-success alert**: confirms "queue popup is gone + the frame is a live video stream", or recognises the login screen anchors (`点击进入游戏 / 点击登录 / 切换账号`). Static login screens are handled too.
- **Near-turn alert**: one extra notification when players ahead drops below a configurable threshold (default 5, 1–99, can be disabled). Fires once per queue.
- **Auto speed-up**: when players ahead is below a configurable threshold (default 10), polling switches to a configurable interval (default 30s). Both values adjustable; never slower than your base interval.
- **Three delivery modes**: system banner / floating panel / both, plus an optional Glass sound. If banners are unavailable, it automatically falls back to a panel or a self-drawn banner — it never fails silently.
- **Follow the game**: a LaunchAgent watchdog starts monitoring when the game launches and stops it when the game quits. Starts at login.
- **Dashboard**: status card with queue position, live log, and buttons for check-now / test alert / settings / open log.
- **No third-party dependencies**: ScreenCaptureKit, Vision, AppKit, UserNotifications only.
- **Bilingual UI**: follows the system language (Chinese/English) and can be switched in Settings.

| Dashboard | Floating panel |
|---|---|
| ![Dashboard](docs/en/main.png) | ![Panel](docs/en/alert.png) |

## Requirements

- macOS 14 Sonoma or later (`SCScreenshotManager`)
- Apple Silicon or Intel (build from source; the released binary is arm64)
- **Screen Recording** permission on first run; **Notifications** permission for system banners

## Installation

### Option 1: Download the DMG

Grab the latest `.dmg` from [Releases](https://github.com/2792178208-blip/zzz-queue-monitor/releases) and drag the app into *Applications*.

> The app is self-signed and not notarized. If Gatekeeper blocks it, right-click → **Open**, or allow it under
> System Settings › Privacy & Security.

### Option 2: Build from source

```zsh
xcode-select --install        # if Command Line Tools are missing
git clone https://github.com/2792178208-blip/zzz-queue-monitor.git
cd zzz-queue-monitor
./make_app.sh                 # produces dist/云绝区零排队监控.app and .dmg
open "dist/云绝区零排队监控.app"
```

`make_app.sh` prefers a code-signing certificate named `ZZZMonitorLocalSign` in your keychain, and falls back to ad-hoc signing.

> **About signing**: an ad-hoc signature is tied to the binary hash, so every rebuild requires re-granting Screen Recording.
> A self-signed certificate keeps the permission across versions. To create one: Keychain Access → Certificate Assistant →
> Create a Certificate… → name it `ZZZMonitorLocalSign`, type *Code Signing*.
>
> **About the Bundle ID**: it comes from the `BUNDLE_ID` environment variable, then a local `.bundleid` file, then defaults
> to `io.github.zzzqueue.monitor`. Changing it changes the app's identity — Screen Recording and Notifications must be granted again.

## First run

1. The dashboard opens and the app asks for **Notifications** permission (optional; you can enable it later in Settings).
2. Without **Screen Recording** permission the app opens the relevant System Settings pane; tick the app and it restarts automatically.
3. Launch *Zenless Zone Zero Cloud* and the watchdog starts monitoring (disable "Follow the game" in Settings if you don't want this).

The menu-bar icon reflects the state: ⏳ queueing / 🎮 in game / ❓ window not found / 🔒 waiting for permission / ⚠️ error.

## Settings

| Setting | Description |
|---|---|
| **Delivery** | Banner (system notification, auto-dismiss) / Panel (always-on-top floating window, dismiss with "OK" or Esc, visible over full-screen games) / Both |
| **Sound** | Play the system Glass sound with alerts |
| **Interval** | 15–300s. Drag, then click **Apply** to take effect immediately (interrupts the current wait and runs a check right away) |
| **Near-turn alert** | One extra alert when players ahead is below N (default 5); can be disabled |
| **Auto speed-up** | When players ahead is below N (default 10), poll every M seconds (default 30); can be disabled |
| **Notification permission** | Shows current authorization, with buttons to request or open System Settings |
| **Follow the game** | Start monitoring when the game launches, stop when it quits (LaunchAgent, starts at login) |
| **Prevent idle sleep** | On by default: keeps the Mac from idle-sleeping while monitoring (closing the lid still sleeps). Turn off to save power |
| **Language** | Auto (follow system) / 中文 / English; click Restart in Settings to apply |

Settings are stored in `~/Library/Preferences/<bundle-id>.plist`.

## How it works

```
find window (title / process name contains "绝区零")
  → ScreenCaptureKit window capture (may be fully covered, never activated)
  → Vision OCR (on-device)
  → classify: queueing / launcher home / game / unreadable
  → state machine:
       queueing: record count; near-turn alert; auto speed-up
       popup gone + frame keeps changing: 5s fast confirmation
       login-screen anchors or 3 consecutive animated frames → notify → sleep
       launcher home: treat as queue cancelled, back to standby
```

- During confirmation the capture resolution is raised from 1920px to **2560px** so small login-screen text can be read.
- After a successful entry, all capture and OCR stop (zero overhead) until you press "Check now" or restart the game.
- Log: `~/Library/Logs/云绝区零排队监控.log` (rotated at 4MB).

## CLI / debugging

```zsh
./zzz-monitor --once                          # one check, then exit
./zzz-monitor --self-test                     # self-test (classifier / geometry / OCR / window / permissions)
./zzz-monitor --capture-image /tmp/x.png      # capture through the exact monitoring path and print OCR text
./zzz-monitor --ocr-dump /tmp/x.png           # per-item OCR (with bounding boxes) + count/ETA parsing (UI-change triage)
./zzz-monitor --diag-notify [--ask]           # inspect / request notification authorization
./zzz-monitor --ui-test                       # fire one real alert without touching the running instance
./zzz-monitor --ui-snapshot /tmp/ui           # render the UI off-screen to PNG (layout check)
./zzz-monitor --simulate-count 3 --once       # fake the queue count to test near-turn alert / speed-up
```

`--self-test` uses `tests/queue_screen.png` as a real-screenshot regression fixture (redacted).

## FAQ

**No banner?**
Check Settings › Notification permission. If macOS denies it, the app automatically falls back to a panel / self-drawn banner, so you still get notified. Also check Do Not Disturb.

**Double-click does nothing?**
The app is single-instance: if it's already running, opening it again just brings up the dashboard. If no process exists but it still won't launch, this is usually a stale LaunchServices record — log out and back in, or run `lsregister -f` on the app.

**Does it work when the window is minimized?**
It keeps trying to capture the background surface (cloud games usually keep rendering), but macOS may stop rendering a minimized window. If you get nothing for a while, un-minimize it.

**Will a game or system update break the follow/recognition?**
The watchdog does not rely on a fixed path: it matches the Chinese cloud name, the cloud bundle ID (`com.miHoYo.cloudgames.*`), the `CloudGame` executable, or the English cloud name — so renames and version bumps still match. If the window title changes to English, it also falls back to the process identity. Screen Recording / Notification permissions survive app updates thanks to stable signing; if a major OS update resets them, the app prompts and restarts automatically.

**A game update broke recognition?**
Run `./zzz-monitor --ocr-dump shot.png` (or `--capture-image` for a live window). It prints every OCR item with its bounding box, the classification, the count and the ETA — then adjust `queueKeywords / queueCountPatterns / payRowKeywords` at the top of `zzz_monitor.swift`.
The parser itself is two-layered (semantic regexes + geometry), so as long as the screen still says something like "players ahead / N in queue", most redesigns need no code change. If the queue popup is recognised but no number can be read, the log keeps one line: `⚠️ Queue popup detected but no count found (UI may have changed) → raw OCR: …`.

**Why doesn't my Mac sleep while monitoring?**
Intentional, to avoid interrupting recognition. You can turn it off in Settings.

## Privacy

- Screenshots live only in memory; OCR is fully on-device; **the app makes no network requests**.
- Logs stay on your machine and never contain screenshots. Passport IDs and any 9+ digit numbers are masked as `***` before being written.
- The app does not read your account, inject into the game, or modify game files.

## Limitations

- macOS only.
- Recognition depends on UI text. Semantic + geometric fallbacks cover most redesigns, but a complete overhaul may still require updating `queueCountPatterns`.
- A minimized window or a sleeping display may prevent real-time capture.
- Unofficial; no guarantee of compatibility with future versions.

## Development

Single-file source `zzz_monitor.swift` (~2,400 lines), no third-party dependencies:

```zsh
swiftc -O -swift-version 5 -parse-as-library zzz_monitor.swift -o zzz-monitor
./zzz-monitor --self-test
```

Issues and PRs are welcome. Please run `--self-test` before submitting.

## About AI-assisted development

This project was built with the help of an AI assistant: requirement analysis, implementation, debugging and documentation all involved AI, while the critical logic was verified on real hardware and covered by the self-test suite. If that matters to you, please review the source before use.

**macOS only** — there are no plans for Windows or Linux ports.

## License

[MIT](LICENSE)
