#!/bin/bash
# ==============================================================================
# APRIL EYEWEAR - SERVER-SIDE DATABASE BACKUP (DR SYSTEM)
#
# Berjalan DI DALAM VPS lewat cron (03:00 & 15:00 WIB).
# Per DB:
#   pg_dump --no-owner --no-privileges -> normalisasi PG16/PG18 -> validasi isi
#   -> gzip + sha256 + manifest JSON (table count, row count semua tabel,
#      pruning Prisma migrations) -> upload R2 prefix source -> verifikasi baca
#      ulang dari R2 (sha256) -> retensi 30 hari + arsip bulanan tanggal 1.
#
# Konfigurasi: /home/ubuntu/.config/april/dr.env & notify.env (chmod 600)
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
if [ -f "$NOTIFY_LIB" ]; then
  # shellcheck disable=SC1090
  . "$NOTIFY_LIB"
fi
notify() {
  if command -v discord_notify >/dev/null 2>&1; then
    discord_notify "$1" || true
  else
    echo "[notify] $1" >&2
  fi
}

log() { echo "[$(date '+%F %T')] $*"; }

BUCKET="${DR_BUCKET:-${R2_BUCKET_BACKUP:-april-eyewear-backups}}"
SOURCE_ID="${DR_SOURCE_ID:-$(hostname -s)}"
RETENTION_DAYS="${DR_RETENTION_DAYS:-30}"
MONTHLY_KEEP="${DR_MONTHLY_KEEP:-12}"
LOCAL_KEEP="${DR_LOCAL_KEEP:-3}"
WORK_DIR="${DR_WORK_DIR:-/tmp/backups}/$SOURCE_ID"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
PG_DUMP_VERSION="$(pg_dump --version 2>/dev/null | head -1 || echo unknown)"

mkdir -p "$WORK_DIR"

# ── Daftar database ────────────────────────────────────────────────────────────
databases=()
if [ -n "${DR_DATABASES:-}" ]; then
  read -r -a databases <<< "$DR_DATABASES"
else
  # Fallback: deteksi dari DATABASE_URL service yang ter-deploy
  for envfile in /var/www/april-eyewear*/april-eyewear-*/.env; do
    [ -f "$envfile" ] || continue
    url="$(grep -E '^DATABASE_URL=' "$envfile" | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")"
    [ -n "$url" ] || continue
    db="${url%%\?*}"; db="${db##*/}"
    [ -n "$db" ] && databases+=("$db")
  done
fi

filtered=()
for db in "${databases[@]}"; do
  case "$db" in
    ""|postgres|template0|template1|restore_drill_*|*_pre_*|*_merge[0-9]*|april_old_snapshot) continue ;;
  esac
  filtered+=("$db")
done
if [ "${#filtered[@]}" -gt 0 ]; then
  mapfile -t databases < <(printf '%s\n' "${filtered[@]}" | sort -u)
else
  log "GAGAL: daftar database kosong (DR_DATABASES / deteksi .env gagal)"
  notify "❌ *Backup DB GAGAL* di \`${SOURCE_ID}\`: daftar database kosong. Cek /home/ubuntu/.config/april/dr.env"
  exit 1
fi

if ! rclone listremotes 2>/dev/null | grep -q '^r2:'; then
  log "GAGAL: remote rclone 'r2:' tidak dikonfigurasi"
  notify "❌ *Backup DB GAGAL* di \`${SOURCE_ID}\`: remote rclone \`r2:\` tidak ada."
  exit 1
fi

failed=0
failed_list=""
summary=""

for db in "${databases[@]}"; do
  log "dump ${db}..."
  raw="$(mktemp)"
  manifest_tmp="$(mktemp)"
  file="${db}_${TIMESTAMP}.sql.gz"
  gz="${WORK_DIR}/${file}"
  mf="${WORK_DIR}/${file%.sql.gz}.manifest.json"

  # 1) dump + normalisasi kompatibilitas PG16/PG18
  sudo -n -u postgres pg_dump --no-owner --no-privileges "$db" 2>"${raw}.err" \
    | sed -E -e '/^SET transaction_timeout /d' -e '/^\\(un)?restrict /d' > "$raw"
  dump_rc=${PIPESTATUS[0]}
  if [ "$dump_rc" -ne 0 ] || [ ! -s "$raw" ]; then
    log "GAGAL dump ${db}: $(head -c 300 "${raw}.err" 2>/dev/null)"
    failed=1; failed_list="${failed_list}${db}(dump) "
    rm -f "$raw" "${raw}.err" "$gz" "$mf" "$manifest_tmp"
    continue
  fi

  # 2) validasi isi dump
  if ! grep -q '^CREATE TABLE' "$raw" || ! tail -n 30 "$raw" | grep -q -- 'PostgreSQL database dump complete'; then
    log "GAGAL validasi dump ${db}: tidak ada CREATE TABLE atau footer dump tidak lengkap"
    failed=1; failed_list="${failed_list}${db}(validasi) "
    rm -f "$raw" "${raw}.err" "$gz" "$mf" "$manifest_tmp"
    continue
  fi

  # 3) gzip + sha256
  if ! gzip -c "$raw" > "$gz" || ! gzip -t "$gz"; then
    log "GAGAL gzip ${db}"
    failed=1; failed_list="${failed_list}${db}(gzip) "
    rm -f "$raw" "${raw}.err" "$gz" "$mf" "$manifest_tmp"
    continue
  fi
  sha="$(sha256sum "$gz" | awk '{print $1}')"
  comp_bytes="$(stat -c %s "$gz")"
  uncomp_bytes="$(stat -c %s "$raw")"
  size_h="$(du -h "$gz" | cut -f1)"

  # 4) manifest dari isi dump (bebas race dengan DB live)
  if ! python3 - "$raw" "$mf" "$SOURCE_ID" "$db" "$TIMESTAMP" "$file" "$comp_bytes" "$uncomp_bytes" "$sha" "$PG_DUMP_VERSION" <<'PY'
import json, re, sys

raw_path, mf_path, source, db, ts, fname, comp, uncomp, sha, pgver = sys.argv[1:11]
tables = set()
row_counts = {}
mig_count = None
mig_latest = None

create_re = re.compile(r'^CREATE TABLE public\.')
copy_re = re.compile(r'^COPY public\.(?:"([^"]+)"|([A-Za-z0-9_]+)) \((.*)\) FROM stdin;$')

cur_table = None
mig_name_idx = None
mig_fin_idx = None

with open(raw_path, 'r', encoding='utf-8', errors='replace') as fh:
    for line in fh:
        if cur_table is not None:
            if line.rstrip('\n') == r'\.':
                cur_table = None
                mig_name_idx = None
                mig_fin_idx = None
                continue
            row_counts[cur_table] = row_counts.get(cur_table, 0) + 1
            if cur_table == '_prisma_migrations' and mig_name_idx is not None:
                parts = line.rstrip('\n').split('\t')
                name = parts[mig_name_idx] if mig_name_idx < len(parts) else ''
                fin = parts[mig_fin_idx] if (mig_fin_idx is not None and mig_fin_idx < len(parts)) else ''
                if fin == r'\N' or fin == '':
                    fin = None
                if name and name != r'\N':
                    if mig_latest is None or (fin and fin > mig_latest[0]):
                        mig_latest = (fin or '', name)
            continue

        if create_re.match(line):
            tables.add(line.split('public.', 1)[1].split(' ', 1)[0].strip('"'))
            continue

        m = copy_re.match(line.rstrip('\n'))
        if m:
            t = m.group(1) or m.group(2)
            cols = [c.strip().strip('"') for c in m.group(3).split(',')]
            cur_table = t
            row_counts.setdefault(t, 0)
            if t == '_prisma_migrations':
                if 'migration_name' in cols:
                    mig_name_idx = cols.index('migration_name')
                if 'finished_at' in cols:
                    mig_fin_idx = cols.index('finished_at')
            continue

if '_prisma_migrations' in row_counts:
    mig_count = row_counts['_prisma_migrations']

manifest = {
    "source": source,
    "db": db,
    "timestamp": ts,
    "file": fname,
    "compressed_bytes": int(comp),
    "uncompressed_bytes": int(uncomp),
    "sha256": sha,
    "pg_dump_version": pgver,
    "table_count": len(tables),
    "row_counts": row_counts,
    "prisma_migrations_count": mig_count,
    "prisma_latest_migration": (mig_latest[1] if mig_latest else None),
}
with open(mf_path, 'w', encoding='utf-8') as out:
    json.dump(manifest, out, indent=2, sort_keys=True)
print(f"tables={manifest['table_count']} rows_total={sum(row_counts.values())} mig={mig_count}")
PY
  then
    log "GAGAL membuat manifest ${db}"
    failed=1; failed_list="${failed_list}${db}(manifest) "
    rm -f "$raw" "${raw}.err" "$gz" "$mf" "$manifest_tmp"
    continue
  fi
  rm -f "$raw" "${raw}.err" "$manifest_tmp"

  # 5) upload ke prefix source: manifest lebih dulu, lalu .sql.gz
  #    (monitor hanya menilai pasangan lengkap; urutan ini menutup celah race)
  #    Retry 3x untuk error transien R2 (mis. HTTP 501/5xx).
  remote_dir="r2:${BUCKET}/database/${SOURCE_ID}/"
  upload_ok=0
  for attempt in 1 2 3; do
    if rclone copy "$mf" "$remote_dir" 2>/dev/null && rclone copy "$gz" "$remote_dir" 2>/dev/null; then
      upload_ok=1
      break
    fi
    sleep "$attempt"
  done
  if [ "$upload_ok" != "1" ]; then
    log "GAGAL upload ${db} ke ${remote_dir}"
    failed=1; failed_list="${failed_list}${db}(upload) "
    continue
  fi

  # 6) verifikasi R2: baca ulang gz dan cek sha256 + manifest parseable (retry transien)
  remote_ok=0
  remote_sha=""
  for attempt in 1 2 3; do
    remote_sha="$(rclone cat "${remote_dir}${file}" 2>/dev/null | sha256sum | awk '{print $1}')"
    if [ "$remote_sha" = "$sha" ] && rclone cat "${remote_dir}${file%.sql.gz}.manifest.json" 2>/dev/null | python3 -c 'import json,sys; json.load(sys.stdin)' >/dev/null 2>&1; then
      remote_ok=1
      break
    fi
    sleep "$attempt"
  done
  if [ "$remote_ok" != "1" ]; then
    log "GAGAL verifikasi remote ${db}: local_sha=${sha} remote_sha=${remote_sha}"
    failed=1; failed_list="${failed_list}${db}(verifikasi-r2) "
    continue
  fi

  key_summary="$(python3 - "$mf" "$db" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
db = sys.argv[2]
rc = m["row_counts"]
keys = {
  "april_eyewear_db": ["Order", "User", "Product"],
  "april_shipment_db": ["ShipmentOrder", "ShippingArea"],
}.get(db, [])
print(" ".join(f"{k}={rc.get(k, '?')}" for k in keys))
PY
)"
  log "  -> ${file} (${size_h}) sha256=${sha:0:12} tables=${key_summary:-ok} terverifikasi di R2"
  summary="${summary}
• ${db}: ${file} (${size_h})${key_summary:+ — ${key_summary}}"

  # 7) retensi lokal
  ls -t "${WORK_DIR}/${db}"_*.sql.gz 2>/dev/null | tail -n +$((LOCAL_KEEP + 1)) | while read -r old; do
    [ -n "$old" ] || continue
    rm -f "$old" "${old%.sql.gz}.manifest.json"
  done
done

# 8) retensi R2 dipusatkan di r2-housekeeping.sh (node active), agar tidak ada aturan ganda.

# 9) notifikasi
if [ "$failed" -eq 0 ]; then
  log "backup selesai: ${databases[*]}"
  notify "✅ *Backup DB Sukses* — \`${SOURCE_ID}\` ($(date '+%F %T %Z'))${summary}"
  exit 0
else
  log "backup selesai DENGAN ERROR: ${failed_list}"
  notify "❌ *Backup DB GAGAL* — \`${SOURCE_ID}\` ($(date '+%F %T %Z')): ${failed_list}. Cek /home/ubuntu/logs/db-backup.log${summary}"
  exit 1
fi
