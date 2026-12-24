#!/bin/bash
# ==============================================================================
# APRIL EYEWEAR - AUTOMATED RESTORE DRILL (DR SYSTEM)
#
# Mengambil snapshot terbaru dari Cloudflare R2 (semua source: prod-biznet &
# dr-tencent) untuk setiap DB, memverifikasi sha256 + manifest, me-restore ke
# database scratch, lalu membandingkan:
#   - jumlah tabel
#   - jumlah baris SEMUA tabel (dari manifest yang dibuat saat dump)
#   - jumlah & keberadaan migrasi Prisma terakhir
#   - prisma migrate status + smoke query Prisma Client (DB April)
# Database scratch selalu dihapus (trap EXIT). DB live tidak pernah disentuh.
#
# Cara pakai:
#   verify-restore.sh                          # semua source + semua DB
#   verify-restore.sh --source prod-biznet --db april_eyewear_db
#   verify-restore.sh --file /tmp/x.sql.gz --manifest /tmp/x.manifest.json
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

log() { echo "[$(date '+%F %T')] $*"; }

BUCKET="${DR_BUCKET:-${R2_BUCKET_BACKUP:-april-eyewear-backups}}"
SOURCES_STR="${DR_VERIFY_SOURCES:-prod-biznet dr-tencent}"
SOURCE_FILTER=""
DB_FILTER=""
FILE_OVERRIDE=""
MANIFEST_OVERRIDE=""
NO_NOTIFY=0
STATE_DIR="/home/ubuntu/.cache/april/dr"
STATE_FILE="$STATE_DIR/verify-restore.state"
TIMEOUT_CLI="${DR_VERIFY_TIMEOUT:-90}"

while [ $# -gt 0 ]; do
  case "$1" in
    --source) SOURCE_FILTER="${2:-}"; shift 2 ;;
    --db) DB_FILTER="${2:-}"; shift 2 ;;
    --file) FILE_OVERRIDE="${2:-}"; shift 2 ;;
    --manifest) MANIFEST_OVERRIDE="${2:-}"; shift 2 ;;
    --no-notify) NO_NOTIFY=1; shift ;;
    *) echo "Argumen tidak dikenal: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$STATE_DIR"
RUN_TS="$(date '+%F %T %Z')"
TMP_ROOT="$(mktemp -d)"
SCRATCH_DB=""
RESULTS_FILE="$(mktemp)"
FAIL_COUNT=0
PASS_COUNT=0

cleanup() {
  if [ -n "$SCRATCH_DB" ]; then
    sudo -n -u postgres psql -d postgres -q -c "select pg_terminate_backend(pid) from pg_stat_activity where datname='${SCRATCH_DB}' and pid<>pg_backend_pid();" >/dev/null 2>&1 || true
    sudo -n -u postgres dropdb --if-exists "$SCRATCH_DB" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_ROOT" "$RESULTS_FILE"
}
trap cleanup EXIT

owner_for() {
  local db="$1" pair k v
  for pair in ${DR_DB_OWNERS:-}; do
    k="${pair%%=*}"; v="${pair#*=}"
    if [ "$k" = "$db" ] && [ -n "$v" ]; then
      if [ "$(sudo -n -u postgres psql -Atc "select 1 from pg_roles where rolname='${v}'" 2>/dev/null)" = "1" ]; then
        echo "$v"; return
      fi
    fi
  done
  echo "postgres"
}

app_dir_for() {
  case "$1" in
    april_eyewear_db|april_dev_db)
      for d in /var/www/april-eyewear/april-eyewear-main-service /var/www/april-eyewear-dev/april-eyewear-main-service; do
        [ -d "$d" ] && { echo "$d"; return; }
      done ;;
    april_shipment_db)
      for d in /var/www/april-eyewear/april-eyewear-shipment-service /var/www/april-eyewear-dev/april-eyewear-shipment-service; do
        [ -d "$d" ] && { echo "$d"; return; }
      done ;;
  esac
}

record() { # source db file status message
  python3 - "$RESULTS_FILE" "$1" "$2" "$3" "$4" "$5" <<'PY'
import json, sys
path, src, db, f, status, msg = sys.argv[1:7]
with open(path, 'a', encoding='utf-8') as fh:
    fh.write(json.dumps({"source": src, "db": db, "file": f, "status": status, "message": msg}) + "\n")
PY
}

verify_one() { # source db gz manifest
  local source="$1" db="$2" gz="$3" mf="$4"
  local file; file="$(basename "$gz")"
  local scratch="restore_drill_$(printf '%s_%s_%s' "$source" "$db" "$$" | tr -c 'A-Za-z0-9_' '_')"
  SCRATCH_DB="$scratch"
  local owner; owner="$(owner_for "$db")"
  local msg="" ok=1

  log "== [${source}] ${db} — ${file} (owner=${owner}) =="

  if [ ! -s "$gz" ] || [ ! -s "$mf" ]; then
    msg="file snapshot/manifest tidak ada"
    ok=0
  fi

  if [ "$ok" = "1" ]; then
    local sha_local sha_manifest size_local size_manifest
    sha_local="$(sha256sum "$gz" | awk '{print $1}')"
    size_local="$(stat -c %s "$gz")"
    sha_manifest="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("sha256",""))' "$mf" 2>/dev/null)"
    size_manifest="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("compressed_bytes",0))' "$mf" 2>/dev/null)"
    if [ "$sha_local" != "$sha_manifest" ] || [ "$size_local" != "$size_manifest" ]; then
      msg="checksum/size tidak cocok (local=${sha_local:0:12}/${size_local} manifest=${sha_manifest:0:12}/${size_manifest})"
      ok=0
    fi
  fi

  if [ "$ok" = "1" ]; then
    sudo -n -u postgres psql -d postgres -q -c "select pg_terminate_backend(pid) from pg_stat_activity where datname='${scratch}' and pid<>pg_backend_pid();" >/dev/null 2>&1 || true
    sudo -n -u postgres dropdb --if-exists "$scratch" >/dev/null 2>&1 || true
    if ! sudo -n -u postgres createdb -O "$owner" "$scratch" >/dev/null 2>"${TMP_ROOT}/createdb.err"; then
      msg="createdb gagal: $(head -c 200 "${TMP_ROOT}/createdb.err")"
      ok=0
    fi
  fi

  if [ "$ok" = "1" ]; then
    local errf="${TMP_ROOT}/restore.err"
    if ! { printf 'SET ROLE "%s";\n' "$owner"; gunzip -c "$gz"; } | sudo -n -u postgres psql -v ON_ERROR_STOP=1 -q -d "$scratch" >/dev/null 2>"$errf"; then
      msg="restore psql gagal: $(grep -m1 -iE 'error|fatal' "$errf" | head -c 250)"
      ok=0
    fi
  fi

  if [ "$ok" = "1" ]; then
    local actual_tables expected_tables
    actual_tables="$(sudo -n -u postgres psql -Atc "select count(*) from information_schema.tables where table_schema='public'" "$scratch")"
    expected_tables="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("table_count",0))' "$mf")"
    if [ "$actual_tables" != "$expected_tables" ]; then
      msg="jumlah tabel beda (restored=${actual_tables} manifest=${expected_tables})"
      ok=0
    fi
  fi

  if [ "$ok" = "1" ]; then
    local sql_file="${TMP_ROOT}/rowcounts.sql" actual_file="${TMP_ROOT}/rowcounts.txt" cmp_out
    python3 - "$mf" > "$sql_file" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
for t in sorted(m.get("row_counts", {})):
    q = t.replace('"', '""')
    print(f'select \'T:{t}|\'||count(*) from public."{q}";')
if m.get("prisma_migrations_count") is not None:
    print("select 'MIGCOUNT|'||count(*) from public.\"_prisma_migrations\";")
PY
    if ! sudo -n -u postgres psql -At -v ON_ERROR_STOP=1 -d "$scratch" < "$sql_file" > "$actual_file" 2>"${TMP_ROOT}/counts.err"; then
      msg="query row count gagal: $(grep -m1 -iE 'error|fatal' "${TMP_ROOT}/counts.err" | head -c 250)"
      ok=0
    else
      cmp_out="$(python3 - "$mf" "$actual_file" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
actual = {}
mig_actual = None
for line in open(sys.argv[2]):
    line = line.rstrip('\n')
    if line.startswith('T:') and '|' in line:
        t, v = line[2:].split('|', 1)
        actual[t] = int(v)
    elif line.startswith('MIGCOUNT|'):
        mig_actual = int(line.split('|', 1)[1])
bad = []
for t, expected in m.get("row_counts", {}).items():
    got = actual.get(t)
    if got != int(expected):
        bad.append(f"{t}: restored={got} manifest={expected}")
if len(bad) > 5:
    print(f"{len(bad)} tabel beda rows, contoh: " + "; ".join(bad[:5]))
elif bad:
    print("row count beda: " + "; ".join(bad))
if m.get("prisma_migrations_count") is not None and mig_actual != int(m["prisma_migrations_count"]):
    print(f"_prisma_migrations beda: restored={mig_actual} manifest={m['prisma_migrations_count']}")
PY
)"
      if [ -n "$cmp_out" ]; then
        msg="$cmp_out"
        ok=0
      fi
    fi
  fi

  if [ "$ok" = "1" ]; then
    local mig_name mig_ok
    mig_name="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("prisma_latest_migration") or "")' "$mf")"
    if [ -n "$mig_name" ]; then
      mig_ok="$(sudo -n -u postgres psql -Atc "select count(*) from public.\"_prisma_migrations\" where migration_name='${mig_name//\'/\'\'}'" "$scratch" 2>/dev/null || echo 0)"
      if [ "${mig_ok:-0}" -lt 1 ]; then
        msg="migrasi terakhir '${mig_name}' tidak ditemukan di _prisma_migrations"
        ok=0
      fi
    fi
  fi

  # Prisma migrate status + smoke query (membuktikan aplikasi benar-benar bisa memakai DB hasil restore)
  if [ "$ok" = "1" ]; then
    local appdir app_env raw_url scratch_url out
    appdir="$(app_dir_for "$db")"
    if [ -n "$appdir" ] && [ -f "$appdir/.env" ] && command -v node >/dev/null 2>&1; then
      app_env="$appdir/.env"
      raw_url="$(grep -E '^DATABASE_URL=' "$app_env" | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")"
      scratch_url="$(python3 - "$raw_url" "$scratch" <<'PY'
import sys
from urllib.parse import urlsplit, urlunsplit
url, db = sys.argv[1], sys.argv[2]
p = urlsplit(url)
print(urlunsplit((p.scheme, p.netloc, "/" + db, p.query, p.fragment)))
PY
)"
      local prisma_bin="$appdir/node_modules/.bin/prisma"
      if [ ! -x "$prisma_bin" ]; then
        prisma_bin="$(command -v prisma 2>/dev/null || true)"
      fi
      if [ -z "$prisma_bin" ]; then
        out="prisma CLI tidak ditemukan"
        local rc=127
      else
        out="$(cd "$appdir" && timeout "$TIMEOUT_CLI" env DATABASE_URL="$scratch_url" "$prisma_bin" migrate status 2>&1)"
        local rc=$?
      fi
      if [ $rc -ne 0 ] || printf '%s' "$out" | grep -qiE 'failed|pending|drift|not found'; then
        msg="prisma migrate status gagal (rc=$rc): $(printf '%s' "$out" | tail -n 2 | tr '\n' ' ' | head -c 240)"
        ok=0
      fi

      if [ "$ok" = "1" ]; then
        local smoke_sql
        case "$db" in
          april_eyewear_db|april_dev_db) smoke_sql='select count(*)::int as c from "Product"' ;;
          april_shipment_db) smoke_sql='select count(*)::int as c from "ShipmentOrder"' ;;
          *) smoke_sql="" ;;
        esac
        if [ -n "$smoke_sql" ]; then
          out="$(cd "$appdir" && timeout "$TIMEOUT_CLI" env DATABASE_URL="$scratch_url" SMOKE_SQL="$smoke_sql" node -e '
const { PrismaClient } = require("@prisma/client");
const p = new PrismaClient();
p.$queryRawUnsafe(process.env.SMOKE_SQL)
  .then(async (r) => { console.log(JSON.stringify(r)); await p.$disconnect(); })
  .catch(async (e) => { console.error(e.message); await p.$disconnect(); process.exit(1); });
' 2>&1)"
          local rc2=$?
          if [ $rc2 -ne 0 ] || ! printf '%s' "$out" | grep -q '"c"'; then
            msg="prisma smoke query gagal (rc=$rc2): $(printf '%s' "$out" | tail -n 1 | head -c 240)"
            ok=0
          else
            log "   prisma smoke OK: ${out:0:120}"
          fi
        fi
      fi
    fi
  fi

  # cleanup scratch DB untuk snapshot ini
  sudo -n -u postgres psql -d postgres -q -c "select pg_terminate_backend(pid) from pg_stat_activity where datname='${scratch}' and pid<>pg_backend_pid();" >/dev/null 2>&1 || true
  sudo -n -u postgres dropdb --if-exists "$scratch" >/dev/null 2>&1 || true
  SCRATCH_DB=""

  if [ "$ok" = "1" ]; then
    PASS_COUNT=$((PASS_COUNT + 1))
    local size_h; size_h="$(du -h "$gz" | cut -f1)"
    log "PASS ${source}/${db} (${size_h})"
    record "$source" "$db" "$file" "PASS" "ok (${size_h})"
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
    log "FAIL ${source}/${db}: ${msg}"
    record "$source" "$db" "$file" "FAIL" "$msg"
  fi
}

download_and_verify() { # source db
  local src="$1" db="$2"
  local prefix="r2:${BUCKET}/database/${src}/"
  local latest
  latest="$(rclone lsf --files-only "$prefix" --include "${db}_*.sql.gz" 2>/dev/null | sort | tail -1)"
  if [ -z "$latest" ]; then
    FAIL_COUNT=$((FAIL_COUNT + 1))
    log "FAIL ${src}/${db}: tidak ada snapshot di ${prefix}"
    record "$src" "$db" "-" "FAIL" "tidak ada snapshot di ${prefix}"
    return
  fi
  local mf="${latest%.sql.gz}.manifest.json"
  local dir="${TMP_ROOT}/${src}_${db}"
  mkdir -p "$dir"
  if ! rclone copyto "${prefix}${latest}" "${dir}/${latest}" >/dev/null 2>&1 || ! rclone copyto "${prefix}${mf}" "${dir}/${mf}" >/dev/null 2>&1; then
    FAIL_COUNT=$((FAIL_COUNT + 1))
    log "FAIL ${src}/${db}: gagal download ${latest}/${mf} dari R2"
    record "$src" "$db" "$latest" "FAIL" "gagal download snapshot/manifest dari R2"
    return
  fi
  verify_one "$src" "$db" "${dir}/${latest}" "${dir}/${mf}"
}

if [ -n "$FILE_OVERRIDE" ]; then
  mf="${MANIFEST_OVERRIDE:-${FILE_OVERRIDE%.sql.gz}.manifest.json}"
  db="unknown"
  [ -f "$mf" ] && db="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("db","unknown"))' "$mf" 2>/dev/null || echo unknown)"
  verify_one "local-test" "$db" "$FILE_OVERRIDE" "$mf"
else
  for src in $SOURCES_STR; do
    [ -n "$SOURCE_FILTER" ] && [ "$src" != "$SOURCE_FILTER" ] && continue
    if ! rclone lsf --files-only "r2:${BUCKET}/database/${src}/" >/dev/null 2>&1; then
      FAIL_COUNT=$((FAIL_COUNT + 1))
      log "FAIL ${src}: prefix R2 tidak bisa diakses"
      record "$src" "-" "-" "FAIL" "prefix R2 tidak bisa diakses"
      continue
    fi
    dbs="$(rclone lsf --files-only "r2:${BUCKET}/database/${src}/" --include '*.sql.gz' 2>/dev/null \
      | sed -E 's/_[0-9]{8}_[0-9]{6}\.sql\.gz$//' | sort -u)"
    if [ -n "$DB_FILTER" ]; then
      dbs="$(printf '%s\n' "$dbs" | grep -x "$DB_FILTER" || true)"
      if [ -z "$dbs" ]; then
        # tetap uji dan laporkan gagal bila DB diminta tidak ada
        FAIL_COUNT=$((FAIL_COUNT + 1))
        log "FAIL ${src}: DB ${DB_FILTER} tidak ada di R2"
        record "$src" "$DB_FILTER" "-" "FAIL" "tidak ada snapshot DB ini di R2"
        continue
      fi
    fi
    if [ -z "$dbs" ]; then
      FAIL_COUNT=$((FAIL_COUNT + 1))
      log "FAIL ${src}: tidak ada snapshot DB di prefix"
      record "$src" "-" "-" "FAIL" "tidak ada snapshot di prefix"
      continue
    fi
    for db in $dbs; do
      download_and_verify "$src" "$db"
    done
  done
fi

OVERALL="PASS"
[ "$FAIL_COUNT" -gt 0 ] && OVERALL="FAIL"

# state JSON untuk monitor
python3 - "$STATE_FILE" "$RESULTS_FILE" "$OVERALL" "$RUN_TS" <<'PY'
import json, sys, time
state_file, results_file, overall, run_ts = sys.argv[1:5]
entries = []
for line in open(results_file):
    line = line.strip()
    if line:
        entries.append(json.loads(line))
state = {
    "last_run": int(time.time()),
    "last_run_iso": run_ts,
    "status": overall,
    "pass": sum(1 for e in entries if e["status"] == "PASS"),
    "fail": sum(1 for e in entries if e["status"] == "FAIL"),
    "entries": entries,
}
with open(state_file + ".tmp", "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
import os
os.replace(state_file + ".tmp", state_file)
PY

# notifikasi Discord
if [ "$NO_NOTIFY" -eq 0 ]; then
  msg="$(python3 - "$RESULTS_FILE" "$OVERALL" "$RUN_TS" "$(hostname)" <<'PY'
import json, sys
results, overall, run_ts, host = sys.argv[1:5]
entries = [json.loads(l) for l in open(results) if l.strip()]
lines = []
icon = "✅" if overall == "PASS" else "❌"
lines.append(f"{icon} *Restore Drill {overall}* — `{host}` ({run_ts})")
lines.append(f"PASS={sum(1 for e in entries if e['status']=='PASS')} FAIL={sum(1 for e in entries if e['status']=='FAIL')}")
for e in entries:
    if e["status"] == "PASS":
        lines.append(f"• ✅ {e['source']}/{e['db']} ({e['message']})")
    else:
        lines.append(f"• ❌ {e['source']}/{e['db']}: {e['message']}")
print("\n".join(lines))
PY
)"
  if command -v discord_notify >/dev/null 2>&1; then
    discord_notify "$msg" || log "peringatan: gagal kirim notifikasi Discord"
  fi
fi

log "SELESAI: ${OVERALL} (PASS=${PASS_COUNT}, FAIL=${FAIL_COUNT})"
[ "$FAIL_COUNT" -eq 0 ]
