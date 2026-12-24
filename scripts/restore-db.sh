#!/bin/bash
# ==============================================================================
# APRIL EYEWEAR - DATABASE DISASTER RECOVERY & RESTORE SCRIPT
# Mengembalikan database PostgreSQL dari snapshot Cloudflare R2 / file lokal.
#
# Cara pakai:
#   ./scripts/restore-db.sh prod latest
#   ./scripts/restore-db.sh dr latest
#   ./scripts/restore-db.sh prod --source prod-biznet --db april_eyewear_db latest
#   ./scripts/restore-db.sh prod --all latest
#   ./scripts/restore-db.sh prod --source dr-tencent /path/backup.sql.gz
#
# Aman untuk role standby: app April yang tadinya mati tidak dinyalakan lagi.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TARGET_ENV=""
BACKUP_SOURCE="latest"
SOURCE_PREFIX=""
DB_ARG=""
RESTORE_ALL=0
POS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --source) SOURCE_PREFIX="${2:-}"; shift 2 ;;
    --db) DB_ARG="${2:-}"; shift 2 ;;
    --all) RESTORE_ALL=1; shift ;;
    *) POS+=("$1"); shift ;;
  esac
done
TARGET_ENV="${POS[0]:-prod}"
BACKUP_SOURCE="${POS[1]:-$BACKUP_SOURCE}"

# shellcheck source=./infisical-lib.sh
. "${SCRIPT_DIR}/infisical-lib.sh"
INFISICAL_ENV="prod"
[ "$TARGET_ENV" = "dev" ] && INFISICAL_ENV="dev"
infisical_load_infra "$INFISICAL_ENV"

case "$TARGET_ENV" in
  prod)
    VPS_IP="${PROD_VPS_IP:-103.197.191.124}"
    VPS_PORT="${PROD_VPS_PORT:-22}"
    VPS_USER="${PROD_VPS_USER:-ubuntu}"
    VPS_SSH_KEY="${PROD_VPS_SSH_KEY_PATH:-$CONFIG_DIR/scripts/AE-ID01-SSH-PROD.pem}"
    DEFAULT_SOURCE="prod-biznet"
    DEFAULT_DBS="april_eyewear_db"
    ;;
  dr)
    VPS_IP="${DR_VPS_IP:-43.133.149.147}"
    VPS_PORT="${DR_VPS_PORT:-22}"
    VPS_USER="${DR_VPS_USER:-ubuntu}"
    VPS_SSH_KEY="${DR_VPS_SSH_KEY_PATH:-}"
    DEFAULT_SOURCE="dr-tencent"
    DEFAULT_DBS="april_eyewear_db"
    ;;
  dev)
    VPS_IP="${DEV_VPS_IP}"
    VPS_PORT="${DEV_VPS_PORT:-22}"
    VPS_USER="${DEV_VPS_USER:-ubuntu}"
    VPS_SSH_KEY="${DEV_VPS_SSH_KEY_PATH:-$CONFIG_DIR/scripts/id_rsa.pem}"
    DEFAULT_SOURCE="dev"
    DEFAULT_DBS="${DEV_DB_NAME:-april_dev_db}"
    ;;
  *) echo "❌ Target tidak valid: $TARGET_ENV (prod|dr|dev)" >&2; exit 1 ;;
esac

if [ -z "$VPS_SSH_KEY" ] || [ "$VPS_SSH_KEY" = "" ]; then
  echo "❌ SSH key untuk target ${TARGET_ENV} belum diset (DR_VPS_SSH_KEY_PATH)." >&2
  exit 1
fi
VPS_SSH_KEY="${VPS_SSH_KEY/#\~/$HOME}"
if [ ! -f "$VPS_SSH_KEY" ]; then
  echo "❌ SSH key tidak ditemukan: $VPS_SSH_KEY" >&2
  exit 1
fi
SOURCE_PREFIX="${SOURCE_PREFIX:-$DEFAULT_SOURCE}"
BUCKET="${R2_BUCKET_BACKUP:-april-eyewear-backups}"

SSH_CMD="ssh -p ${VPS_PORT} -i ${VPS_SSH_KEY} -o BatchMode=yes -o ConnectTimeout=15 -o IdentitiesOnly=yes ${VPS_USER}@${VPS_IP}"
SCP_CMD="scp -P ${VPS_PORT} -i ${VPS_SSH_KEY} -o BatchMode=yes -o ConnectTimeout=15"

DB_LIST=()
if [ "$RESTORE_ALL" = "1" ]; then
  read -r -a DB_LIST <<< "$( $SSH_CMD "bash -lc 'set -a; . ~/.config/april/dr.env 2>/dev/null || true; echo \${DR_DATABASES:-april_eyewear_db april_shipment_db}'" )"
  trimmed=()
  for d in "${DB_LIST[@]}"; do
    case "$d" in april_*) trimmed+=("$d") ;; esac
  done
  DB_LIST=("${trimmed[@]}")
elif [ -n "$DB_ARG" ]; then
  DB_LIST=("$DB_ARG")
else
  DB_LIST=("$DEFAULT_DBS")
fi

echo "=============================================================================="
echo "⚠️  PERINGATAN: RESTORE DATABASE AKAN MENIMPA DATA SAAT INI!"
echo "   Target Server: ${VPS_USER}@${VPS_IP}:${VPS_PORT} (${TARGET_ENV})"
echo "   Source prefix: ${SOURCE_PREFIX}"
echo "   Database     : ${DB_LIST[*]}"
echo "   Sumber Backup: ${BACKUP_SOURCE}"
echo "=============================================================================="
read -r -p "Apakah Anda yakin ingin melanjutkan proses restore? (ketik 'YA' untuk konfirmasi): " CONFIRM
if [ "$CONFIRM" != "YA" ]; then
  echo "❌ Operasi dibatalkan oleh pengguna."
  exit 0
fi

# ── Resolve snapshot untuk tiap DB ────────────────────────────────────────────
declare -A SNAP_GZ SNAP_MF
for db in "${DB_LIST[@]}"; do
  if [ -f "$BACKUP_SOURCE" ]; then
    local_name="$(basename "$BACKUP_SOURCE")"
    remote="/tmp/backups/restore_${local_name}"
    $SSH_CMD "mkdir -p /tmp/backups"
    $SCP_CMD "$BACKUP_SOURCE" "${VPS_USER}@${VPS_IP}:${remote}"
    SNAP_GZ["$db"]="$remote"
    SNAP_MF["$db"]=""
    continue
  fi

  latest=""
  if [ "$BACKUP_SOURCE" = "latest" ]; then
    latest="$($SSH_CMD "rclone lsf --files-only 'r2:${BUCKET}/database/${SOURCE_PREFIX}/' --include '${db}_*.sql.gz' 2>/dev/null | sort | tail -1")"
    if [ -z "$latest" ] && [ "$TARGET_ENV" = "dev" ]; then
      latest="$($SSH_CMD "rclone lsf --files-only 'r2:${BUCKET}/database/' --include '${db}_*.sql.gz' 2>/dev/null | sort | tail -1")"
    fi
    if [ -z "$latest" ]; then
      echo "❌ Tidak ada snapshot ${db} di r2:${BUCKET}/database/${SOURCE_PREFIX}/" >&2
      exit 1
    fi
    remote_file="/tmp/backups/restore_${latest}"
    remote_mf="/tmp/backups/restore_${latest%.sql.gz}.manifest.json"
    $SSH_CMD "mkdir -p /tmp/backups && rclone copyto 'r2:${BUCKET}/database/${SOURCE_PREFIX}/${latest}' '${remote_file}' >/dev/null && rclone copyto 'r2:${BUCKET}/database/${SOURCE_PREFIX}/${latest%.sql.gz}.manifest.json' '${remote_mf}' >/dev/null 2>&1 || true"
    if ! $SSH_CMD "test -s '${remote_file}'"; then
      echo "❌ Gagal download snapshot ${latest} dari R2" >&2
      exit 1
    fi
    SNAP_GZ["$db"]="$remote_file"
    SNAP_MF["$db"]="$remote_mf"
  else
    # nama file spesifik di prefix
    latest="$BACKUP_SOURCE"
    remote_file="/tmp/backups/restore_${latest}"
    remote_mf="/tmp/backups/restore_${latest%.sql.gz}.manifest.json"
    $SSH_CMD "mkdir -p /tmp/backups && rclone copyto 'r2:${BUCKET}/database/${SOURCE_PREFIX}/${latest}' '${remote_file}' >/dev/null && rclone copyto 'r2:${BUCKET}/database/${SOURCE_PREFIX}/${latest%.sql.gz}.manifest.json' '${remote_mf}' >/dev/null 2>&1 || true"
    if ! $SSH_CMD "test -s '${remote_file}'"; then
      echo "❌ Snapshot ${latest} tidak ditemukan di r2:${BUCKET}/database/${SOURCE_PREFIX}/" >&2
      exit 1
    fi
    SNAP_GZ["$db"]="$remote_file"
    SNAP_MF["$db"]="$remote_mf"
  fi
done

# ── Restore di server ─────────────────────────────────────────────────────────
echo "🚀 Menjalankan restore di server..."
for db in "${DB_LIST[@]}"; do
  gz="${SNAP_GZ[$db]}"
  mf="${SNAP_MF[$db]}"
  echo "--> Restore ${db} dari ${gz}"

  $SSH_CMD "bash -s" -- "$db" "$gz" "$mf" <<'REMOTE'
set -euo pipefail
DB="$1"; GZ="$2"; MF="$3"

# verifikasi sha256 vs manifest bila manifest ada
if [ -n "$MF" ] && [ -s "$MF" ]; then
  want="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("sha256",""))' "$MF")"
  got="$(sha256sum "$GZ" | awk '{print $1}')"
  if [ -n "$want" ] && [ "$want" != "$got" ]; then
    echo "❌ Checksum snapshot tidak cocok (manifest=${want:0:12} file=${got:0:12})" >&2
    exit 1
  fi
fi
gzip -t "$GZ"

# catat app April yang tadinya online (standby: kosong -> jangan dinyalakan)
mapfile -t WAS_ONLINE < <(pm2 jlist 2>/dev/null | python3 -c 'import sys,json
try: d=json.load(sys.stdin)
except Exception: d=[]
print("\n".join(p.get("name","") for p in d if p.get("pm2_env",{}).get("status")=="online" and p.get("name","").startswith("april-")))' 2>/dev/null || true)

OWNER="$(sudo -n -u postgres psql -d postgres -Atc "select pg_get_userbyid(datdba) from pg_database where datname='${DB}'" 2>/dev/null || true)"
[ -n "$OWNER" ] || OWNER="postgres"
if [ "$(sudo -n -u postgres psql -d postgres -Atc "select 1 from pg_roles where rolname='${OWNER}'")" != "1" ]; then OWNER="postgres"; fi

echo "--> 1. Stop app April (hanya yang tadinya online: ${WAS_ONLINE[*]:-none})"
for app in "${WAS_ONLINE[@]}"; do
  [ -n "$app" ] && pm2 stop "$app" >/dev/null 2>&1 || true
done

echo "--> 2. Putuskan koneksi & buat ulang database (owner=${OWNER})"
sudo -n -u postgres psql -d postgres -q -c "select pg_terminate_backend(pid) from pg_stat_activity where datname='${DB}' and pid<>pg_backend_pid();" >/dev/null || true
sudo -n -u postgres dropdb --if-exists "$DB"
sudo -n -u postgres createdb -O "$OWNER" "$DB"

echo "--> 3. Restore dump (ON_ERROR_STOP=1, SET ROLE ${OWNER})"
{ printf 'SET ROLE "%s";\n' "$OWNER"; gunzip -c "$GZ"; } | sudo -n -u postgres psql -v ON_ERROR_STOP=1 -q -d "$DB" >/dev/null

echo "--> 4. Verifikasi jumlah tabel"
sudo -n -u postgres psql -Atc "select count(*) from information_schema.tables where table_schema='public'" "$DB"

echo "--> 5. Prisma migrate deploy (jika app terpasang)"
APP_DIR=""
case "$DB" in
  april_eyewear_db|april_dev_db) APP_DIR="/var/www/april-eyewear/april-eyewear-main-service"; [ -d "$APP_DIR" ] || APP_DIR="/var/www/april-eyewear-dev/april-eyewear-main-service" ;;
  april_shipment_db) APP_DIR="/var/www/april-eyewear/april-eyewear-shipment-service"; [ -d "$APP_DIR" ] || APP_DIR="/var/www/april-eyewear-dev/april-eyewear-shipment-service" ;;
esac
if [ -n "$APP_DIR" ] && [ -x "$APP_DIR/node_modules/.bin/prisma" ]; then
  (cd "$APP_DIR" && "$APP_DIR/node_modules/.bin/prisma" migrate deploy) || echo "⚠️ prisma migrate deploy gagal/dilewati"
fi

echo "--> 6. Nyalakan kembali app yang tadinya online"
if [ "${#WAS_ONLINE[@]}" -gt 0 ]; then
  for app in "${WAS_ONLINE[@]}"; do
    [ -n "$app" ] && pm2 restart "$app" --update-env >/dev/null 2>&1 || true
  done
  pm2 save >/dev/null 2>&1 || true
  sleep 5
  curl -s -m 8 http://127.0.0.1:3000/api/v1/health | head -c 240 || true
  echo ""
else
  echo "ℹ️ Tidak ada app April yang online sebelumnya (standby) — app tetap tidak dinyalakan."
fi
REMOTE
done

echo "=============================================================================="
echo "✅ RESTORE SELESAI untuk: ${DB_LIST[*]}"
echo "=============================================================================="
