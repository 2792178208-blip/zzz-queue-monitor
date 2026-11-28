#!/bin/zsh
# 打包：编译 → 生成图标 → 组装 .app（ad-hoc 签名）→ 拖拽安装式 DMG
set -e
cd "$(dirname "$0")"
# 应用名可由环境变量覆盖（发布英文包时用 APP_NAME="ZZZ Queue Monitor"）
APP_NAME="${APP_NAME:-云绝区零排队监控}"
DIST=dist
# Bundle ID：优先环境变量 BUNDLE_ID，其次本地 .bundleid 文件（已被 .gitignore 忽略），
# 最后使用中性默认值。本机 .bundleid 保留原标识，以便屏幕录制/通知授权继续有效。
BUNDLE_ID="${BUNDLE_ID:-$(cat .bundleid 2>/dev/null || echo io.github.zzzqueue.monitor)}"
echo "Bundle ID: $BUNDLE_ID"
rm -rf "$DIST"
mkdir -p "$DIST/stage"

echo "[1/4] 编译"
swiftc -O -swift-version 5 -parse-as-library zzz_monitor.swift -o "$DIST/zzz-monitor"

echo "[2/4] 生成图标"
mkdir -p "$DIST/icon.iconset"
swift icon_gen.swift "$DIST/icon.iconset"
iconutil -c icns "$DIST/icon.iconset" -o "$DIST/AppIcon.icns"

echo "[3/4] 组装 .app"
APP="$DIST/stage/$APP_NAME.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$DIST/zzz-monitor" "$APP/Contents/MacOS/zzz-monitor"
cp "$DIST/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
    <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleVersion</key><string>1.1.1</string>
    <key>CFBundleShortVersionString</key><string>1.1.1</string>
    <key>CFBundleExecutable</key><string>zzz-monitor</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>Unofficial tool. Not affiliated with miHoYo.</string>
</dict>
</plist>
PLIST
# 英文系统下显示英文应用名（中文系统仍用 Info.plist 里的中文名）
mkdir -p "$APP/Contents/Resources/en.lproj"
cat > "$APP/Contents/Resources/en.lproj/InfoPlist.strings" <<'STRINGS'
"CFBundleName" = "ZZZ Queue Monitor";
"CFBundleDisplayName" = "ZZZ Queue Monitor";
"NSHumanReadableCopyright" = "Unofficial tool, not affiliated with miHoYo.";
STRINGS

# 签名：优先使用稳定的自签名身份（TCC 授权跨版本保留，更新无需重新授权）
IDENT=$(security find-identity -p codesigning -v 2>/dev/null | grep 'ZZZMonitorLocalSign' | awk '{print $2}' | head -1 || true)
if [ -n "$IDENT" ]; then
  codesign --force --sign "$IDENT" "$APP" && echo "✅ 已用稳定身份签名（授权跨版本保留）"
else
  codesign --force --sign - "$APP"
  echo "⚠️ 未找到 ZZZMonitorLocalSign 身份，已退回 ad-hoc（更新后需重新授权屏幕录制）"
fi

echo "[4/4] 制作 DMG（含拖拽到 Applications 布局）"
ln -s /Applications "$DIST/stage/Applications"
hdiutil create -volname "$APP_NAME" -srcfolder "$DIST/stage" -ov -format UDZO "$DIST/$APP_NAME.dmg"

echo "完成 → $DIST/$APP_NAME.app / $DIST/$APP_NAME.dmg"
