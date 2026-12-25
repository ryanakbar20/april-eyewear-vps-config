#!/bin/bash
# ==============================================================================
# APRIL EYEWEAR - 1-CLICK REMOTE DEPLOYMENT SCRIPT
# Jalankan dari mesin lokal Anda (Mac / Linux):
# Cara pakai:
#   ./scripts/deploy.sh dev
#   ./scripts/deploy.sh prod
#
# Sumber env: Infisical (project "April Eyewear").
#  - Bootstrap kredensial machine identity: .infisical.env (lokal, gitignored)
#  - Konfigurasi infra:   <env>:/infra
#  - Env service (main):  <env>:/main-service
#  - Env service (ship):  <env>:/shipment-service
# ==============================================================================

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ROOT_DIR="$(cd "${CONFIG_DIR}/.." && pwd)"

# Pastikan Node & npm tersedia (nvm / Homebrew) agar proses build lokal dapat berjalan
export PATH="$HOME/.nvm/versions/node/$(ls "$HOME/.nvm/versions/node" 2>/dev/null | tail -n 1)/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

TARGET_ENV=${1:-"dev"}

# ==============================================================================
# Sumber konfigurasi: Infisical
# ==============================================================================
# shellcheck source=./infisical-lib.sh
. "${SCRIPT_DIR}/infisical-lib.sh"
infisical_login

echo "🔐 Menarik konfigurasi infra dari Infisical (env: ${TARGET_ENV}:/infra)..."
infisical_load_infra "${TARGET_ENV}"


if [ "$TARGET_ENV" = "prod" ]; then
  VPS_IP="${PROD_VPS_IP}"
  VPS_PORT="${PROD_VPS_PORT:-22}"
  VPS_USER="${PROD_VPS_USER:-ubuntu}"
  VPS_SSH_KEY="${PROD_VPS_SSH_KEY_PATH}"
  DEPLOY_DIR="${PROD_DEPLOY_DIR:-/var/www/april-eyewear}"
  ECOSYSTEM_FILE="prod/ecosystem.config.js"
  REMOTE_ECOSYSTEM="ecosystem.config.js"
elif [ "$TARGET_ENV" = "dev" ]; then
  VPS_IP="${DEV_VPS_IP}"
  VPS_PORT="${DEV_VPS_PORT:-22}"
  VPS_USER="${DEV_VPS_USER:-ubuntu}"
  VPS_SSH_KEY="${DEV_VPS_SSH_KEY_PATH}"
  DEPLOY_DIR="${DEV_DEPLOY_DIR:-/var/www/april-eyewear-dev}"
  ECOSYSTEM_FILE="dev/ecosystem.dev.config.js"
  REMOTE_ECOSYSTEM="ecosystem.dev.config.js"
else
  echo "❌ Lingkungan tidak valid: ${TARGET_ENV}. Gunakan 'prod' atau 'dev'."
  exit 1
fi

if [ -z "$VPS_IP" ]; then
  echo "❌ IP VPS untuk ${TARGET_ENV} belum diisi di Infisical (${TARGET_ENV}:/infra)!"
  exit 1
fi

# Resolusi path SSH Private Key
VPS_SSH_KEY="${VPS_SSH_KEY/#\~/$HOME}"
if [ -n "$VPS_SSH_KEY" ] && [[ "$VPS_SSH_KEY" != /* ]]; then
  VPS_SSH_KEY="${CONFIG_DIR}/${VPS_SSH_KEY}"
fi

# Fallback auto-detection jika file key tidak ditemukan
if [ -z "$VPS_SSH_KEY" ] || [ ! -f "$VPS_SSH_KEY" ]; then
  if [ -f "${CONFIG_DIR}/scripts/id_rsa.pem" ]; then
    VPS_SSH_KEY="${CONFIG_DIR}/scripts/id_rsa.pem"
  elif [ -f "${CONFIG_DIR}/id_rsa.pem" ]; then
    VPS_SSH_KEY="${CONFIG_DIR}/id_rsa.pem"
  fi
fi

SSH_KEY_OPT=""
if [ -n "$VPS_SSH_KEY" ] && [ -f "$VPS_SSH_KEY" ]; then
  chmod 600 "$VPS_SSH_KEY" 2>/dev/null || true
  SSH_KEY_OPT="-i ${VPS_SSH_KEY}"
fi

SSH_CMD="ssh -p ${VPS_PORT} ${SSH_KEY_OPT} ${VPS_USER}@${VPS_IP}"
RSYNC_SSH="ssh -p ${VPS_PORT} ${SSH_KEY_OPT}"
SCP_CMD="scp -P ${VPS_PORT} ${SSH_KEY_OPT}"

# ─── Node DR standby (dr-tencent) — untuk menyelaraskan migrasi DB standby ────
# Restore-drill memverifikasi snapshot kedua source terhadap daftar migrasi app aktif;
# karena itu setiap migrasi baru di node aktif juga harus diterapkan ke DB node standby.
DR_IP="${DR_VPS_IP:-43.133.149.147}"
DR_PORT="${DR_VPS_PORT:-22}"
DR_USER="${DR_VPS_USER:-ubuntu}"
DR_DEPLOY_DIR="${DR_STANDBY_DEPLOY_DIR:-/var/www/april-eyewear}"
DR_KEY="${DR_VPS_SSH_KEY_PATH:-}"
if [ -z "$DR_KEY" ]; then
  for candidate in "${CONFIG_DIR}/scripts/AE-ID02-SSH-PROD.pem" "${CONFIG_DIR}/scripts/id_rsa_dr.pem"; do
    if [ -f "$candidate" ]; then
      DR_KEY="$candidate"
      break
    fi
  done
fi
DR_KEY="${DR_KEY/#\~/$HOME}"
if [ -n "$DR_KEY" ] && [[ "$DR_KEY" != /* ]]; then
  DR_KEY="${CONFIG_DIR}/${DR_KEY}"
fi

sync_standby_migrations() {
  if [ -z "$DR_KEY" ] || [ ! -f "$DR_KEY" ]; then
    echo "⚠️  SSH key node DR standby tidak ditemukan (set DR_VPS_SSH_KEY_PATH). Migrasi DR dilewati."
    return 0
  fi
  chmod 600 "$DR_KEY" 2>/dev/null || true
  local dr_ssh_opts="-p ${DR_PORT} -i ${DR_KEY} -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10"
  local dr_ssh="ssh ${dr_ssh_opts} ${DR_USER}@${DR_IP}"
  local dr_rsync_ssh="ssh ${dr_ssh_opts}"

  if ! $dr_ssh "test -d '${DR_DEPLOY_DIR}/april-eyewear-main-service'" >/dev/null 2>&1; then
    echo "⚠️  App main-service tidak ditemukan di node DR standby (${DR_DEPLOY_DIR}). Sinkronisasi migrasi dilewati."
    return 0
  fi
  echo "   Sinkronisasi folder prisma/ → ${DR_USER}@${DR_IP}:${DR_DEPLOY_DIR}/april-eyewear-main-service/prisma/"
  if ! rsync -avz -e "${dr_rsync_ssh}" \
      --exclude 'node_modules' \
      "${ROOT_DIR}/april-eyewear-main-service/prisma/" \
      "${DR_USER}@${DR_IP}:${DR_DEPLOY_DIR}/april-eyewear-main-service/prisma/"; then
    echo "⚠️  Gagal rsync prisma/ ke node DR standby — jalankan manual (lihat docs/DR.md)."
    return 0
  fi
  if ! $dr_ssh << EOF
    set -e
    cd ${DR_DEPLOY_DIR}/april-eyewear-main-service
    if [ -x node_modules/.bin/prisma ]; then
      node_modules/.bin/prisma migrate deploy
      node_modules/.bin/prisma generate
    else
      npx --no-install prisma migrate deploy
      npx --no-install prisma generate
    fi
EOF
  then
    echo "⚠️  Migrasi Prisma di node DR standby gagal — cek manual (deploy prod tetap dilanjutkan)."
    return 0
  fi
  echo "✅ Migrasi Prisma node DR standby sinkron."
}

# ─── Sanity-check: pastikan dist di server benar-benar sama dengan lokal ───────
# Mendeteksi sync tak lengkap (rsync terputus, atau `dist` lokal terhapus saat build
# paralel menulis folder yang sama). Dijalankan SEBELUM reload PM2 supaya aplikasi
# tidak pernah di-restart dengan artefak yang bolong (pernah menyebabkan crash 502).
verify_dist_sync() {
  local label="$1" local_dir="$2" remote_dir="$3"
  local local_list remote_list

  local_list="$(mktemp)"
  remote_list="$(mktemp)"

  ( cd "${local_dir}" && find . -type f -name '*.js' ! -name '._*' | sort ) > "${local_list}"
  $SSH_CMD "cd '${remote_dir}' && find . -type f -name '*.js' ! -name '._*'" 2>/dev/null \
    | grep '^\./' | sort > "${remote_list}"

  if diff -q "${local_list}" "${remote_list}" >/dev/null; then
    echo "✅ ${label}: dist sinkron ($(wc -l < "${local_list}" | tr -d ' ') berkas .js)."
    rm -f "${local_list}" "${remote_list}"
    return 0
  fi

  echo "❌ ${label}: dist di server TIDAK sinkron dengan lokal — deploy dibatalkan sebelum reload."
  if [ -s "${local_list}" ]; then
    echo "   Berkas yang HILANG di server (maks 20):"
    comm -23 "${local_list}" "${remote_list}" | head -20 | sed 's/^/     /'
  fi
  if [ -s "${remote_list}" ]; then
    echo "   Berkas BERLEBIH di server (maks 20):"
    comm -13 "${local_list}" "${remote_list}" | head -20 | sed 's/^/     /'
  fi
  rm -f "${local_list}" "${remote_list}"
  return 1
}

echo "=============================================================================="
echo "🚀 Memulai Deployment April Eyewear [Target: ${TARGET_ENV}]"
echo "   Server:  ${VPS_USER}@${VPS_IP}:${VPS_PORT}"
[ -n "$VPS_SSH_KEY" ] && echo "   SSH Key: ${VPS_SSH_KEY}"
echo "   Path:    ${DEPLOY_DIR}"
echo "=============================================================================="

# 0. Sinkronisasi DNS Cloudflare Otomatis (Jika Kredensial Tersedia)
if [ -n "$CLOUDFLARE_API_TOKEN" ]; then
  echo "🌐 0. Memeriksa dan menyinkronkan DNS Cloudflare..."
  bash "${SCRIPT_DIR}/sync-cloudflare-dns.sh" "${TARGET_ENV}" || {
    echo "⚠️  Peringatan: Sinkronisasi DNS Cloudflare gagal, melanjutkan proses deployment aplikasi..."
  }
else
  echo "ℹ️  CLOUDFLARE_API_TOKEN tidak diatur di Infisical (/infra). Melewati sinkronisasi DNS otomatis."
fi

# 1. Build Main Service Secara Lokal
echo "🔨 1. Membangun Main Service secara lokal..."
cd "${ROOT_DIR}/april-eyewear-main-service"
npm ci
npm run build
npx prisma generate

# 2. Build Shipment Service Secara Lokal
echo "🔨 2. Membangun Shipment Service secara lokal..."
cd "${ROOT_DIR}/april-eyewear-shipment-service"
npm ci
npm run build

# 3. Pastikan Direktori Remote Tersedia & Permission Benar
echo "📁 3. Menyiapkan folder tujuan di VPS..."
$SSH_CMD "sudo mkdir -p ${DEPLOY_DIR} /var/log/pm2 && sudo chown -R ${VPS_USER}:${VPS_USER} ${DEPLOY_DIR} /var/log/pm2 && mkdir -p ${DEPLOY_DIR}/april-eyewear-main-service ${DEPLOY_DIR}/april-eyewear-shipment-service"

# 4. Sync Main Service Artifacts
echo "📤 4. Mengirim artefak Main Service ke VPS..."
rsync -avz -e "${RSYNC_SSH}" --delete \
  --exclude 'node_modules' \
  --exclude '.git' \
  "${ROOT_DIR}/april-eyewear-main-service/dist" \
  "${ROOT_DIR}/april-eyewear-main-service/package.json" \
  "${ROOT_DIR}/april-eyewear-main-service/package-lock.json" \
  "${ROOT_DIR}/april-eyewear-main-service/prisma" \
  $([ -d "${ROOT_DIR}/april-eyewear-main-service/scripts" ] && echo "${ROOT_DIR}/april-eyewear-main-service/scripts" || true) \
  "${VPS_USER}@${VPS_IP}:${DEPLOY_DIR}/april-eyewear-main-service/"

if ! verify_dist_sync "Main Service" "${ROOT_DIR}/april-eyewear-main-service/dist" "${DEPLOY_DIR}/april-eyewear-main-service/dist"; then
  echo "🛑 Deploy dihentikan: sinkronisasi artefak Main Service tidak lengkap. Coba jalankan ulang."
  exit 1
fi

# Render .env Main Service dari Infisical lalu unggah ke remote
echo "⚙️  Render .env Main Service dari Infisical (${TARGET_ENV}:/main-service)..."
TMP_MAIN_ENV="$(mktemp)"
bash "${SCRIPT_DIR}/infisical-export.sh" "${TARGET_ENV}" /main-service "${TMP_MAIN_ENV}"
$SCP_CMD "$TMP_MAIN_ENV" "${VPS_USER}@${VPS_IP}:${DEPLOY_DIR}/april-eyewear-main-service/.env"
rm -f "$TMP_MAIN_ENV"

# 5. Sync Shipment Service Artifacts
echo "📤 5. Mengirim artefak Shipment Service ke VPS..."
rsync -avz -e "${RSYNC_SSH}" --delete \
  --exclude 'node_modules' \
  --exclude '.git' \
  "${ROOT_DIR}/april-eyewear-shipment-service/dist" \
  "${ROOT_DIR}/april-eyewear-shipment-service/package.json" \
  "${ROOT_DIR}/april-eyewear-shipment-service/package-lock.json" \
  "${ROOT_DIR}/april-eyewear-shipment-service/prisma" \
  "${VPS_USER}@${VPS_IP}:${DEPLOY_DIR}/april-eyewear-shipment-service/"

if ! verify_dist_sync "Shipment Service" "${ROOT_DIR}/april-eyewear-shipment-service/dist" "${DEPLOY_DIR}/april-eyewear-shipment-service/dist"; then
  echo "🛑 Deploy dihentikan: sinkronisasi artefak Shipment Service tidak lengkap. Coba jalankan ulang."
  exit 1
fi

# Render .env Shipment Service dari Infisical lalu unggah ke remote
echo "⚙️  Render .env Shipment Service dari Infisical (${TARGET_ENV}:/shipment-service)..."
TMP_SHIP_ENV="$(mktemp)"
bash "${SCRIPT_DIR}/infisical-export.sh" "${TARGET_ENV}" /shipment-service "${TMP_SHIP_ENV}"
$SCP_CMD "$TMP_SHIP_ENV" "${VPS_USER}@${VPS_IP}:${DEPLOY_DIR}/april-eyewear-shipment-service/.env"
rm -f "$TMP_SHIP_ENV"

# 6. Kirim PM2 Ecosystem Config & Nginx Config
echo "📤 6. Mengirim file konfigurasi PM2..."
$SCP_CMD "${CONFIG_DIR}/${ECOSYSTEM_FILE}" "${VPS_USER}@${VPS_IP}:${DEPLOY_DIR}/${REMOTE_ECOSYSTEM}"

if [ "$TARGET_ENV" = "dev" ] && [ -f "${CONFIG_DIR}/dev/nginx-dev.conf" ]; then
  echo "🌐 Mengonfigurasi Nginx Reverse Proxy di server..."
  $SCP_CMD "${CONFIG_DIR}/dev/nginx-dev.conf" "${VPS_USER}@${VPS_IP}:/tmp/nginx-dev.conf"
  $SSH_CMD "sudo mv /tmp/nginx-dev.conf /etc/nginx/sites-available/dev-api.aprileyewear.com && sudo ln -sf /etc/nginx/sites-available/dev-api.aprileyewear.com /etc/nginx/sites-enabled/ && sudo rm -f /etc/nginx/sites-enabled/default && sudo nginx -t && sudo systemctl reload nginx"
fi

# 7. Eksekusi Remote: Install Dependencies, Migrate, & Reload PM2
echo "⚡ 7. Menginstal dependensi produksi, migrasi database & reload PM2 di server..."
$SSH_CMD << EOF
  set -e
  # Migrasi memakai riwayat di prisma/migrations ('migrate deploy'), bukan 'db push --accept-data-loss':
  # db push bisa menghapus kolom/tabel tanpa peringatan dan tidak punya jalan kembali.
  # Database yang sudah berisi data tapi belum punya tabel _prisma_migrations perlu di-baseline
  # sekali saja lewat scripts/baseline-migrations.sh.
  echo "--> Installing production dependencies & migrating Main Service..."
  cd ${DEPLOY_DIR}/april-eyewear-main-service
  npm install --omit=dev --no-audit --no-fund
  npx prisma generate
  npx prisma migrate deploy

  echo "--> Installing production dependencies & migrating Shipment Service..."
  cd ${DEPLOY_DIR}/april-eyewear-shipment-service
  npm install --omit=dev --no-audit --no-fund
  npx prisma generate
  npx prisma migrate deploy

  echo "--> Reloading PM2 services with zero downtime..."
  pm2 reload ${DEPLOY_DIR}/${REMOTE_ECOSYSTEM} --update-env || pm2 start ${DEPLOY_DIR}/${REMOTE_ECOSYSTEM}
  pm2 save
  echo "--> PM2 Status:"
  pm2 status
EOF

# 7b. Selaraskan migrasi Prisma ke node DR standby (khusus prod)
if [ "$TARGET_ENV" = "prod" ] && [ "${SKIP_DR_MIGRATE:-0}" != "1" ]; then
  echo "🔁 7b. Menyelaraskan migrasi Prisma ke node DR standby (${DR_IP})..."
  sync_standby_migrations || true
else
  echo "ℹ️  7b. Sinkronisasi migrasi DR standby dilewati (target=${TARGET_ENV} atau SKIP_DR_MIGRATE=1)."
fi

# 8. Pasang PM2 auto-recovery guard (cron tiap 2 menit)
#    Memulihkan layanan otomatis bila app PM2 mati (mis. setelah reboot) atau health check gagal.
echo "🛡️ 8. Memasang PM2 auto-recovery guard..."
$SCP_CMD "${SCRIPT_DIR}/pm2-guard.sh" "${VPS_USER}@${VPS_IP}:${DEPLOY_DIR}/pm2-guard.sh"

if [ "$TARGET_ENV" = "prod" ]; then
  GUARD_EXPECTED="april-main-service april-shipment-service"
else
  GUARD_EXPECTED="april-main-dev april-shipment-dev"
fi
GUARD_ENV="EXPECTED_APPS=\"${GUARD_EXPECTED}\" ECOSYSTEM=\"${DEPLOY_DIR}/${REMOTE_ECOSYSTEM}\" MAIN_URL=\"http://127.0.0.1:3000/api/v1/health\" SHIPMENT_URL=\"http://127.0.0.1:3002/\""
GUARD_CRON="*/2 * * * * ${GUARD_ENV} /home/${VPS_USER}/bin/pm2-guard.sh >> /home/${VPS_USER}/logs/pm2-guard.log 2>&1"

$SSH_CMD << EOF
  set -e
  mkdir -p /home/${VPS_USER}/bin /home/${VPS_USER}/logs
  install -m 0755 "${DEPLOY_DIR}/pm2-guard.sh" "/home/${VPS_USER}/bin/pm2-guard.sh"
  ( crontab -l 2>/dev/null | grep -v 'pm2-guard.sh' || true; echo '${GUARD_CRON}' ) | crontab -
  echo "--> Guard installed; cron:"
  crontab -l | grep 'pm2-guard.sh' || true
EOF

echo "=============================================================================="
echo "🩺 Memeriksa Status Layanan Pasca-Deploy..."
echo "=============================================================================="
sleep 3
$SSH_CMD "curl -s http://127.0.0.1:3000/api/v1/health || curl -s http://127.0.0.1:3000/ || true"
echo ""

echo "=============================================================================="
echo "✅ Deployment ke ${TARGET_ENV} Sukses Berjalan!"
echo "   Endpoint: http://${VPS_IP}/"
echo "=============================================================================="

if [ -f "${SCRIPT_DIR}/notify.sh" ]; then
  bash "${SCRIPT_DIR}/notify.sh" success "Deployment Berhasil [${TARGET_ENV}]" "Aplikasi April Eyewear (Main & Shipment) berhasil di-deploy ke ${VPS_IP} dan PM2 telah di-reload."
fi
