#!/bin/bash
# ==============================================================================
# APRIL EYEWEAR - CLOUDFLARE R2 HOUSEKEEPING (GFS RETENTION)
#
# Mengelola retensi backup di r2:<bucket>/database/ (semua source + legacy root).
# Hanya berjalan di node DR_ROLE=active (node standby skip).
#
# Kebijakan default (Konservatif GFS):
#   - simpan semua backup <= 7 hari
#   - 1 per hari untuk 30 hari terakhir
#   - 1 per minggu ISO untuk 12 minggu terakhir
#   - 1 per bulan untuk 12 bulan terakhir
#   - hard cap 60 file per stream (source + DB)
#   - selalu lindungi 2 file terbaru/stream + file terbaru per DB lintas source
#   - legacy root database/: simpan 1 terbaru per DB, sisanya dihapus
#
# Mode:
#   r2-housekeeping.sh --dry-run [--filter-source X] [--filter-db Y]
#   r2-housekeeping.sh --apply   [--filter-source X] [--filter-db Y]
#   r2-housekeeping.sh --report
#   r2-housekeeping.sh --test-prefix r2:<bucket>/database/_hk-test --apply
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
notify_safe() {
  if command -v discord_notify >/dev/null 2>&1; then
    discord_notify "$1" || log "peringatan: gagal kirim ke Discord"
  fi
}

MODE="dry-run"
SOURCE_FILTER=""
DB_FILTER=""
TEST_PREFIX=""
FORCE_ROLE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) MODE="dry-run"; shift ;;
    --apply) MODE="apply"; shift ;;
    --report) MODE="report"; shift ;;
    --filter-source) SOURCE_FILTER="${2:-}"; shift 2 ;;
    --filter-db) DB_FILTER="${2:-}"; shift 2 ;;
    --test-prefix) TEST_PREFIX="${2:-}"; FORCE_ROLE=1; shift 2 ;;
    --force-role) FORCE_ROLE=1; shift ;;
    *) echo "Argumen tidak dikenal: $1" >&2; exit 2 ;;
  esac
done

BUCKET="${DR_BUCKET:-${R2_BUCKET_BACKUP:-april-eyewear-backups}}"
BASE_PREFIX="${R2_DATABASE_PREFIX:-database}"
TARGET="${TEST_PREFIX:-r2:${BUCKET}/${BASE_PREFIX}}"
STATE_FILE="${HK_STATE_FILE:-/home/ubuntu/.cache/april/r2-housekeeping.state}"
LOG_DIR="${HK_LOG_DIR:-/home/ubuntu/logs}"
LOCK_FILE="${HK_LOCK_FILE:-/tmp/april-r2-housekeeping.lock}"

if [ "$FORCE_ROLE" -ne 1 ] && [ "${DR_ROLE:-active}" != "active" ]; then
  log "DR_ROLE=${DR_ROLE:-unset} bukan active -> housekeeping skip"
  exit 0
fi

mkdir -p "$LOG_DIR" "$(dirname "$STATE_FILE")"

# Lock internal (cron tidak perlu flock terpisah untuk script ini)
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  log "proses housekeeping lain masih berjalan -> skip"
  exit 0
fi

TMPDIR="$(mktemp -d)"
cleanup() { rm -rf "$TMPDIR"; }
trap cleanup EXIT

fail() { # message
  local msg="$1"
  log "GAGAL: $msg"
  if [ "$MODE" = "apply" ]; then
    python3 - "$STATE_FILE" "$msg" <<'PY'
import json, os, sys, time
path, msg = sys.argv[1], sys.argv[2]
state = {
    "last_run": int(time.time()),
    "last_run_iso": time.strftime("%Y-%m-%d %H:%M:%S %Z"),
    "status": "FAIL",
    "message": msg,
    "deleted": 0,
    "deleted_bytes": 0,
    "warnings": [],
}
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
os.replace(tmp, path)
PY
    notify_safe "❌ *R2 Housekeeping GAGAL* — \`${DR_SOURCE_ID:-$(hostname -s)}\`: ${msg}"
  fi
  exit 1
}

# Cek akses R2
if ! timeout 25 rclone lsd "r2:${BUCKET}" >/dev/null 2>&1; then
  fail "rclone tidak bisa mengakses r2:${BUCKET}"
fi

INVENTORY="$TMPDIR/inventory.json"
if ! timeout 120 rclone lsjson -R --files-only "$TARGET" > "$INVENTORY" 2>"$TMPDIR/list.err"; then
  fail "gagal list ${TARGET}: $(head -c 200 "$TMPDIR/list.err")"
fi
if ! python3 - "$INVENTORY" >/dev/null 2>&1 <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert isinstance(d, list)
PY
then
  fail "inventory JSON tidak valid dari ${TARGET}"
fi

PLAN="$TMPDIR/plan.json"
DELETES_TSV="$TMPDIR/deletes.tsv"
REPORT="$TMPDIR/report.txt"

HK_MODE="$MODE" \
HK_SOURCE_FILTER="$SOURCE_FILTER" \
HK_DB_FILTER="$DB_FILTER" \
HK_NOW="$(date +%s)" \
HK_KEEP_ALL_DAYS="${HK_KEEP_ALL_DAYS:-7}" \
HK_DAILY_DAYS="${HK_DAILY_DAYS:-30}" \
HK_WEEKLY_WEEKS="${HK_WEEKLY_WEEKS:-12}" \
HK_MONTHLY_MONTHS="${HK_MONTHLY_MONTHS:-12}" \
HK_MAX_PER_STREAM="${HK_MAX_PER_STREAM:-60}" \
HK_LEGACY_KEEP_PER_DB="${HK_LEGACY_KEEP_PER_DB:-1}" \
HK_ORPHAN_GRACE_DAYS="${HK_ORPHAN_GRACE_DAYS:-7}" \
HK_TARGET="$TARGET" \
HK_DELETES_TSV="$DELETES_TSV" \
python3 - "$INVENTORY" "$PLAN" "$REPORT" <<'PY'
import json, os, re, sys
from collections import defaultdict
from datetime import datetime

inv_path, plan_path, report_path = sys.argv[1:4]
entries = json.load(open(inv_path, encoding="utf-8"))
now = datetime.fromtimestamp(int(os.environ.get("HK_NOW", "0") or "0")) if os.environ.get("HK_NOW") else datetime.now()
keep_all = int(os.environ["HK_KEEP_ALL_DAYS"])
daily_days = int(os.environ["HK_DAILY_DAYS"])
weekly_weeks = int(os.environ["HK_WEEKLY_WEEKS"])
monthly_months = int(os.environ["HK_MONTHLY_MONTHS"])
max_per_stream = int(os.environ["HK_MAX_PER_STREAM"])
legacy_keep = int(os.environ["HK_LEGACY_KEEP_PER_DB"])
orphan_grace = int(os.environ["HK_ORPHAN_GRACE_DAYS"])
src_filter = os.environ.get("HK_SOURCE_FILTER", "")
db_filter = os.environ.get("HK_DB_FILTER", "")
target = os.environ.get("HK_TARGET", "")

backup_re = re.compile(r"^(.+)_(\d{8})_(\d{6})\.sql\.gz$")

def dt_parse(d, t):
    return datetime.strptime(d + t, "%Y%m%d%H%M%S")

# Collect paths & sizes
objects = {}
paths_by_dir = defaultdict(set)
for e in entries:
    p = (e.get("Path") or "").lstrip("/")
    if not p:
        continue
    objects[p] = int(e.get("Size") or 0)

manifest_bases = set()  # full rel path without .manifest.json
for p in objects:
    if p.endswith(".manifest.json"):
        manifest_bases.add(p[: -len(".manifest.json")])

# Partition files
streams = defaultdict(list)        # (source, db) -> [dict]
legacy = defaultdict(list)        # db -> [dict]
manifests = defaultdict(set)      # (kind, key) -> set of base names
other_files = []
orphan_manifests = []

for p, size in objects.items():
    parts = p.split("/")
    if p.endswith(".manifest.json"):
        continue  # handled via manifest pairing below

    if len(parts) == 1:
        kind = "legacy"
        name = parts[0]
        m = backup_re.match(name)
        if not m:
            other_files.append(p)
            continue
        db, d, t = m.group(1), m.group(2), m.group(3)
        if db_filter and db != db_filter:
            other_files.append(p)
            continue
        rec = {"path": p, "name": name, "db": db, "dt": dt_parse(d, t), "size": size}
        rec["has_manifest"] = (p[:-len(".sql.gz")] in manifest_bases)
        legacy[db].append(rec)
    elif len(parts) == 2:
        src, name = parts[0], parts[1]
        if src_filter and src != src_filter:
            other_files.append(p)
            continue
        m = backup_re.match(name)
        if not m:
            other_files.append(p)
            continue
        db, d, t = m.group(1), m.group(2), m.group(3)
        if db_filter and db != db_filter:
            other_files.append(p)
            continue
        rec = {"path": p, "name": name, "db": db, "dt": dt_parse(d, t), "size": size}
        rec["has_manifest"] = (p[:-len(".sql.gz")] in manifest_bases)
        streams[(src, db)].append(rec)
    else:
        other_files.append(p)

# Orphan manifests (manifest without gz counterpart) within our matched scope
for p in objects:
    if not p.endswith(".manifest.json"):
        continue
    base = p[: -len(".manifest.json")]
    gz = base + ".sql.gz"
    if gz in objects:
        continue
    parts = p.split("/")
    if len(parts) == 2:
        src, name = parts[0], parts[1]
        if (src_filter and src != src_filter):
            continue
        m = backup_re.match(name.replace(".manifest.json", ".sql.gz"))
        if not m:
            continue
        db = m.group(1)
        if db_filter and db != db_filter:
            continue
    elif len(parts) == 1:
        m = backup_re.match(parts[0].replace(".manifest.json", ".sql.gz"))
        if not m:
            continue
        if db_filter and m.group(1) != db_filter:
            continue
    else:
        continue
    orphan_manifests.append({"path": p, "size": objects[p], "reason": "orphan-manifest"})

def classify_stream(recs):
    """Return (keep_by_path, reason_by_path) following GFS + hard cap."""
    files = sorted(recs, key=lambda f: f["dt"], reverse=True)
    keep = {}
    # newest 2 always
    for f in files[:2]:
        keep[f["path"]] = "newest"
    for f in files:
        age = (now - f["dt"]).total_seconds() / 86400.0
        if age <= keep_all:
            keep.setdefault(f["path"], "recent")
    # daily newest per calendar day within window
    by_day = defaultdict(list)
    for f in files:
        age = (now - f["dt"]).total_seconds() / 86400.0
        if age <= daily_days:
            by_day[f["dt"].date()].append(f)
    for _, lst in by_day.items():
        nf = max(lst, key=lambda x: x["dt"])
        keep.setdefault(nf["path"], "daily")
    # weekly newest per ISO week within window
    by_week = defaultdict(list)
    for f in files:
        age = (now - f["dt"]).total_seconds() / 86400.0
        if age <= weekly_weeks * 7:
            by_week[f["dt"].isocalendar()[:2]].append(f)
    for _, lst in by_week.items():
        nf = max(lst, key=lambda x: x["dt"])
        keep.setdefault(nf["path"], "weekly")
    # monthly newest per calendar month within window
    by_month = defaultdict(list)
    for f in files:
        mb = (now.year - f["dt"].year) * 12 + (now.month - f["dt"].month)
        if 0 <= mb < monthly_months:
            by_month[(f["dt"].year, f["dt"].month)].append(f)
    for _, lst in by_month.items():
        nf = max(lst, key=lambda x: x["dt"])
        keep.setdefault(nf["path"], "monthly")
    # hard cap
    if len(keep) > max_per_stream:
        ordered = sorted(keep.keys(), key=lambda p: next(f["dt"] for f in files if f["path"] == p), reverse=True)
        trimmed = set(ordered[:max(2, max_per_stream)])
        keep = {p: keep[p] for p in keep if p in trimmed}

    reason = {}
    for f in files:
        if f["path"] in keep:
            reason[f["path"]] = keep[f["path"]]
        else:
            age = (now - f["dt"]).total_seconds() / 86400.0
            if not f["has_manifest"] and age <= orphan_grace:
                reason[f["path"]] = "no-manifest-grace"
                keep[f["path"]] = "no-manifest-grace"
            else:
                reason[f["path"]] = "retention" + ("-no-manifest" if not f["has_manifest"] else "")
    return keep, reason

warnings = []
deletes = []
keep_summary = []
streams_summary = []

# Classify all streams first
stream_keep = {}
stream_reason = {}
for key, recs in streams.items():
    keep, reason = classify_stream(recs)
    stream_keep[key] = keep
    stream_reason[key] = reason
    # warnings for kept files lacking manifest
    for f in recs:
        if f["path"] in keep and not f["has_manifest"]:
            warnings.append(f"{key[0]}/{key[1]}: kept without manifest ({f['name']})")

# Protect newest file per DB across all sources
newest_by_db = {}
for (src, db), recs in streams.items():
    if not recs:
        continue
    top = max(recs, key=lambda x: x["dt"])
    if db not in newest_by_db or top["dt"] > newest_by_db[db][0]["dt"]:
        newest_by_db[db] = (top, (src, db))
for db, (top, key) in newest_by_db.items():
    stream_keep[key][top["path"]] = "newest-db"
    stream_reason[key][top["path"]] = "newest-db"

# Safety + build delete lists per stream
for (src, db), recs in streams.items():
    key = (src, db)
    keep = stream_keep[key]
    reason = stream_reason[key]
    # ensure at least min(2, len(recs)) kept
    min_keep = min(2, len(recs))
    if len(keep) < min_keep:
        for f in sorted(recs, key=lambda x: x["dt"], reverse=True):
            if f["path"] not in keep:
                keep[f["path"]] = "safety-min"
                reason[f["path"]] = "safety-min"
                warnings.append(f"{src}/{db}: safety kept {f['name']}")
                if len(keep) >= min_keep:
                    break
    for f in sorted(recs, key=lambda x: x["dt"], reverse=True):
        if f["path"] in keep:
            continue
        deletes.append({"path": f["path"], "size": f["size"], "reason": reason[f["path"]]})
    kept = [f for f in recs if f["path"] in keep]
    deleted = [f for f in recs if f["path"] not in keep]
    streams_summary.append({
        "source": src, "db": db, "total": len(recs),
        "keep": len(kept), "delete": len(deleted),
        "keep_bytes": sum(f["size"] for f in kept),
        "delete_bytes": sum(f["size"] for f in deleted),
        "newest_kept": max(kept, key=lambda x: x["dt"])["name"] if kept else None,
        "oldest_kept": min(kept, key=lambda x: x["dt"])["name"] if kept else None,
    })
    keep_summary.extend([{"path": f["path"], "name": f["name"], "reason": keep[f["path"]]} for f in kept])

# Legacy root
legacy_summary = []
for db, recs in legacy.items():
    files = sorted(recs, key=lambda x: x["dt"], reverse=True)
    kept_n = 0
    for f in files:
        if kept_n < legacy_keep:
            keep_summary.append({"path": f["path"], "name": f["name"], "reason": "legacy-newest"})
            kept_n += 1
            if not f["has_manifest"]:
                warnings.append(f"legacy/{db}: kept without manifest ({f['name']})")
        else:
            deletes.append({"path": f["path"], "size": f["size"], "reason": "legacy-older"})
    kept = files[:legacy_keep]
    deleted = files[legacy_keep:]
    legacy_summary.append({
        "db": db, "total": len(files), "keep": len(kept), "delete": len(deleted),
        "keep_bytes": sum(f["size"] for f in kept),
        "delete_bytes": sum(f["size"] for f in deleted),
        "newest_kept": kept[0]["name"] if kept else None,
    })

# Manifest pairs for legacy: keep manifest for kept legacy gz, delete manifests for deleted legacy gz
kept_legacy_bases = {p[:-len(".sql.gz")] for p in [k["path"] for k in keep_summary] if p.endswith(".sql.gz")}
for p, size in objects.items():
    if not p.endswith(".manifest.json"):
        continue
    if "/" in p:
        continue  # source manifests handled with their gz (or orphan)
    base = p[: -len(".manifest.json")]
    if base in kept_legacy_bases:
        keep_summary.append({"path": p, "name": p, "reason": "legacy-manifest"})
    else:
        gz = base + ".sql.gz"
        if gz in objects and gz not in [d["path"] for d in deletes]:
            # manifest of a gz that was kept? (already covered above) else safety keep
            keep_summary.append({"path": p, "name": p, "reason": "safety-pair"})
        else:
            deletes.append({"path": p, "size": size, "reason": "legacy-manifest-old" if gz in objects else "legacy-orphan-manifest"})

# Orphan manifests (source dirs too)
for o in orphan_manifests:
    deletes.append(o)

# Manifest paired with source deletes are added separately
delete_paths = {d["path"] for d in deletes}
for p, size in objects.items():
    if not p.endswith(".manifest.json") or "/" not in p:
        continue
    base = p[: -len(".manifest.json")]
    gz = base + ".sql.gz"
    if gz in delete_paths and p not in delete_paths:
        deletes.append({"path": p, "size": size, "reason": "paired-manifest"})
        delete_paths.add(p)

# Safety: never delete a manifest if its gz is still kept
kept_paths = {k["path"] for k in keep_summary}
deletes = [d for d in deletes if not (d["path"].endswith(".manifest.json") and d["path"][:-len(".manifest.json")] + ".sql.gz" in kept_paths)]

# Dedupe path (satu objek hanya boleh muncul sekali di daftar hapus)
_seen = set()
_uniq = []
for d in deletes:
    if d["path"] in _seen:
        continue
    _seen.add(d["path"])
    _uniq.append(d)
deletes = _uniq

# Sort deletes: .sql.gz first then manifests (pair order)
deletes.sort(key=lambda d: (0 if d["path"].endswith(".sql.gz") else 1, d["path"]))

before_bytes = sum(objects.values())
before_objects = len(objects)
delete_bytes = sum(d["size"] for d in deletes)
delete_objects = len(deletes)
after_bytes = before_bytes - delete_bytes
after_objects = before_objects - delete_objects

plan = {
    "generated_at": now.strftime("%Y-%m-%d %H:%M:%S"),
    "target": target,
    "before_objects": before_objects,
    "before_bytes": before_bytes,
    "delete_objects": delete_objects,
    "delete_bytes": delete_bytes,
    "after_objects_est": after_objects,
    "after_bytes_est": after_bytes,
    "streams": streams_summary,
    "legacy": legacy_summary,
    "deletes": deletes,
    "warnings": warnings,
    "other_files": sorted(other_files),
}
with open(plan_path, "w", encoding="utf-8") as fh:
    json.dump(plan, fh, indent=2)

tsv_path = os.environ.get("HK_DELETES_TSV", "")
if tsv_path:
    with open(tsv_path, "w", encoding="utf-8") as fh:
        for d in deletes:
            fh.write(f"{d['path']}\t{d['size']}\t{d['reason']}\n")

lines = []
lines.append(f"R2 HOUSEKEEPING — target={target} — {now.strftime('%Y-%m-%d %H:%M:%S')}")
lines.append(f"Total sebelum : {before_objects} objek, {before_bytes/1048576:.2f} MB")
lines.append(f"Rencana hapus : {delete_objects} objek, {delete_bytes/1048576:.2f} MB")
lines.append(f"Estimasi sisa : {after_objects} objek, {after_bytes/1048576:.2f} MB")
lines.append("")
lines.append("Per stream (source/DB):")
for s in sorted(streams_summary, key=lambda x: (x["source"], x["db"])):
    lines.append(f"  {s['source']}/{s['db']}: total={s['total']} keep={s['keep']} delete={s['delete']} (hapus {s['delete_bytes']/1024:.1f} KB)")
lines.append("Legacy root:")
for l in sorted(legacy_summary, key=lambda x: x["db"]):
    lines.append(f"  {l['db']}: total={l['total']} keep={l['keep']} delete={l['delete']} keep_newest={l['newest_kept']}")
if warnings:
    lines.append("")
    lines.append("Warnings:")
    for w in warnings:
        lines.append(f"  ! {w}")
if deletes:
    lines.append("")
    lines.append("Akan dihapus:")
    for d in deletes:
        lines.append(f"  - {d['path']} ({d['size']/1024:.1f} KB) [{d['reason']}]")
else:
    lines.append("")
    lines.append("Tidak ada objek yang perlu dihapus.")
with open(report_path, "w", encoding="utf-8") as fh:
    fh.write("\n".join(lines) + "\n")
PY

if [ "$MODE" = "report" ]; then
  cat "$REPORT"
  log "mode report: tidak ada perubahan"
  exit 0
fi

cat "$REPORT"

if [ "$MODE" != "apply" ]; then
  log "mode dry-run: tidak ada objek dihapus"
  exit 0
fi

# ── Eksekusi hapus ────────────────────────────────────────────────────────────
AUDIT="$LOG_DIR/housekeeping-deleted-$(date +%Y%m%d_%H%M%S).txt"
: > "$AUDIT"; chmod 600 "$AUDIT" 2>/dev/null || true

deleted=0
failed=0
deleted_bytes=0
while IFS=$'\t' read -r rel sz reason; do
  [ -n "$rel" ] || continue
  ok_del=0
  for attempt in 1 2 3; do
    if timeout 60 rclone deletefile "${TARGET}/${rel}" >/dev/null 2>"$TMPDIR/del.err"; then
      ok_del=1
      break
    fi
    sleep "$attempt"
  done
  if [ "$ok_del" = "1" ]; then
    echo "DELETED ${rel} (${sz} bytes) [${reason}]" >> "$AUDIT"
    deleted=$((deleted + 1))
    deleted_bytes=$((deleted_bytes + sz))
    log "DELETE ${rel} (${sz} bytes) [${reason}]"
  else
    echo "FAIL ${rel}: $(head -c 200 "$TMPDIR/del.err")" >> "$AUDIT"
    failed=$((failed + 1))
    log "GAGAL DELETE ${rel}: $(head -c 200 "$TMPDIR/del.err")"
  fi
done < "$DELETES_TSV"

# ── Inventory pasca-hapus + verifikasi key terlindungi ───────────────────────
POST_INV="$TMPDIR/post.json"
if timeout 120 rclone lsjson -R --files-only "$TARGET" > "$POST_INV" 2>/dev/null; then
  HK_BUCKET_WARN_BYTES="${HK_BUCKET_WARN_BYTES:-2147483648}" \
  python3 - "$PLAN" "$POST_INV" "$STATE_FILE" "$deleted" "$deleted_bytes" "$failed" "$(date +%s)" "$(hostname -s)" <<'PY'
import json, os, sys, time
plan_path, post_path, state_path, deleted, deleted_bytes, failed, now, host = sys.argv[1:9]
plan = json.load(open(plan_path, encoding="utf-8"))
post = json.load(open(post_path, encoding="utf-8"))
post_map = {(e.get("Path") or "").lstrip("/"): int(e.get("Size") or 0) for e in post if e.get("Path")}
after_objects = len(post_map)
after_bytes = sum(post_map.values())
kept_missing = []
kept_paths = set()
# A key was protected if it exists in plan deletes? We only know removed paths; verify surviving stream latest via recomputation not kept list stored; use plan streams newest kept name match any path
for s in plan.get("streams", []):
    nk = s.get("newest_kept")
    if nk:
        candidate = f"{s['source']}/{nk}"
        if candidate not in post_map:
            kept_missing.append(candidate)
for l in plan.get("legacy", []):
    nk = l.get("newest_kept")
    if nk and nk not in post_map:
        kept_missing.append(nk)
failed_i = int(failed)
deleted_i = int(deleted)
status = "FAIL" if failed_i > 0 or kept_missing else "PASS"
warnings = plan.get("warnings", [])
if kept_missing:
    warnings.append("Protected keys hilang setelah hapus: " + ", ".join(kept_missing[:5]))
state = {
    "last_run": int(now),
    "last_run_iso": time.strftime("%Y-%m-%d %H:%M:%S %Z"),
    "host": host,
    "status": status,
    "target": plan.get("target"),
    "before_objects": plan.get("before_objects"),
    "before_bytes": plan.get("before_bytes"),
    "delete_objects_planned": plan.get("delete_objects"),
    "delete_bytes_planned": plan.get("delete_bytes"),
    "deleted": deleted_i,
    "deleted_bytes": int(deleted_bytes),
    "failed": failed_i,
    "after_objects": after_objects,
    "after_bytes": after_bytes,
    "warnings": warnings,
}
warn_bytes = int(os.environ.get("HK_BUCKET_WARN_BYTES", "2147483648"))
state["over_threshold"] = after_bytes > warn_bytes
tmp = state_path + ".tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
os.replace(tmp, state_path)
PY
  STATE_JSON="$(cat "$STATE_FILE")"
else
  fail "gagal inventory pasca-hapus (deleted=${deleted}, failed=${failed})"
fi

STATE_STATUS="$(printf '%s' "$STATE_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("status","FAIL"))')"
AFTER_OBJ="$(printf '%s' "$STATE_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("after_objects",0))')"
AFTER_BYTES="$(printf '%s' "$STATE_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("after_bytes",0))')"
OVER="$(printf '%s' "$STATE_JSON" | python3 -c 'import json,sys; print(1 if json.load(sys.stdin).get("over_threshold") else 0)')"
WARN_COUNT="$(printf '%s' "$STATE_JSON" | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("warnings",[])))')"
WARN_BYTES="${HK_BUCKET_WARN_BYTES:-2147483648}"

log "selesai: status=${STATE_STATUS} deleted=${deleted} (${deleted_bytes} bytes) failed=${failed} after=${AFTER_OBJ} objek/${AFTER_BYTES} bytes"

# Notifikasi Discord
if [ "$STATE_STATUS" != "PASS" ]; then
  notify_safe "❌ *R2 Housekeeping GAGAL/PARTIAL* — \`${DR_SOURCE_ID:-$(hostname -s)}\`: deleted=${deleted} failed=${failed}; cek /home/ubuntu/logs/r2-housekeeping.log"
  exit 1
fi
if [ "$deleted" -gt 0 ] || [ "$WARN_COUNT" -gt 0 ] || [ "$OVER" -eq 1 ]; then
  MSG="🧹 *R2 Housekeeping* — \`${DR_SOURCE_ID:-$(hostname -s)}\` ($(date '+%F %T %Z'))
Dihapus: ${deleted} objek, ${deleted_bytes} bytes
Sisa: ${AFTER_OBJ} objek, $((AFTER_BYTES/1048576)) MB"
  [ "$WARN_COUNT" -gt 0 ] && MSG="${MSG}
Warnings: ${WARN_COUNT} (lihat r2-housekeeping.log)"
  [ "$OVER" -eq 1 ] && MSG="${MSG}
⚠️ Ukuran bucket > batas ${HK_BUCKET_WARN_BYTES:-2147483648} bytes"
  notify_safe "$MSG"
fi
[ "$failed" -eq 0 ]
