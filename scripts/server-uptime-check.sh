#!/bin/bash
# ==============================================================================
# APRIL EYEWEAR - UPTIME & HOST HEALTH MONITOR (ROLE-AWARE DR)
#
# Cron tiap 5 menit di kedua VPS.
#  - DR_ROLE=active : cek local main health, shipment, public API, storefront.
#  - DR_ROLE=standby: cek postgresql/nginx/DB lokal + deteksi split-brain
#                     (app April tidak boleh online saat node standby).
#  - Kedua role    : disk, RAM tersedia, load, masa berlaku sertifikat TLS.
# Alert hanya saat transisi + pengingat tiap ALERT_REMINDER_SECONDS (default 1 jam).
# ==============================================================================

set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:$PATH"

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

STATE_DIR="${STATE_DIR:-/home/ubuntu/.cache/april/uptime-state}"
ALERT_REMINDER_SECONDS="${ALERT_REMINDER_SECONDS:-3600}"
TIMEOUT="${TIMEOUT:-10}"

DR_ROLE="${DR_ROLE:-active}"
DR_SOURCE_ID="${DR_SOURCE_ID:-$(hostname -s)}"
MAIN_URL="${MAIN_URL:-http://127.0.0.1:3000/api/v1/health}"
SHIPMENT_URL="${SHIPMENT_URL:-http://127.0.0.1:3002/}"
PUBLIC_API_URL="${PUBLIC_API_URL:-https://api.aprileyewear.com/api/v1/health}"
SITE_URL="${SITE_URL:-https://aprileyewear.com/}"

notify() {
  if command -v discord_notify >/dev/null 2>&1; then
    discord_notify "ALERT [${DR_SOURCE_ID}/${DR_ROLE}] $1" || true
  else
    echo "[notify] $1" >&2
  fi
}

mkdir -p "$STATE_DIR"
HOSTNAME_SHORT="$(hostname -s)"

check_http() { # url expect_healthy
  local url="$1" expect="${2:-0}"
  local body http attempt
  for attempt in 1 2 3; do
    body="$(curl -s -m "$TIMEOUT" -w '\n%{http_code}' "$url" 2>/dev/null)"
    http="$(printf '%s' "$body" | tail -n 1)"
    body="$(printf '%s' "$body" | sed '$d')"
    if [ "$http" = "429" ]; then
      # rate limited oleh Cloudflare — coba lagi; kalau tetap 429, edge+API merespons (bukan outage)
      [ "$attempt" -lt 3 ] && { sleep 2; continue; }
      return 0
    fi
    [ "$http" = "200" ] || return 1
    if [ "$expect" = "1" ]; then
      printf '%s' "$body" | tr -d ' ' | grep -q '"status":"HEALTHY"' || return 1
    fi
    return 0
  done
  return 1
}

handle() { # name ok detail
  local name="$1" ok="$2" detail="$3"
  local state_file="${STATE_DIR}/${name}"
  local alert_file="${state_file}.alerted"
  local previous="up"
  [ -f "$state_file" ] && previous="$(cat "$state_file")"
  local now; now="$(date +%s)"

  if [ "$ok" = "1" ]; then
    printf 'up' > "$state_file"
    rm -f "$alert_file"
    if [ "$previous" != "up" ]; then
      notify "🟢 **PULIH** — ${name} kembali normal di ${HOSTNAME_SHORT} (${detail})"
      echo "[$(date '+%F %T')] ${name}: UP (sebelumnya DOWN, notifikasi dikirim)"
    else
      echo "[$(date '+%F %T')] ${name}: up"
    fi
    return 0
  fi

  printf 'down' > "$state_file"
  local last_alert=0
  [ -f "$alert_file" ] && last_alert="$(cat "$alert_file")"
  if [ "$previous" != "down" ] || [ $((now - last_alert)) -ge "$ALERT_REMINDER_SECONDS" ]; then
    printf '%s' "$now" > "$alert_file"
    notify "🔴 **DOWN** — ${name} bermasalah di ${HOSTNAME_SHORT} (${detail})"
    echo "[$(date '+%F %T')] ${name}: DOWN (notifikasi dikirim) — ${detail}" >&2
  else
    echo "[$(date '+%F %T')] ${name}: masih DOWN — ${detail}" >&2
  fi
  return 1
}

problem=0

if [ "$DR_ROLE" = "active" ]; then
  if check_http "$MAIN_URL" 1; then
    handle "main-api" 1 "local main health HEALTHY" || problem=1
  else
    handle "main-api" 0 "local ${MAIN_URL} gagal / database tidak sehat" || problem=1
  fi
  if check_http "$SHIPMENT_URL" 0; then
    handle "shipment" 1 "local shipment 200" || problem=1
  else
    handle "shipment" 0 "local ${SHIPMENT_URL} tidak respons" || problem=1
  fi
  if check_http "$PUBLIC_API_URL" 1; then
    handle "public-api" 1 "public API + TLS + DB OK" || problem=1
  else
    handle "public-api" 0 "public ${PUBLIC_API_URL} gagal dari luar" || problem=1
  fi
  if check_http "$SITE_URL" 0; then
    handle "storefront" 1 "storefront 200" || problem=1
  else
    handle "storefront" 0 "storefront ${SITE_URL} tidak respons" || problem=1
  fi
else
  # standby: host siap untuk cutback, tapi app tidak boleh melayani (split-brain)
  pg_ok=1
  systemctl is-active --quiet postgresql || pg_ok=0
  if [ "$pg_ok" = "1" ]; then
    sudo -n -u postgres psql -d postgres -Atc 'select 1' >/dev/null 2>&1 || pg_ok=0
  fi
  if [ "$pg_ok" = "1" ]; then
    handle "standby-postgres" 1 "postgresql active & query OK" || problem=1
  else
    handle "standby-postgres" 0 "postgresql tidak aktif / query gagal" || problem=1
  fi
  if systemctl is-active --quiet nginx; then
    handle "standby-nginx" 1 "nginx active" || problem=1
  else
    handle "standby-nginx" 0 "nginx tidak aktif" || problem=1
  fi
  if command -v pm2 >/dev/null 2>&1; then
    online="$(timeout 15 pm2 jlist 2>/dev/null | python3 -c 'import sys,json
try: d=json.load(sys.stdin)
except Exception: d=[]
print("\n".join(p.get("name","") for p in d if p.get("pm2_env",{}).get("status")=="online" and p.get("name","").startswith("april-")))' 2>/dev/null)"
    if [ -z "$online" ]; then
      handle "standby-no-app" 1 "tidak ada app April online (sesuai standby)" || problem=1
    else
      handle "standby-no-app" 0 "SPLIT-BRAIN: app April online saat standby: $(echo "$online" | tr '\n' ' ')" || problem=1
    fi
  else
    handle "standby-no-app" 1 "pm2 tidak terpasang" || problem=1
  fi
fi

# ── Host resources ────────────────────────────────────────────────────────────
DISK_MAX="${DISK_MAX_PCT:-85}"
disk_pct="$(df -P / | awk 'NR==2{gsub("%","",$5); print $5}')"
if [ -n "$disk_pct" ] && [ "$disk_pct" -le "$DISK_MAX" ]; then
  handle "disk" 1 "disk / ${disk_pct}%" || problem=1
else
  handle "disk" 0 "disk / ${disk_pct:-?}% (batas ${DISK_MAX}%)" || problem=1
fi

MEM_MIN="${MEM_AVAIL_MIN_PCT:-10}"
mem_avail_pct="$(awk '/MemTotal:/{t=$2}/MemAvailable:/{a=$2}END{if(t>0)printf "%d", (a*100)/t; else print 0}' /proc/meminfo)"
if [ "${mem_avail_pct:-0}" -ge "$MEM_MIN" ]; then
  handle "memory" 1 "RAM tersedia ${mem_avail_pct}%" || problem=1
else
  handle "memory" 0 "RAM tersedia ${mem_avail_pct}% (min ${MEM_MIN}%)" || problem=1
fi

LOAD_MULT="${LOAD_MAX_MULTIPLIER:-2}"
cpu_count="$(nproc 2>/dev/null || echo 1)"
load1="$(awk '{print $1}' /proc/loadavg)"
load_ok="$(awk -v l="$load1" -v c="$cpu_count" -v m="$LOAD_MULT" 'BEGIN{print (l <= c*m) ? 1 : 0}')"
if [ "$load_ok" = "1" ]; then
  handle "load" 1 "load1=${load1} (vCPU=${cpu_count})" || problem=1
else
  handle "load" 0 "load1=${load1} > ${LOAD_MULT}x vCPU (${cpu_count})" || problem=1
fi

CERT_FILE="${TLS_CERT_FILE:-/etc/letsencrypt/live/api.aprileyewear.com/fullchain.pem}"
if ! sudo -n test -f "$CERT_FILE" 2>/dev/null; then
  CERT_FILE="$(sudo -n sh -c 'ls /etc/letsencrypt/live/*/fullchain.pem 2>/dev/null | head -1' 2>/dev/null || true)"
fi
CERT_MIN_DAYS="${CERT_MIN_DAYS:-14}"
if [ -n "$CERT_FILE" ] && sudo -n test -f "$CERT_FILE" 2>/dev/null; then
  if sudo -n openssl x509 -checkend $((CERT_MIN_DAYS * 86400)) -noout -in "$CERT_FILE" >/dev/null 2>&1; then
    end_date="$(sudo -n openssl x509 -enddate -noout -in "$CERT_FILE" 2>/dev/null | cut -d= -f2-)"
    handle "tls-cert" 1 "cert valid s/d ${end_date}" || problem=1
  else
    handle "tls-cert" 0 "sertifikat ${CERT_FILE} kedaluwarsa < ${CERT_MIN_DAYS} hari" || problem=1
  fi
else
  handle "tls-cert" 0 "file sertifikat TLS tidak ditemukan" || problem=1
fi

exit "$problem"
