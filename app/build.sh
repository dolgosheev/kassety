#!/bin/bash
# Сборка «Кассеты.app» в ~/Applications (или по пути из первого аргумента)
set -euo pipefail
cd "$(dirname "$0")"
APP="${1:-$HOME/Applications/Кассеты.app}"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"
if [ -f splash.jpg ]; then cp splash.jpg "$APP/Contents/Resources/splash.jpg"; fi # заставка, пока нет сигнала
swiftc -O -parse-as-library -swift-version 5 -suppress-warnings Kassety.swift -o "$APP/Contents/MacOS/kassety"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.kassety</string>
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
