#!/bin/bash
# Снимки экранов для README. Нужны собранное приложение и папка с демо-роликами «Кассета 1…3» (для английского «Tape 1…3»).
# Запуск: app/shots.sh <Кассеты.app> <папка с роликами> <ru|en> <куда класть снимки>
set -euo pipefail
APP="$1"; DIR="$2"; LANG_ID="$3"; OUT="$4"
mkdir -p "$OUT"; LOG="$(mktemp)"
VHS_SELFTEST="$DIR" VHS_SELFTEST_QUIT=shots VHS_LANG="$LANG_ID" "$APP/Contents/MacOS/kassety" > "$LOG" 2>&1 &
PID=$!; DONE=0; WIN=""
( sleep 90; kill $PID 2>/dev/null ) & GUARD=$!
while kill -0 $PID 2>/dev/null; do
  [ -z "$WIN" ] && WIN="$(awk '/^window/ {print $2; exit}' "$LOG")"
  N=$(grep -c '^shot ' "$LOG" || true)
  while [ "$DONE" -lt "$N" ]; do
    DONE=$((DONE + 1)); NAME="$(grep '^shot ' "$LOG" | sed -n "${DONE}p" | awk '{print $2}')"
    sleep 0.25; screencapture -x -o -l"$WIN" "$OUT/$NAME.png"; echo "снят $NAME"
  done
  sleep 0.1
done
kill $GUARD 2>/dev/null || true; rm -f "$LOG"
