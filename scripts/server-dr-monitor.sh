#!/bin/bash
# ==============================================================================
# APRIL EYEWEAR - DR FRESHNESS MONITOR
#
# Cron tiap 30 menit di kedua VPS.
#  - Cek akses R2.
#  - Cek snapshot terbaru tiap source+DB ada di R2, manifest ada, dan umur
#    tidak melewati DR_MAX_BACKUP_AGE_HOURS (default 14 jam untuk 2x/hari).
#  - Cek hasil restore drill terakhir PASS dan belum basi
#    (DR_MAX_DRILL_AGE_HOURS, default 16 jam).
# Alert hanya saat transisi + pengingat tiap ALERT_REMINDER_SECONDS.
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

STATE_DIR="${DR_MONITOR_STATE_DIR:-/home/ubuntu/.cache/april/dr-monitor-state}"
ALERT_REMINDER_SECONDS="${ALERT_REMINDER_SECONDS:-3600}"
BUCKET="${DR_BUCKET:-${R2_BUCKET_BACKUP:-april-eyewear-backups}}"
DR_SOURCE_ID="${DR_SOURCE_ID:-$(hostname -s)}"
DR_ROLE="${DR_ROLE:-active}"
MAX_BACKUP_AGE_H="${DR_MAX_BACKUP_AGE_HOURS:-14}"
MAX_DRILL_AGE_H="${DR_MAX_DRILL_AGE_HOURS:-16}"
DRILL_STATE="${DR_DRILL_STATE_FILE:-/home/ubuntu/.cache/april/dr/verify-restore.state}"
HK_STATE="${HK_STATE_FILE:-/home/ubuntu/.cache/april/r2-housekeeping.state}"
HK_MAX_AGE_H="${HK_MAX_HOUSEKEEPING_AGE_HOURS:-36}"
HK_BUCKET_WARN_BYTES="${HK_BUCKET_WARN_BYTES:-2147483648}"
INPROGRESS_MIN="${DR_BACKUP_INPROGRESS_MINUTES:-10}"
EXPECTED="${DR_EXPECTED_SNAPSHOTS:-prod-biznet:april_eyewear_db,april_shipment_db;dr-tencent:april_eyewear_db,april_shipment_db,lovedayprod,nusa_interview_db,rovora_db}"

notify() {
  if command -v discord_notify >/dev/null 2>&1; then
    discord_notify "$1" || true
  else
    echo "[notify] $1" >&2
  fi
}

mkdir -p "$STATE_DIR"
HOSTNAME_SHORT="$(hostname -s)"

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
      notify "🟢 **DR PULIH** — ${name} normal di ${HOSTNAME_SHORT} (${detail})"
    fi
    echo "[$(date '+%F %T')] ${name}: up (${detail})"
    return 0
  fi
  printf 'down' > "$state_file"
  local last_alert=0
  [ -f "$alert_file" ] && last_alert="$(cat "$alert_file")"
  if [ "$previous" != "down" ] || [ $((now - last_alert)) -ge "$ALERT_REMINDER_SECONDS" ]; then
    printf '%s' "$now" > "$alert_file"
    notify "🔴 **DR MASALAH** — ${name} di ${HOSTNAME_SHORT} (${detail})"
    echo "[$(date '+%F %T')] ${name}: DOWN (notifikasi dikirim) — ${detail}" >&2
  else
    echo "[$(date '+%F %T')] ${name}: masih bermasalah — ${detail}" >&2
  fi
  return 1
}

problem=0

# 1) Akses R2
if timeout 25 rclone lsd "r2:${BUCKET}" >/dev/null 2>&1; then
  handle "r2-access" 1 "bucket ${BUCKET} dapat diakses" || problem=1
else
  handle "r2-access" 0 "rclone tidak bisa mengakses r2:${BUCKET}" || problem=1
fi

# 2) Freshness snapshot tiap source+DB
#    Hanya pasangan .sql.gz + .manifest.json lengkap yang dinilai; file yang baru
#    diunggah (<DR_BACKUP_INPROGRESS_MINUTES) dianggap masih berjalan (anti-race cron).
for src_db in $(printf '%s' "$EXPECTED" | tr ';' '\n'); do
  [ -n "$src_db" ] || continue
  src="${src_db%%:*}"
  dbs="${src_db#*:}"
  prefix="r2:${BUCKET}/database/${src}/"
  files_all="$(timeout 25 rclone lsf --files-only "$prefix" 2>/dev/null)"
  for db in $(printf '%s' "$dbs" | tr ',' ' '); do
    [ -n "$db" ] || continue
    name="backup-${src}-${db}"
    gz_list="$(printf '%s\n' "$files_all" | grep -E "^${db}_[0-9]{8}_[0-9]{6}\.sql\.gz$" | sort || true)"
    if [ -z "$gz_list" ]; then
      handle "$name" 0 "tidak ada snapshot ${db} di ${prefix}" || problem=1
      continue
    fi
    latest="$(printf '%s\n' "$gz_list" | tail -1)"
    pair=""
    for f in $(printf '%s\n' "$gz_list" | sort -r); do
      if printf '%s\n' "$files_all" | grep -qxF "${f%.sql.gz}.manifest.json"; then
        pair="$f"
        break
      fi
    done

    ts_of() { printf '%s' "$1" | sed -E 's/^.*_([0-9]{8})_([0-9]{6})\.sql\.gz$/\1\2/'; }
    epoch_of() { local ts; ts="$(ts_of "$1")"; date -d "${ts:0:8} ${ts:8:2}:${ts:10:2}:${ts:12:2}" +%s 2>/dev/null || echo 0; }
    now="$(date +%s)"

    if [ -z "$pair" ]; then
      age_min=$(( (now - $(epoch_of "$latest")) / 60 ))
      if [ "$age_min" -le "$INPROGRESS_MIN" ]; then
        handle "$name" 1 "snapshot ${latest} baru diunggah (${age_min} menit lalu, manifest belum selesai)" || problem=1
      else
        handle "$name" 0 "tidak ada pasangan manifest untuk snapshot ${db}; terbaru ${latest}" || problem=1
      fi
      continue
    fi

    pair_note=""
    if [ "$pair" != "$latest" ]; then
      age_min=$(( (now - $(epoch_of "$latest")) / 60 ))
      if [ "$age_min" -le "$INPROGRESS_MIN" ]; then
        pair_note="; snapshot baru ${latest} sedang diunggah"
      else
        handle "$name" 0 "manifest ${latest%.sql.gz}.manifest.json tidak ada untuk snapshot ${latest}" || problem=1
        continue
      fi
    fi

    age_h=$(( (now - $(epoch_of "$pair")) / 3600 ))
    if [ "$age_h" -gt "$MAX_BACKUP_AGE_H" ]; then
      handle "$name" 0 "snapshot lengkap terbaru ${pair} basi (${age_h} jam > ${MAX_BACKUP_AGE_H} jam)" || problem=1
    else
      handle "$name" 1 "snapshot ${pair} (${age_h} jam lalu)${pair_note}" || problem=1
    fi
  done
done

# 3) Hasil restore drill terakhir
if [ -f "$DRILL_STATE" ]; then
  drill_info="$(python3 - "$DRILL_STATE" "$MAX_DRILL_AGE_H" <<'PY'
import json, sys, time
path, max_h = sys.argv[1], int(sys.argv[2])
try:
    s = json.load(open(path))
except Exception as e:
    print(f"FAIL|state tidak valid: {e}")
    sys.exit(0)
age_h = int((time.time() - s.get("last_run", 0)) / 3600)
status = s.get("status", "FAIL")
p, f = s.get("pass", 0), s.get("fail", 0)
if status != "PASS" or f > 0:
    fails = [f"{e['source']}/{e['db']}: {e['message']}" for e in s.get("entries", []) if e.get("status") != "PASS"]
    print("FAIL|status=" + status + f" pass={p} fail={f} " + "; ".join(fails[:3]))
elif age_h > max_h:
    print(f"FAIL|drill terakhir {age_h} jam lalu (> {max_h} jam)")
else:
    print(f"OK|drill terakhir {age_h} jam lalu pass={p} ({(s.get('last_run_iso') or '')})")
PY
)"
  drill_status="${drill_info%%|*}"
  drill_detail="${drill_info#*|}"
  if [ "$drill_status" = "OK" ]; then
    handle "restore-drill" 1 "$drill_detail" || problem=1
  else
    handle "restore-drill" 0 "$drill_detail" || problem=1
  fi
else
  handle "restore-drill" 0 "state file ${DRILL_STATE} belum ada (drill belum pernah jalan)" || problem=1
fi

# 4) Housekeeping R2 (hanya dicek di node active; node standby tidak menjalankan housekeeping)
if [ "${DR_ROLE:-active}" = "active" ]; then
  if [ -f "$HK_STATE" ]; then
    hk_info="$(python3 - "$HK_STATE" "$HK_MAX_AGE_H" "$HK_BUCKET_WARN_BYTES" <<'PY'
import json, sys, time
path, max_h, warn_bytes = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
try:
    s = json.load(open(path))
except Exception as e:
    print(f"FAIL|state tidak valid: {e}")
    sys.exit(0)
age_h = int((time.time() - s.get("last_run", 0)) / 3600)
status = s.get("status", "FAIL")
deleted = s.get("deleted", 0)
after_objects = s.get("after_objects", 0)
after_bytes = s.get("after_bytes", 0)
over = bool(s.get("over_threshold")) or after_bytes > warn_bytes
detail = f"last={age_h} jam lalu, hapus={deleted}, sisa={after_objects} objek/{after_bytes/1048576:.2f} MB"
if status != "PASS":
    print(f"FAIL|status={status}: {s.get('message','')} ({detail})")
elif age_h > max_h:
    print(f"FAIL|housekeeping terakhir {age_h} jam lalu (> {max_h} jam)")
elif over:
    print(f"FAIL|ukuran bucket {after_bytes/1048576:.2f} MB > batas {warn_bytes/1048576:.2f} MB")
else:
    print(f"OK|{detail}")
PY
)"
    hk_status="${hk_info%%|*}"
    hk_detail="${hk_info#*|}"
    if [ "$hk_status" = "OK" ]; then
      handle "housekeeping" 1 "$hk_detail" || problem=1
    else
      handle "housekeeping" 0 "$hk_detail" || problem=1
    fi
  else
    handle "housekeeping" 0 "state ${HK_STATE} belum ada (housekeeping belum pernah jalan)" || problem=1
  fi
fi

exit "$problem"
