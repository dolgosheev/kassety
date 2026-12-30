#!/bin/bash
# Установщик: образ диска с «Кассеты.app» и ярлыком папки «Программы».
# Результат: dist/Kassety.dmg в корне проекта (латиницей: GitHub портит русские имена файлов).
# Запуск: ./make-dmg.sh [готовое Кассеты.app] — без аргумента приложение собирается заново
set -euo pipefail
cd "$(dirname "$0")"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
if [ -n "${1:-}" ]; then cp -R "$1" "$STAGE/Кассеты.app"; else ./build.sh "$STAGE/Кассеты.app" >/dev/null; fi
codesign --verify --deep "$STAGE/Кассеты.app"
ln -s /Applications "$STAGE/Программы"
mkdir -p ../dist
hdiutil create -volname "Кассеты" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov ../dist/Kassety.dmg >/dev/null
echo "Готово: $(cd ../dist && pwd)/Kassety.dmg"
