#!/bin/bash
# ==============================================================================
# APRIL EYEWEAR - DR SYSTEM INSTALLER (IDEMPOTENT)
#
# Memasang sistem DR yang sama ke VPS prod (Biznet) dan VPS DR (Tencent):
#   - script: db-backup, verify-restore, uptime-check, dr-monitor, pm2-guard,
#     notify-discord
#   - rclone.conf, notify.env, dr.env (semua chmod 600)
#   - cron backup 03:00/15:00, restore drill 04:00/16:00, uptime 5m,
#     dr-monitor 30m, pm2-guard 2m + logrotate
#
# Cara pakai (dari laptop, butuh Infisical prod:/infra & SSH key):
#   ./scripts/setup-dr.sh prod
#   DR_VPS_SSH_KEY_PATH=/path/key.pem ./scripts/setup-dr.sh dr
#
# Override opsional: DR_VPS_IP, DR_VPS_USER, DR_VPS_SSH_KEY_PATH,
#                    PROD_VPS_SSH_KEY_PATH, DR_EXPECTED_SNAPSHOTS
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TARGET_ENV="${1:-}"
if [ "$TARGET_ENV" != "prod" ] && [ "$TARGET_ENV" != "dr" ]; then
  echo "Cara pakai: $0 <prod|dr>" >&2
  exit 1
fi

# shellcheck source=./infisical-lib.sh
. "${SCRIPT_DIR}/infisical-lib.sh"
infisical_load_infra prod

if [ "$TARGET_ENV" = "prod" ]; then
  VPS_IP="${PROD_VPS_IP:-103.197.191.124}"
  VPS_PORT="${PROD_VPS_PORT:-22}"
  VPS_USER="${PROD_VPS_USER:-ubuntu}"
  VPS_SSH_KEY="${PROD_VPS_SSH_KEY_PATH:-$CONFIG_DIR/scripts/AE-ID01-SSH-PROD.pem}"
  SOURCE_ID="${DR_SOURCE_ID:-prod-biznet}"
  ROLE="${DR_ROLE:-standby}"
else
  VPS_IP="${DR_VPS_IP:-43.133.149.147}"
  VPS_PORT="${DR_VPS_PORT:-22}"
  VPS_USER="${DR_VPS_USER:-ubuntu}"
  VPS_SSH_KEY="${DR_VPS_SSH_KEY_PATH:-}"
  SOURCE_ID="${DR_SOURCE_ID:-dr-tencent}"
  ROLE="${DR_ROLE:-active}"
fi

if [ -z "$VPS_SSH_KEY" ]; then
  echo "❌ DR_VPS_SSH_KEY_PATH belum diset untuk target dr." >&2
  exit 1
fi
VPS_SSH_KEY="${VPS_SSH_KEY/#\~/$HOME}"
if [ ! -f "$VPS_SSH_KEY" ]; then
  echo "❌ SSH key tidak ditemukan: $VPS_SSH_KEY" >&2
  exit 1
fi

BUCKET="${R2_BUCKET_BACKUP:-april-eyewear-backups}"
if [ -z "${R2_ACCESS_KEY_ID:-}" ] || [ -z "${R2_SECRET_ACCESS_KEY:-}" ] || [ -z "${R2_S3_ENDPOINT:-}" ]; then
  echo "❌ Kredensial R2 tidak lengkap di Infisical prod:/infra" >&2
  exit 1
fi
if [ -z "${DISCORD_WEBHOOK_URL:-}" ]; then
  echo "❌ DISCORD_WEBHOOK_URL belum ada di Infisical prod:/infra (wajib untuk alert)." >&2
  exit 1
fi

SSH_OPTS="-4 -p ${VPS_PORT} -i ${VPS_SSH_KEY} -o BatchMode=yes -o ConnectTimeout=15 -o IdentitiesOnly=yes"
SSH="ssh ${SSH_OPTS} ${VPS_USER}@${VPS_IP}"
SCP="scp -P ${VPS_PORT} -i ${VPS_SSH_KEY} -o BatchMode=yes -o ConnectTimeout=15"

echo "=============================================================================="
echo "🛡️  Install DR system: target=${TARGET_ENV} node=${SOURCE_ID} role=${ROLE}"
echo "    Server: ${VPS_USER}@${VPS_IP}:${VPS_PORT}"
echo "=============================================================================="

# ── Deteksi database & owner di server target ─────────────────────────────────
echo "🔍 Mendeteksi database & owner..."
DB_ROWS="$($SSH "sudo -n -u postgres psql -At -F '|' -c \"select d.datname, pg_get_userbyid(d.datdba) from pg_database d where d.datistemplate=false and d.datname !~ '^(postgres|april_old_snapshot)\$' and d.datname !~ '^restore_drill_' and d.datname !~ '_pre_' and d.datname !~ '_merge[0-9]' order by 1;\"")"
if [ -z "$DB_ROWS" ]; then
  echo "❌ Tidak menemukan database aplikasi di server." >&2
  exit 1
fi
DR_DATABASES="$(echo "$DB_ROWS" | cut -d'|' -f1 | tr '\n' ' ' | sed 's/ *$//')"
DR_DB_OWNERS="$(echo "$DB_ROWS" | awk -F'|' '{printf "%s=%s ", $1, $2}' | sed 's/ *$//')"
EXPECTED_SNAPSHOTS="${DR_EXPECTED_SNAPSHOTS:-prod-biznet:april_eyewear_db,april_shipment_db;dr-tencent:april_eyewear_db,april_shipment_db,lovedayprod,nusa_interview_db,rovora_db}"
echo "    Databases : ${DR_DATABASES}"

# ── Siapkan file config lokal sementara ───────────────────────────────────────
TMPDIR_LOCAL="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_LOCAL"' EXIT

cat > "$TMPDIR_LOCAL/rclone.conf" <<EOF
[r2]
type = s3
provider = Cloudflare
access_key_id = ${R2_ACCESS_KEY_ID}
secret_access_key = ${R2_SECRET_ACCESS_KEY}
endpoint = ${R2_S3_ENDPOINT}
region = auto
acl = private
EOF

cat > "$TMPDIR_LOCAL/notify.env" <<EOF
DISCORD_WEBHOOK_URL='${DISCORD_WEBHOOK_URL}'
EOF

cat > "$TMPDIR_LOCAL/dr.env" <<EOF
# April Eyewear DR node config (dibuat oleh scripts/setup-dr.sh)
DR_SOURCE_ID='${SOURCE_ID}'
DR_ROLE='${ROLE}'
DR_BUCKET='${BUCKET}'
DR_DATABASES='${DR_DATABASES}'
DR_DB_OWNERS='${DR_DB_OWNERS}'
DR_VERIFY_SOURCES='prod-biznet dr-tencent'
DR_EXPECTED_SNAPSHOTS='${EXPECTED_SNAPSHOTS}'
DR_RETENTION_DAYS=30
DR_MONTHLY_KEEP=12
DR_LOCAL_KEEP=3
DR_MAX_BACKUP_AGE_HOURS=14
DR_MAX_DRILL_AGE_HOURS=16
# Housekeeping R2 (GFS Konservatif)
HK_KEEP_ALL_DAYS=7
HK_DAILY_DAYS=30
HK_WEEKLY_WEEKS=12
HK_MONTHLY_MONTHS=12
HK_MAX_PER_STREAM=60
HK_LEGACY_KEEP_PER_DB=1
HK_ORPHAN_GRACE_DAYS=7
HK_BUCKET_WARN_BYTES=2147483648
EOF

chmod 600 "$TMPDIR_LOCAL/rclone.conf" "$TMPDIR_LOCAL/notify.env" "$TMPDIR_LOCAL/dr.env"

# ── Backup konfigurasi lama di server + siapkan folder ────────────────────────
TS="$(date +%Y%m%d_%H%M%S)"
$SSH "set -e
mkdir -p ~/bin ~/logs ~/.config/april ~/.config/rclone ~/.cache/april /home/ubuntu/dr-install-backup/${TS}
crontab -l > /home/ubuntu/dr-install-backup/${TS}/crontab.txt 2>/dev/null || true
cp -a ~/bin ~/.config/april ~/.config/rclone /home/ubuntu/dr-install-backup/${TS}/ 2>/dev/null || true
chmod 700 ~/.config/april ~/.config/rclone
# bersihkan proses guard lama yang bisa menggantung & menumpuk (penyebab fork exhaustion).
# Regex memakai [.] agar tidak mencocokkan command line shell installer ini sendiri.
pkill -9 -f 'pm2-guard[.]sh' 2>/dev/null || true
"

# ── Pastikan paket tersedia ───────────────────────────────────────────────────
$SSH "set -e
missing=''
for c in rclone python3 curl openssl psql pg_dump; do command -v \$c >/dev/null 2>&1 || missing=\"\$missing \$c\"; done
if [ -n \"\$missing\" ]; then
  echo \"📦 install paket:\$missing\"
  sudo -n apt-get update -qq >/dev/null 2>&1 || true
  sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -y -qq rclone python3 curl openssl postgresql-client >/dev/null 2>&1 || true
fi
for c in rclone python3 curl openssl psql pg_dump; do
  command -v \$c >/dev/null 2>&1 || { echo \"❌ paket \$c masih tidak ada\"; exit 1; }
done
rclone version | head -1
"

# ── Upload script & config ────────────────────────────────────────────────────
echo "📤 Mengunggah script & konfigurasi..."
$SCP \
  "$SCRIPT_DIR/notify-discord.sh" \
  "$SCRIPT_DIR/server-backup-db.sh" \
  "$SCRIPT_DIR/server-verify-restore.sh" \
  "$SCRIPT_DIR/server-uptime-check.sh" \
  "$SCRIPT_DIR/server-dr-monitor.sh" \
  "$SCRIPT_DIR/server-r2-housekeeping.sh" \
  "$SCRIPT_DIR/pm2-guard.sh" \
  "${VPS_USER}@${VPS_IP}:/tmp/"

$SSH "set -e
install -m 0755 /tmp/notify-discord.sh /home/ubuntu/bin/notify-discord.sh
install -m 0755 /tmp/server-backup-db.sh /home/ubuntu/bin/db-backup.sh
install -m 0755 /tmp/server-verify-restore.sh /home/ubuntu/bin/verify-restore.sh
install -m 0755 /tmp/server-uptime-check.sh /home/ubuntu/bin/uptime-check.sh
install -m 0755 /tmp/server-dr-monitor.sh /home/ubuntu/bin/dr-monitor.sh
install -m 0755 /tmp/server-r2-housekeeping.sh /home/ubuntu/bin/r2-housekeeping.sh
install -m 0755 /tmp/pm2-guard.sh /home/ubuntu/bin/pm2-guard.sh
rm -f /tmp/notify-discord.sh /tmp/server-backup-db.sh /tmp/server-verify-restore.sh /tmp/server-uptime-check.sh /tmp/server-dr-monitor.sh /tmp/server-r2-housekeeping.sh /tmp/pm2-guard.sh
for f in notify-discord.sh db-backup.sh verify-restore.sh uptime-check.sh dr-monitor.sh r2-housekeeping.sh pm2-guard.sh; do
  bash -n \"/home/ubuntu/bin/\$f\" || { echo \"❌ syntax error: \$f\"; exit 1; }
done
"

$SCP "$TMPDIR_LOCAL/rclone.conf" "${VPS_USER}@${VPS_IP}:/home/ubuntu/.config/rclone/rclone.conf"
$SCP "$TMPDIR_LOCAL/notify.env" "${VPS_USER}@${VPS_IP}:/home/ubuntu/.config/april/notify.env"
$SCP "$TMPDIR_LOCAL/dr.env" "${VPS_USER}@${VPS_IP}:/home/ubuntu/.config/april/dr.env"

$SSH "set -e
chmod 600 ~/.config/rclone/rclone.conf ~/.config/april/notify.env ~/.config/april/dr.env
chmod 700 ~/.config/april ~/.config/rclone
"

# ── Pasang cron block idempotent ──────────────────────────────────────────────
echo "🕒 Memasang cron..."
$SSH "set -e
crontab -l 2>/dev/null | grep -vE 'BEGIN APRIL DR|END APRIL DR|db-backup\.sh|verify-restore\.sh|uptime-check\.sh|dr-monitor\.sh|r2-housekeeping\.sh|pm2-guard\.sh' > /tmp/cron.april.new || true
cat >> /tmp/cron.april.new <<'CRON'
# BEGIN APRIL DR
0 3,15 * * * flock -n /tmp/april-db-backup.lock /home/ubuntu/bin/db-backup.sh >> /home/ubuntu/logs/db-backup.log 2>&1
0 4,16 * * * flock -n /tmp/april-verify-restore.lock /home/ubuntu/bin/verify-restore.sh >> /home/ubuntu/logs/restore-drill.log 2>&1
0 5 * * * /home/ubuntu/bin/r2-housekeeping.sh --apply >> /home/ubuntu/logs/r2-housekeeping.log 2>&1
*/5 * * * * /home/ubuntu/bin/uptime-check.sh >> /home/ubuntu/logs/uptime-check.log 2>&1
5,35 * * * * /home/ubuntu/bin/dr-monitor.sh >> /home/ubuntu/logs/dr-monitor.log 2>&1
*/2 * * * * flock -n /tmp/april-pm2-guard.lock /home/ubuntu/bin/pm2-guard.sh >> /home/ubuntu/logs/pm2-guard.log 2>&1
# END APRIL DR
CRON
crontab /tmp/cron.april.new
rm -f /tmp/cron.april.new
"

# ── Logrotate ─────────────────────────────────────────────────────────────────
$SSH "set -e
sudo -n tee /etc/logrotate.d/april-dr >/dev/null <<'LOGROTATE'
/home/ubuntu/logs/db-backup.log /home/ubuntu/logs/restore-drill.log /home/ubuntu/logs/uptime-check.log /home/ubuntu/logs/dr-monitor.log /home/ubuntu/logs/r2-housekeeping.log /home/ubuntu/logs/pm2-guard.log {
    daily
    rotate 14
    compress
    missingok
    notifempty
    copytruncate
    su ubuntu ubuntu
}
LOGROTATE
sudo -n chmod 644 /etc/logrotate.d/april-dr
"

# ── Role standby: hentikan app April agar tidak split-brain ───────────────────
if [ "$ROLE" = "standby" ]; then
  echo "⏸️  Role standby: pastikan app April tidak berjalan..."
  $SSH "bash -lc 'pm2 stop april-main-service april-shipment-service >/dev/null 2>&1 || true; pm2 save >/dev/null 2>&1 || true; pm2 ls 2>/dev/null | grep -E \"april-\" || true'"
fi

# ── Verifikasi rclone & kirim notifikasi uji ─────────────────────────────────
echo "🔎 Verifikasi rclone & notifikasi..."
$SSH "set -e
rclone lsd 'r2:${BUCKET}' >/dev/null
echo 'rclone -> r2:${BUCKET} OK'
/home/ubuntu/bin/notify-discord.sh '✅ DR node *${SOURCE_ID}* (${VPS_IP}) terpasang — role=${ROLE}, DB=${DR_DATABASES}' || true
"

echo "=============================================================================="
echo "✅ DR system terpasang di ${SOURCE_ID} (${VPS_IP}, role=${ROLE})"
echo "   Backup    : 03:00 & 15:00 WIB -> r2:${BUCKET}/database/${SOURCE_ID}/"
echo "   Drill     : 04:00 & 16:00 WIB (restore semua source+DB ke DB scratch)"
echo "   Uptime    : tiap 5 menit | DR monitor: tiap 30 menit"
echo "   Config    : ~/.config/april/{dr.env,notify.env} + rclone.conf (600)"
echo "=============================================================================="
