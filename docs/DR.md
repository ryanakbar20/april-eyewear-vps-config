# Disaster Recovery (DR) — 2 Node VPS

Sistem DR seragam untuk dua node:

| Node | IP | `DR_SOURCE_ID` | `DR_ROLE` | Aplikasi |
| :--- | :--- | :--- | :--- | :--- |
| VPS Prod (Biznet) | `103.197.191.124` | `prod-biznet` | `standby` *(selama DR)* | Standby; app April dimatikan agar tidak split-brain |
| VPS DR (Tencent) | `43.133.149.147` | `dr-tencent` | `active` | Melayani `api.aprileyewear.com` |

Target: **RPO ≤ 12 jam**, **RTO ≤ 30 menit**.

## 1. Yang terpasang di kedua VPS

Script di `/home/ubuntu/bin/` (identik, diverifikasi sha256 lewat `dr-status.sh`):
- `db-backup.sh` — backup database ke R2
- `verify-restore.sh` — restore drill otomatis ke database scratch
- `uptime-check.sh` — health check layanan + resource + sertifikat
- `dr-monitor.sh` — cek kesegaran snapshot & hasil restore drill
- `pm2-guard.sh` — auto-recovery PM2 (role-aware: standby tidak menyalakan app)
- `notify-discord.sh` — helper alert Discord (JSON-safe, retry)

Konfigurasi (chmod 600):
- `/home/ubuntu/.config/rclone/rclone.conf` — kredensial R2
- `/home/ubuntu/.config/april/notify.env` — `DISCORD_WEBHOOK_URL`
- `/home/ubuntu/.config/april/dr.env` — `DR_SOURCE_ID`, `DR_ROLE`, `DR_BUCKET`, `DR_DATABASES`, `DR_DB_OWNERS`, `DR_EXPECTED_SNAPSHOTS`, retensi, threshold

Cron (`# BEGIN APRIL DR` di `crontab -l`):
```
0 3,15 * * *  db-backup.sh        # backup 2x sehari (03:00 & 15:00 WIB)
0 4,16 * * *  verify-restore.sh    # restore drill tiap siklus backup
*/5 * * * *   uptime-check.sh
5,35 * * * *  dr-monitor.sh      # offset 5 menit dari backup/drill/housekeeping
*/2 * * * *   pm2-guard.sh
```
Semua dibungkus `flock -n` untuk mencegah penumpukan proses. Log di `/home/ubuntu/logs/`, dirotasi oleh `/etc/logrotate.d/april-dr` (harian, 14 hari, compress).

## 2. Layout Cloudflare R2

Bucket: `april-eyewear-backups` (dari Infisical `prod:/infra`).

```
database/
  prod-biznet/
    <db>_<YYYYMMDD_HHMMSS>.sql.gz
    <db>_<YYYYMMDD_HHMMSS>.manifest.json
  dr-tencent/
    <db>_<YYYYMMDD_HHMMSS>.sql.gz
    <db>_<YYYYMMDD_HHMMSS>.manifest.json
  <file lama di root>   # tidak disentuh retensi baru
```

- Manifest berisi: `source`, `db`, `timestamp`, `file`, `compressed_bytes`, `uncompressed_bytes`, `sha256`, `pg_dump_version`, `table_count`, `row_counts` (semua tabel, dihitung dari isi dump), `prisma_migrations_count`, `prisma_latest_migration`.
- Dump dinormalisasi agar portabel PG16 ↔ PG18 (baris `SET transaction_timeout`, `\restrict`, `\unrestrict` dibuang).
- Retensi per prefix source: 30 hari rolling + arsip tanggal 1 tiap bulan (12 bulan); file terbaru selalu dipertahankan. Lokal `/tmp/backups/<source>/` menyimpan 3 terbaru.
- File yang sudah diunggah diverifikasi dengan membaca ulang dari R2 dan membandingkan `sha256`.

Cakupan database:
- `prod-biznet`: `april_eyewear_db`, `april_shipment_db`
- `dr-tencent`: `april_eyewear_db`, `april_shipment_db`, `lovedayprod`, `nusa_interview_db`, `rovora_db`
- DB sementara/rollback dikecualikan: `postgres`, `april_old_snapshot`, `*_pre_*`, `*_merge[N]*`, `restore_drill_*`.

## 3. Restore drill otomatis

`verify-restore.sh` (04:00 & 16:00 WIB di kedua node):
1. Ambil snapshot terbaru + manifest untuk **semua source** (`prod-biznet` & `dr-tencent`) dan semua DB pada prefix tersebut.
2. Cocokkan sha256 + ukuran dengan manifest.
3. Buat DB scratch `restore_drill_<source>_<db>_<pid>` dengan owner sesuai `DR_DB_OWNERS` (fallback `postgres`); `trap` selalu menghapus DB scratch.
4. Restore memakai `psql -v ON_ERROR_STOP=1` + `SET ROLE <owner>` (menjaga ownership aplikasi).
5. Validasi: jumlah tabel, jumlah baris **semua tabel** vs manifest, jumlah & keberadaan migrasi Prisma terakhir.
6. Untuk DB April: jalankan `prisma migrate status` dan smoke query Prisma Client (`Product` / `ShipmentOrder`) memakai kredensial aplikasi ke DB scratch — membuktikan aplikasi benar-benar bisa membaca hasil restore.
7. Hasil ditulis ke `/home/ubuntu/.cache/april/dr/verify-restore.state` dan dikirim ke Discord.

DB live tidak pernah disentuh oleh drill.

### Penyelarasan migrasi ke node standby (mencegah drill FAIL)
Restore-drill memverifikasi snapshot **kedua source** (termasuk node standby) terhadap daftar migrasi aplikasi node aktif. Karena itu setiap migrasi Prisma baru yang di-deploy ke node aktif wajib juga diterapkan ke DB node standby — kalau tidak, `prisma migrate status` pada snapshot standby akan melaporkan migrasi pending.

`./scripts/deploy.sh prod` melakukannya otomatis di langkah **7b** setelah deploy node aktif:
1. Rsync folder `april-eyewear-main-service/prisma/` (schema + migrations) ke `/var/www/april-eyewear/april-eyewear-main-service/prisma/` di node standby (`dr-tencent`, default `43.133.149.147`).
2. Menjalankan `prisma migrate deploy` + `prisma generate` memakai `.env` node standby.

Konfigurasi node standby (override): `DR_VPS_IP`, `DR_VPS_PORT`, `DR_VPS_USER`, `DR_VPS_SSH_KEY_PATH` (fallback otomatis `scripts/AE-ID02-SSH-PROD.pem` lalu `scripts/id_rsa_dr.pem`), `DR_STANDBY_DEPLOY_DIR` (default `/var/www/april-eyewear`). Sinkronisasi bisa dilewati dengan `SKIP_DR_MIGRATE=1`.

Jika node standby tidak terjangkau, deploy prod tetap selesai dengan peringatan; sinkronkan manual lalu buat snapshot backup baru di node standby agar drill ikut memakai snapshot yang sudah termigrasi:
```bash
rsync -avz -e "ssh -i scripts/AE-ID02-SSH-PROD.pem" \
  ../april-eyewear-main-service/prisma/ ubuntu@43.133.149.147:/var/www/april-eyewear/april-eyewear-main-service/prisma/
ssh -i scripts/AE-ID02-SSH-PROD.pem ubuntu@43.133.149.147 \
  'cd /var/www/april-eyewear/april-eyewear-main-service && ./node_modules/.bin/prisma migrate deploy && ./node_modules/.bin/prisma generate'
ssh -i scripts/AE-ID02-SSH-PROD.pem ubuntu@43.133.149.147 /home/ubuntu/bin/db-backup.sh
```

## 4. Alert Discord

Dikirim lewat webhook dari Infisical `prod:/infra` (`DISCORD_WEBHOOK_URL`):
- Backup: ringkasan sukses tiap run; alert detail segera saat dump/validasi/gzip/manifest/upload/verifikasi R2 gagal.
- Restore drill: ringkasan PASS/FAIL per snapshot dan detail error.
- Uptime (`uptime-check.sh`): DOWN/PULIH saat transisi + pengingat 1 jam.
  - active: local main health HEALTHY, shipment 200, public API HEALTHY, storefront 200.
  - standby: postgresql & nginx aktif, query DB OK, deteksi split-brain (app April online saat standby).
  - kedua node: disk >85%, RAM tersedia <10%, load1 > 2× vCPU, sertifikat TLS <14 hari.
- DR monitor (`dr-monitor.sh`): akses R2, snapshot tiap source+DB <14 jam + manifest ada, hasil drill terakhir PASS & <16 jam.
- PM2 guard: auto-recovery di node active; alert split-brain di node standby.
- Alert transisi tidak spam (state di `/home/ubuntu/.cache/april/`); pengingat ulang tiap 1 jam.

## 5. Perintah operasional

Dari laptop (folder `april-eyewear-vps-config`):
```bash
# Pasang / sinkronkan sistem DR ke node (idempotent)
PROD_VPS_SSH_KEY_PATH=./scripts/AE-ID01-SSH-PROD.pem ./scripts/setup-dr.sh prod
DR_VPS_SSH_KEY_PATH=/path/ke/key.pem ./scripts/setup-dr.sh dr

# Status & paritas kedua node (cron, sha256 script, snapshot R2, hasil drill, cert, disk)
DR_VPS_SSH_KEY_PATH=/path/ke/key.pem ./scripts/dr-status.sh all

# Backup manual
./scripts/backup-r2.sh prod
DR_VPS_SSH_KEY_PATH=/path/ke/key.pem ./scripts/backup-r2.sh dr

# Restore penuh (menimpa DB live; minta konfirmasi YA)
DR_VPS_SSH_KEY_PATH=/path/ke/key.pem ./scripts/restore-db.sh dr latest
./scripts/restore-db.sh prod --all latest
./scripts/restore-db.sh prod --source dr-tencent --db april_eyewear_db latest

# Test drill manual
ssh ... '/home/ubuntu/bin/verify-restore.sh --source dr-tencent --db april_eyewear_db'
# Test negatif: file rusak harus FAIL
ssh ... '/home/ubuntu/bin/verify-restore.sh --file /tmp/corrupt.sql.gz --manifest /tmp/corrupt.manifest.json'
```

Restore penuh (`restore-db.sh`) memverifikasi sha256 vs manifest, mempertahankan ownership, memakai `ON_ERROR_STOP=1`, menjalankan `prisma migrate deploy` bila app terpasang, dan hanya menyalakan kembali app April yang tadinya online (node standby tetap tidak menyalakan app).

## 6. Cutback / switch role

Saat kembali ke VPS prod (`103.197.191.124`):
1. Pastikan data terbaru sudah ada di prod (restore snapshot terbaru dari DR bila perlu — sumber kebenaran sebelum cutback).
2. Set role: `DR_ROLE=active ./scripts/setup-dr.sh prod` dan `DR_ROLE=standby ./scripts/setup-dr.sh dr` (atau edit `~/.config/april/dr.env` di kedua node).
3. Di prod: jalankan/deploy aplikasi (`pm2 start /var/www/april-eyewear/ecosystem.config.js` atau `./scripts/deploy.sh prod`), verifikasi local health.
4. Arahkan DNS `api.aprileyewear.com` ke `103.197.191.124`, verifikasi public health.
5. Di DR: hentikan app (`pm2 stop april-main-service april-shipment-service`) agar standby; guard role standby tidak akan menyalakannya.
6. Jalankan `dr-status.sh all` + backup + drill untuk memastikan kedua node sehat.

## 7. Housekeeping Cloudflare R2

Script `/home/ubuntu/bin/r2-housekeeping.sh` (sumber: `scripts/server-r2-housekeeping.sh`) menjaga bucket `april-eyewear-backups` (prefix `database/`) tidak penuh. Cron `0 5 * * *` (setelah backup 03:00 & drill 04:00), **hanya berjalan di node `DR_ROLE=active`**; node standby skip. Lock internal `flock`.

Kebijakan default **Konservatif (GFS)** — dapat diubah di `~/.config/april/dr.env`:
- Simpan **semua** backup usia ≤ 7 hari (`HK_KEEP_ALL_DAYS`)
- Simpan **1 per hari** untuk 30 hari terakhir (`HK_DAILY_DAYS`)
- Simpan **1 per minggu ISO** untuk 12 minggu terakhir (`HK_WEEKLY_WEEKS`)
- Simpan **1 per bulan** untuk 12 bulan terakhir (`HK_MONTHLY_MONTHS`)
- Hard cap **60 file per stream** (`source + DB`) (`HK_MAX_PER_STREAM`)
- Selalu dilindungi: 2 file terbaru per stream + file terbaru per DB lintas source
- Legacy root `database/<db>_<ts>.sql.gz`: simpan **1 terbaru per DB** (`HK_LEGACY_KEEP_PER_DB`); file selain pola backup tidak disentuh
- Orphan manifest (tanpa `.sql.gz`) dihapus; `.sql.gz` tanpa manifest yang masih di-keep memicu warning; yang melewati grace 7 hari dan tidak diproteksi boleh dihapus
- Retensi R2 **tidak lagi** dilakukan di `db-backup.sh` (single source of truth di housekeeping)

Perintah (di node active; manual default dry-run):
```bash
# Review rencana (tidak menghapus)
/home/ubuntu/bin/r2-housekeeping.sh --dry-run
# Eksekusi
/home/ubuntu/bin/r2-housekeeping.sh --apply
# Filter / laporan
/home/ubuntu/bin/r2-housekeeping.sh --report
/home/ubuntu/bin/r2-housekeeping.sh --dry-run --filter-source dr-tencent --filter-db april_eyewear_db
# Tes aman di prefix uji (tidak menyentuh produksi)
HK_STATE_FILE=/tmp/hk.state HK_LOG_DIR=/tmp/hklogs \
  /home/ubuntu/bin/r2-housekeeping.sh --test-prefix r2:april-eyewear-backups/database/_hk-test --apply
```
- Setiap `--apply` menulis audit daftar objek terhapus ke `/home/ubuntu/logs/housekeeping-deleted-<timestamp>.txt` dan state ke `/home/ubuntu/.cache/april/r2-housekeeping.state`.
- Alert Discord: ringkasan bila ada penghapusan/warning, alert segera bila gagal/partial atau total byte > `HK_BUCKET_WARN_BYTES` (default 2 GB).
- `dr-monitor.sh` mengecek state housekeeping: wajib PASS, terakhir < 36 jam, ukuran di bawah threshold.
- Safety: listing R2 gagal → abort tanpa hapus; manifest keputusan dicek ulang; file terbaru dilindungi; hapus dilakukan berpasangan `.sql.gz` + `.manifest.json`.
- DR monitor hanya menilai snapshot dengan pasangan `.sql.gz` + `.manifest.json` lengkap; file baru (<10 menit) yang belum punya manifest dianggap sedang diunggah (anti-race dengan cron backup 03:00/15:00). Backup mengunggah manifest lebih dulu lalu `.sql.gz`, dengan retry 3× untuk error transien R2.

## 8. Catatan penting

- VPS prod memakai PostgreSQL 18, VPS DR PostgreSQL 16 — normalisasi dump ditangani di backup; drill lintas source di kedua node membuktikan kedua arah restore berhasil.
- Jangan menghapus DB rollback (`*_pre_sync_*`, `*_pre_merge2_*`, `april_old_snapshot`) sebelum yakin data final; DB ini tidak ikut dibackup/dipangkas otomatis.
- `setup-dr.sh` mengambil kredensial dari Infisical `prod:/infra` di laptop lalu menulis file 600 di VPS; tidak ada secret yang masuk git.
- Jika rclone/bucket bermasalah, monitor `dr-monitor.sh` akan alert `r2-access` dan backup akan exit non-zero + alert Discord.
