#!/bin/bash
# ==============================================================================
# APRIL EYEWEAR - DR STATUS & PARITY CHECK (dari laptop operator)
#
# Cara pakai:
#   ./scripts/dr-status.sh all        # prod + dr
#   ./scripts/dr-status.sh prod
#   ./scripts/dr-status.sh dr
#
# Melihat: role/source, cron DR, sha256 script (paritas), rclone, snapshot
# terbaru di R2, hasil restore drill, status disk/cert, dan status PM2.
# ==============================================================================

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
TARGET="${1:-all}"
if [ "$TARGET" != "all" ] && [ "$TARGET" != "prod" ] && [ "$TARGET" != "dr" ]; then
  echo "Cara pakai: $0 <all|prod|dr>" >&2
  exit 1
fi

# shellcheck source=./infisical-lib.sh
. "${SCRIPT_DIR}/infisical-lib.sh"
infisical_load_infra prod >/dev/null
BUCKET="${R2_BUCKET_BACKUP:-april-eyewear-backups}"

target_ip() {
  case "$1" in
    prod) echo "${PROD_VPS_IP:-103.197.191.124}" ;;
    dr) echo "${DR_VPS_IP:-43.133.149.147}" ;;
  esac
}
target_key() {
  case "$1" in
    prod)
      local k="${PROD_VPS_SSH_KEY_PATH:-$CONFIG_DIR/scripts/AE-ID01-SSH-PROD.pem}"
      k="${k/#\~/$HOME}"
      if [ ! -f "$k" ] && [ -f "$CONFIG_DIR/scripts/AE-ID01-SSH-PROD.pem" ]; then k="$CONFIG_DIR/scripts/AE-ID01-SSH-PROD.pem"; fi
      echo "$k" ;;
    dr)
      local k="${DR_VPS_SSH_KEY_PATH:-}"
      k="${k/#\~/$HOME}"
      echo "$k" ;;
  esac
}

remote_status() { # name
  local name="$1" ip key
  ip="$(target_ip "$name")"
  key="$(target_key "$name")"
  if [ -z "$key" ] || [ ! -f "$key" ]; then
    echo "[${name}] SSH key tidak tersedia (set DR_VPS_SSH_KEY_PATH untuk dr)"; return
  fi
  ssh -4 -i "$key" -o BatchMode=yes -o ConnectTimeout=15 -o IdentitiesOnly=yes "ubuntu@${ip}" "bash -s" <<'REMOTE'
set -u
echo "=== HOST $(hostname -s) ($(date '+%F %T %Z')) ==="
if [ -f ~/.config/april/dr.env ]; then
  echo "-- dr.env --"
  grep -vE '^\s*(#|$)' ~/.config/april/dr.env
else
  echo "-- dr.env TIDAK ADA --"
fi
echo "-- cron DR --"
crontab -l 2>/dev/null | sed -n '/BEGIN APRIL DR/,/END APRIL DR/p'
echo "-- script sha256 --"
for f in notify-discord.sh db-backup.sh verify-restore.sh uptime-check.sh dr-monitor.sh r2-housekeeping.sh pm2-guard.sh; do
  if [ -f "/home/ubuntu/bin/$f" ]; then
    printf '%-20s %s\n' "$f" "$(sha256sum "/home/ubuntu/bin/$f" | awk '{print $1}')"
  else
    printf '%-20s %s\n' "$f" "MISSING"
  fi
done
echo "-- rclone --"
if rclone lsd "r2:april-eyewear-backups" >/dev/null 2>&1; then echo "rclone r2 OK"; else echo "rclone r2 GAGAL"; fi
echo "-- snapshot R2 terbaru per source/DB --"
for pair in $(grep -E "^DR_EXPECTED_SNAPSHOTS=" ~/.config/april/dr.env 2>/dev/null | cut -d= -f2- | tr -d "'\" " | tr ';' ' '); do
  src="${pair%%:*}"; dbs="${pair#*:}"
  for db in $(printf '%s' "$dbs" | tr ',' ' '); do
    latest="$(timeout 20 rclone lsf --files-only "r2:april-eyewear-backups/database/${src}/" --include "${db}_*.sql.gz" 2>/dev/null | sort | tail -1)"
    if [ -n "$latest" ]; then
      size="$(timeout 20 rclone lsjson "r2:april-eyewear-backups/database/${src}/${latest}" 2>/dev/null | python3 -c 'import sys,json
try:
    d=json.load(sys.stdin)
    sz=d[0]["Size"] if isinstance(d,list) and d else 0
    print(f"{sz/1048576:.2f}MB")
except Exception:
    print("?")')"
      mf="${latest%.sql.gz}.manifest.json"
      mf_ok="$(timeout 20 rclone lsf --files-only "r2:april-eyewear-backups/database/${src}/" --include "$mf" 2>/dev/null | head -1)"
      mf_state="MISSING"
      [ -n "$mf_ok" ] && mf_state="OK"
      printf '  %-13s %-24s %-52s %s manifest=%s\n' "$src" "$db" "$latest" "$size" "$mf_state"
    else
      printf '  %-13s %-24s MISSING\n' "$src" "$db"
    fi
  done
done
echo "-- restore drill terakhir --"
if [ -f ~/.cache/april/dr/verify-restore.state ]; then
  python3 - <<'PY'
import json, os
s = json.load(open(os.path.expanduser('~/.cache/april/dr/verify-restore.state')))
print(f"status={s.get('status')} pass={s.get('pass')} fail={s.get('fail')} last_run={s.get('last_run_iso')}")
for e in s.get('entries', []):
    if e.get('status') != 'PASS':
        print(f"  FAIL {e.get('source')}/{e.get('db')}: {e.get('message')}")
PY
else
  echo "belum ada state drill"
fi
echo "-- housekeeping R2 --"
if [ -f ~/.cache/april/r2-housekeeping.state ]; then
  python3 - <<'PY'
import json, os, time
s = json.load(open(os.path.expanduser('~/.cache/april/r2-housekeeping.state')))
age = int((time.time() - s.get('last_run', 0)) / 3600)
print(f"status={s.get('status')} last_run={s.get('last_run_iso')} ({age} jam lalu) deleted={s.get('deleted')} after={s.get('after_objects')} objek/{s.get('after_bytes',0)/1048576:.2f}MB warnings={len(s.get('warnings',[]))}")
for w in s.get('warnings', [])[:5]: print(f"  ! {w}")
PY
else
  echo "belum ada state housekeeping"
fi
echo "-- R2 database totals --"
BUCKET_NAME="$(grep -E '^DR_BUCKET=' ~/.config/april/dr.env 2>/dev/null | sed -E "s/^DR_BUCKET=['\"]//; s/['\"]$//")"
[ -n "$BUCKET_NAME" ] || BUCKET_NAME="april-eyewear-backups"
timeout 40 rclone lsjson -R --files-only "r2:${BUCKET_NAME}/database" 2>/dev/null | python3 -c 'import json,sys
from collections import defaultdict
try: d=json.load(sys.stdin)
except Exception:
    print("  gagal list R2"); sys.exit(0)
g=defaultdict(lambda:[0,0])
for e in d:
    p=(e.get("Path") or "").lstrip("/")
    if not p: continue
    key=p.split("/",1)[0] if "/" in p else "(legacy-root)"
    g[key][0]+=1; g[key][1]+=int(e.get("Size") or 0)
tot=[0,0]
for k in sorted(g):
    n,b=g[k]; tot[0]+=n; tot[1]+=b
    print(f"  {k:<13} {n:>4} objek  {b/1048576:>7.2f} MB")
print(f"  TOTAL         {tot[0]:>4} objek  {tot[1]/1048576:>7.2f} MB")'
echo "-- host --"
df -h / | awk 'NR==2{print "disk /: "$5" ("$4" free)"}'
free -m | awk '/Mem:/{printf "ram: %dMB used / %dMB total, %dMB avail\n", $3, $2, $7}'
printf 'load: %s\n' "$(cut -d' ' -f1-3 /proc/loadavg)"
cert="$(sudo -n ls /etc/letsencrypt/live/api.aprileyewear.com/fullchain.pem 2>/dev/null || sudo -n sh -c 'ls /etc/letsencrypt/live/*/fullchain.pem 2>/dev/null | head -1' 2>/dev/null || true)"
if [ -n "$cert" ]; then echo "cert end: $(sudo -n openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d= -f2-)"; else echo "cert: tidak ditemukan"; fi
if command -v pm2 >/dev/null 2>&1; then
  echo "-- pm2 --"
  pm2 ls 2>/dev/null | grep -E 'april-|online|stopped|errored' || true
fi
REMOTE
}

if [ "$TARGET" = "prod" ] || [ "$TARGET" = "all" ]; then
  remote_status prod
  echo ""
fi
if [ "$TARGET" = "dr" ] || [ "$TARGET" = "all" ]; then
  remote_status dr
fi
