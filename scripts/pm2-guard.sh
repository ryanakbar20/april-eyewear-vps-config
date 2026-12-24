#!/bin/bash
# ==============================================================================
# APRIL EYEWEAR - PM2 AUTO-RECOVERY GUARD (ROLE-AWARE DR)
#
# Cron tiap 2 menit.
#  - DR_ROLE=active  : pulihkan app PM2 yang mati + restart bila health gagal.
#  - DR_ROLE=standby : JANGAN menyalakan app (mencegah split-brain saat DR);
#                      hanya deteksi & alert bila ada app April online.
# ==============================================================================

set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:$PATH"
export PM2_HOME="${PM2_HOME:-$HOME/.pm2}"

# Kunci internal: bila pemanggilan sebelumnya masih berjalan (mis. CLI pm2 menggantung), keluar
# segera. Tanpa ini, panggilan pm2 yang hang bisa menumpuk dari waktu ke waktu sampai kehabisan PID
# ("cron: can't fork") dan menjatuhkan layanan. Cron tetap memakai `flock -n`; ini lapis kedua.
PM2_GUARD_LOCK_FILE="${PM2_GUARD_LOCK_FILE:-/tmp/april-pm2-guard-inner.lock}"
if command -v flock >/dev/null 2>&1; then
  exec 9>"$PM2_GUARD_LOCK_FILE" 2>/dev/null || true
  if ! flock -n 9 2>/dev/null; then
    echo "[$(date '+%F %T')] guard masih berjalan (lock aktif) — dilewati"
    exit 0
  fi
fi

CFG_DIR="${APRIL_CFG_DIR:-/home/ubuntu/.config/april}"
if [ -f "$CFG_DIR/dr.env" ]; then
  set -a
  # shellcheck disable=SC1090
  . "$CFG_DIR/dr.env"
  set +a
fi
if [ -f "$CFG_DIR/notify.env" ]; then
  set -a
  # shellcheck disable=SC1090
  . "$CFG_DIR/notify.env"
  set +a
fi
NOTIFY_LIB="${APRIL_NOTIFY_LIB:-/home/ubuntu/bin/notify-discord.sh}"
[ -f "$NOTIFY_LIB" ] && . "$NOTIFY_LIB"

EXPECTED_APPS="${EXPECTED_APPS:-april-main-service april-shipment-service}"
MAIN_URL="${MAIN_URL:-http://127.0.0.1:3000/api/v1/health}"
SHIPMENT_URL="${SHIPMENT_URL:-http://127.0.0.1:3002/}"
ECOSYSTEM="${ECOSYSTEM:-/var/www/april-eyewear/ecosystem.config.js}"
DR_ROLE="${DR_ROLE:-active}"
DR_SOURCE_ID="${DR_SOURCE_ID:-$(hostname -s)}"
STATE_DIR="${PM2_GUARD_STATE_DIR:-/home/ubuntu/.cache/april/pm2-guard}"

notify() {
  if command -v discord_notify >/dev/null 2>&1; then
    discord_notify "$1" || true
  else
    echo "[notify] $1" >&2
  fi
}

alert_once() { # key message
  local key="$1" message="$2"
  mkdir -p "$STATE_DIR"
  local sf="$STATE_DIR/$key" af="$STATE_DIR/$key.alerted"
  local prev="up"; [ -f "$sf" ] && prev="$(cat "$sf")"
  local now; now="$(date +%s)"
  local last=0; [ -f "$af" ] && last="$(cat "$af")"
  printf 'down' > "$sf"
  if [ "$prev" != "down" ] || [ $((now - last)) -ge 3600 ]; then
    printf '%s' "$now" > "$af"
    notify "$message"
  fi
}
clear_alert() { # key
  rm -f "$STATE_DIR/$1" "$STATE_DIR/$1.alerted" 2>/dev/null || true
}

LOG() { echo "[$(date '+%F %T')] $*"; }
health_ok() { curl -fsS -m 8 -o /dev/null "$1"; }
online_apps() {
  timeout 15 pm2 jlist 2>/dev/null | python3 -c 'import sys,json
try:
  d=json.load(sys.stdin)
except Exception:
  d=[]
print("\n".join(p.get("name","") for p in d if p.get("pm2_env",{}).get("status")=="online"))' 2>/dev/null
}

ONLINE="$(online_apps)"

if [ "$DR_ROLE" = "standby" ]; then
  running=""
  for app in $EXPECTED_APPS; do
    echo "$ONLINE" | grep -qx "$app" && running="${running}${app} "
  done
  if [ -n "$running" ]; then
    LOG "STANDBY: app April online (${running}) -> tidak menyentuh proses, kirim alert"
    alert_once "split-brain" "⚠️ **SPLIT-BRAIN** — node standby \`${DR_SOURCE_ID}\` mendapati app online: ${running}. Matikan manual: \`pm2 stop ${running}\`"
  else
    clear_alert "split-brain"
    LOG "STANDBY: tidak ada app April online (sesuai harapan)"
  fi
  exit 0
fi

acted=0
missing=0
for app in $EXPECTED_APPS; do
  echo "$ONLINE" | grep -qx "$app" || missing=1
done

if [ "$missing" = "1" ]; then
  LOG "App PM2 tidak online (online: [$(echo $ONLINE | tr '\n' ' ')]) -> resurrect"
  if ! timeout 25 pm2 resurrect >/dev/null 2>&1; then
    LOG "resurrect gagal; mencoba start ecosystem"
    timeout 25 pm2 start "$ECOSYSTEM" --update-env >/dev/null 2>&1 || true
  fi
  sleep 6
  timeout 15 pm2 save >/dev/null 2>&1 || true
  acted=1
  notify "🛠️ AUTO-RECOVERY: PM2 di-resurrect di \`${DR_SOURCE_ID}\` (ada app yang tidak online)."
fi

if ! health_ok "$MAIN_URL"; then
  LOG "Health main API gagal -> restart main service"
  timeout 20 pm2 restart "$(echo $EXPECTED_APPS | awk '{print $1}')" --update-env >/dev/null 2>&1 || true
  acted=1
fi

if ! health_ok "$SHIPMENT_URL"; then
  LOG "Health shipment gagal -> restart shipment service"
  timeout 20 pm2 restart "$(echo $EXPECTED_APPS | awk '{print $2}')" --update-env >/dev/null 2>&1 || true
  acted=1
fi

if [ "$acted" = "1" ]; then
  sleep 3
  timeout 15 pm2 save >/dev/null 2>&1 || true
  LOG "Auto-recovery selesai."
fi

exit 0
