#!/bin/bash
# Сборка «Кассеты.app» в ~/Applications (или по пути из первого аргумента)
set -euo pipefail
cd "$(dirname "$0")"
APP="${1:-$HOME/Applications/Кассеты.app}"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"
if [ -f splash.jpg ]; then cp splash.jpg "$APP/Contents/Resources/splash.jpg"; fi # заставка, пока нет сигнала
# переводы интерфейса и системных подписей
mkdir -p "$APP/Contents/Resources/lang"; cp lang/en.json lang/zh.json "$APP/Contents/Resources/lang/"
for L in ru en zh-Hans; do mkdir -p "$APP/Contents/Resources/$L.lproj"; done
cat > "$APP/Contents/Resources/en.lproj/InfoPlist.strings" <<'P'
"CFBundleDisplayName" = "Tapes";
"CFBundleName" = "Tapes";
"NSCameraUsageDescription" = "To record video from the VCR adapter";
"NSMicrophoneUsageDescription" = "To record sound from the VCR adapter";
"NSAppleEventsUsageDescription" = "To show recording details in the Finder info window";
"NSRemovableVolumesUsageDescription" = "To save recordings to an external disk";
P
cat > "$APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" <<'P'
"CFBundleDisplayName" = "录像带";
"CFBundleName" = "录像带";
"NSCameraUsageDescription" = "用于录制来自录像机采集卡的画面";
"NSMicrophoneUsageDescription" = "用于录制来自录像机采集卡的声音";
"NSAppleEventsUsageDescription" = "用于在“访达”简介窗口中显示录像信息";
"NSRemovableVolumesUsageDescription" = "用于将录像保存到外置磁盘";
P
: > "$APP/Contents/Resources/ru.lproj/InfoPlist.strings"
# универсальная сборка: Apple Silicon и Intel, от macOS 14
TMP="$(mktemp -d)"
for A in arm64 x86_64; do
  swiftc -O -parse-as-library -swift-version 5 -suppress-warnings -target "$A-apple-macos14.0" Kassety.swift -o "$TMP/kassety-$A"
done
lipo -create "$TMP/kassety-arm64" "$TMP/kassety-x86_64" -output "$APP/Contents/MacOS/kassety"
rm -rf "$TMP"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.kassety</string>
<key>CFBundleDevelopmentRegion</key><string>ru</string>
<key>CFBundleLocalizations</key><array><string>ru</string><string>en</string><string>zh-Hans</string></array>
<key>CFBundleName</key><string>Кассеты</string>
<key>CFBundleDisplayName</key><string>Кассеты</string>
<key>CFBundleExecutable</key><string>kassety</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSCameraUsageDescription</key><string>Чтобы записывать видео с адаптера магнитофона</string>
<key>NSMicrophoneUsageDescription</key><string>Чтобы записывать звук с адаптера магнитофона</string>
<key>NSAppleEventsUsageDescription</key><string>Чтобы показывать сведения о записи в окне свойств Finder</string>
<key>NSRemovableVolumesUsageDescription</key><string>Чтобы сохранять записи на внешний диск</string>
</dict></plist>
P
codesign --force --sign - "$APP"
echo "Готово: $APP"
