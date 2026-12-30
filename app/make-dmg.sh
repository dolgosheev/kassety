#!/bin/bash
# Установщик: образ диска с «Кассеты.app» и ярлыком папки «Программы».
# Результат: dist/Кассеты-<версия>.dmg в корне проекта
set -euo pipefail
cd "$(dirname "$0")"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
./build.sh "$STAGE/Кассеты.app" >/dev/null
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$STAGE/Кассеты.app/Contents/Info.plist")"
ln -s /Applications "$STAGE/Программы"
mkdir -p ../dist
OUT="../dist/Кассеты-$VERSION.dmg"
hdiutil create -volname "Кассеты" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$OUT" >/dev/null
echo "Готово: $(cd ../dist && pwd)/Кассеты-$VERSION.dmg"
