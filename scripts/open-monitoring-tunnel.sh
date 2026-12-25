#!/bin/bash
# ==============================================================================
# APRIL EYEWEAR - BUKA SSH TUNNEL DASHBOARD MONITORING
# Membuka port lokal 8090 (Beszel) & 3001 (Uptime Kuma) melalui SSH ke prod.
# Semua dashboard hanya bind 127.0.0.1 di VPS; tidak ada domain publik.
#
# Cara pakai:
#   ./scripts/open-monitoring-tunnel.sh
#   MONITORING_SSH_KEY=/path/key.pem ./scripts/open-monitoring-tunnel.sh
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SSH_KEY="${MONITORING_SSH_KEY:-${SCRIPT_DIR}/AE-ID01-SSH-PROD.pem}"
SSH_HOST="${MONITORING_SSH_HOST:-ubuntu@103.197.191.124}"

if [ ! -f "${SSH_KEY}" ]; then
  echo "❌ SSH key tidak ditemukan: ${SSH_KEY}" >&2
  echo "   Set MONITORING_SSH_KEY atau letakkan key di scripts/AE-ID01-SSH-PROD.pem" >&2
  exit 1
fi

cat <<'INFO'
🔗 Membuka SSH tunnel monitoring:
   • Beszel Hub  : http://127.0.0.1:8090
   • Uptime Kuma : http://127.0.0.1:3001
Biarkan terminal ini tetap terbuka. Tekan Ctrl+C untuk menutup tunnel.
INFO

exec ssh -i "${SSH_KEY}" \
  -o ExitOnForwardFailure=yes \
  -o ServerAliveInterval=30 \
  -o ServerAliveCountMax=3 \
  -N \
  -L 127.0.0.1:8090:127.0.0.1:8090 \
  -L 127.0.0.1:3001:127.0.0.1:3001 \
  "${SSH_HOST}"
