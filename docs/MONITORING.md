# Monitoring VPS — Beszel + Uptime Kuma

Stack monitoring April Eyewear terpasang **native (tanpa Docker)** memakai systemd di kedua VPS:

| Komponen | Lokasi | Bind / Port | Service systemd | Data / konfigurasi |
| :--- | :--- | :--- | :--- | :--- |
| Beszel Hub | prod-biznet | `127.0.0.1:8090` | `beszel-hub.service` | binary `/opt/beszel/beszel`, data `/opt/beszel/beszel_data`, env `/etc/beszel/hub.env` (root 600) |
| Beszel Agent | prod-biznet | WebSocket only (tidak listen 45876) | `beszel-agent.service` | binary `/opt/beszel-agent/beszel-agent`, data `/var/lib/beszel-agent`, env `/etc/beszel-agent.env` (root 600) |
| Beszel Agent | dr-tencent | WebSocket only (tidak listen 45876) | `beszel-agent.service` | binary `/opt/beszel-agent/beszel-agent`, data `/var/lib/beszel-agent`, env `/etc/beszel-agent.env` (root 600) |
| Reverse SSH tunnel | dr-tencent | `127.0.0.1:18090` → prod `127.0.0.1:8090` | `beszel-tunnel.service` | key `/etc/beszel/tunnel_ed25519`, known_hosts `/etc/beszel/known_hosts` |
| Uptime Kuma | prod-biznet | `127.0.0.1:3001` | `uptime-kuma.service` | app `/opt/uptime-kuma` (tag `2.5.13`), data `/opt/uptime-kuma/data`, env `/opt/uptime-kuma/.env` |

Semua port hanya listen di **loopback**. Tidak ada DNS/subdomain publik baru, tidak ada perubahan Cloudflare/Nginx/certificate, dan UFW tidak diubah (tetap hanya 22/80/443).

## Akses dashboard (SSH tunnel)

Dari laptop, jalankan dari folder `april-eyewear-vps-config`:

```bash
./scripts/open-monitoring-tunnel.sh
```

Atau manual:

```bash
ssh -i april-eyewear-vps-config/scripts/AE-ID01-SSH-PROD.pem \
  -o ExitOnForwardFailure=yes \
  -L 127.0.0.1:8090:127.0.0.1:8090 \
  -L 127.0.0.1:3001:127.0.0.1:3001 \
  ubuntu@103.197.191.124
```

Biarkan terminal tetap terbuka, lalu buka:
- **Beszel**: http://127.0.0.1:8090 — admin `admin@aprileyewear.com` (password awal diberikan terpisah saat instalasi; **segera ganti** setelah login pertama).
- **Uptime Kuma**: http://127.0.0.1:3001 — first-run wizard `/setup-database` (pilih SQLite default), buat admin + aktifkan 2FA.

Setelah selesai, tekan `Ctrl+C` untuk menutup tunnel.

## Kenapa ada reverse SSH tunnel dr → prod

- Beszel Hub di prod bind ke loopback (`APP_URL=http://localhost:8090`, `DISABLE_SSH=true`).
- Agent prod terhubung langsung via WebSocket ke `http://127.0.0.1:8090`.
- Agent dr terhubung via WebSocket ke `http://127.0.0.1:18090` — port ini adalah local forward dari `beszel-tunnel.service` di dr melalui SSH ke prod `127.0.0.1:8090`.
- Dengan ini tidak ada port `45876` (agent SSH) yang dibuka ke publik, dan Beszel tetap memakai WebSocket mutual-auth (token + key + fingerprint).

Pembatasan SSH terkait (di prod `/etc/ssh/sshd_config`):
- Global hardening tetap `AllowTcpForwarding no`.
- `Match User beszel-tunnel` → `AllowTcpForwarding local`, `PermitOpen 127.0.0.1:8090`.
- `Match User ubuntu` → `AllowTcpForwarding local` (agar SSH tunnel dashboard dari laptop berfungsi; remote forwarding tetap mati).
- `authorized_keys` user `beszel-tunnel` di prod: `restrict,port-forwarding,permitopen="127.0.0.1:8090",command="/bin/false",from="43.133.149.147"`.

## Verifikasi rutin

```bash
# Di prod-biznet
systemctl status beszel-hub beszel-agent uptime-kuma --no-pager
ss -ltnp | grep -E ':(8090|3001) '            # hanya 127.0.0.1
curl -s -o /dev/null -w 'beszel=%{http_code}\n' http://127.0.0.1:8090/
curl -s -o /dev/null -w 'kuma=%{http_code}\n' http://127.0.0.1:3001/

# Di dr-tencent
systemctl status beszel-agent beszel-tunnel --no-pager
ss -ltnp | grep ':18090 '                      # hanya 127.0.0.1
curl -s -o /dev/null -w 'hub_via_tunnel=%{http_code}\n' http://127.0.0.1:18090/
pm2 status                                     # tetap stopped (standby)
```

Cek status sistem di Beszel (via UI tunnel) atau database Hub:
```bash
sudo python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/beszel/beszel_data/data.db')
print(c.execute('select name,status,updated from systems').fetchall())
PY
```

## Checklist setup awal (interaktif)

1. **Beszel**: login admin → ganti password → pastikan `prod-biznet` dan `dr-tencent` hijau (`status=up`) dengan metrik CPU/RAM/disk/network.
2. **Uptime Kuma** (`https://` tidak dipakai; via tunnel `http://127.0.0.1:3001`):
   - Selesaikan setup database (SQLite default), buat admin kuat, aktifkan 2FA.
   - Settings → Reverse Proxy → `Trust Proxy = Yes`.
   - Matikan registrasi publik bila opsi tersedia.
   - Tambah monitor awal yang disarankan:
     - `https://aprileyewear.com`
     - `https://smartfit.aprileyewear.com`
     - `https://api.aprileyewear.com/api/v1/health` (keyword/JSON `HEALTHY` dan `CONNECTED`)
     - `https://admin.aprileyewear.com` (jika relevan)
     - SSL certificate expiry untuk domain-domain di atas
     - DR konektivitas: TCP `22` dan `443` ke `43.133.149.147` (app indeed standby/502, jadi jangan monitor API dr sebagai down)
   - Atur channel notifikasi (Telegram/Email/Slack/Webhook) sesuai pilihan; belum dikonfigurasi otomatis.
   - Catatan: Uptime Kuma berjalan di prod; jika prod mati total, notifikasi Kuma tidak akan terkirim (konsekuensi keputusan semua UI di prod).

## Backup & restore data monitoring

Data penting:
- Beszel Hub: `/opt/beszel/beszel_data` (PocketBase SQLite + WAL)
- Uptime Kuma: `/opt/uptime-kuma/data` (SQLite `kuma.db`, icon/upload)
- Agent fingerprint: `/var/lib/beszel-agent` (di kedua node) — jangan dihapus agar registrasi tidak berubah

Contoh backup aman di prod (stop service sesaat agar SQLite konsisten):
```bash
sudo systemctl stop beszel-hub uptime-kuma
sudo tar -czf /tmp/monitoring-backup-$(date +%F-%H%M).tar.gz \
  /opt/beszel/beszel_data /opt/uptime-kuma/data
sudo systemctl start beszel-hub uptime-kuma
```
Beszel Hub juga punya fitur backup bawaan di Settings → Backups (disk/S3).

## Update versi

Auto-update sengaja **tidak** diaktifkan (kontrol manual):

- **Beszel Hub**: `sudo systemctl stop beszel-hub`, `sudo -u beszel /opt/beszel/beszel update`, `sudo systemctl start beszel-hub`.
- **Beszel Agent** (di masing-masing node): `sudo systemctl stop beszel-agent`, `sudo -u beszel /opt/beszel-agent/beszel-agent update`, `sudo systemctl start beszel-agent`.
- **Uptime Kuma** (pin tag, jangan langsung master):
  ```bash
  sudo -u uptime-kuma git -C /opt/uptime-kuma fetch --tags
  sudo -u uptime-kuma git -C /opt/uptime-kuma checkout <tag-stable>
  cd /opt/uptime-kuma && sudo -u uptime-kuma env HOME=/opt/uptime-kuma npm run setup
  sudo systemctl restart uptime-kuma
  ```
Versi terpasang saat ini: Beszel `v0.21.2`, Uptime Kuma `2.5.13`.

## Rotasi key / reparasi tunnel

Jika key tunnel perlu dirotasi atau tunnel gagal:
1. Di dr: stop `beszel-tunnel.service`, regenerate key (`sudo -u beszel-tunnel ssh-keygen -t ed25519 -N '' -f /etc/beszel/tunnel_ed25519`).
2. Ganti baris public key di `/var/lib/beszel-tunnel/.ssh/authorized_keys` prod, pertahankan opsi:
   `restrict,port-forwarding,permitopen="127.0.0.1:8090",command="/bin/false",from="43.133.149.147" <pubkey>`
3. Jika host key prod berubah, perbarui `/etc/beszel/known_hosts` di dr (fingerprint prod: `SHA256:9mz+mpNcEihAeYs4iqy/amQXL3QD44ATQOB9qIxkvdM`).
4. Start tunnel: `sudo systemctl start beszel-tunnel.service`; cek `curl http://127.0.0.1:18090/`.

Jika tunnel bermasalah sementara: agent dr akan disconnect; Beszel menampilkan `dr-tencent` down. Hub tidak fallback ke SSH karena `DISABLE_SSH=true` (by design, semua lewat WebSocket).

## Isi Dashboard Aktif

Konfigurasi dashboard Uptime Kuma (dibuat via API/Socket.IO, backup DB sebelum perubahan di `/home/ubuntu/backups/uptime-kuma-kuma-db-<timestamp>.db`):

- **Title**: `April Eyewear Infrastructure`; timezone `Asia/Jakarta`; `Trust Proxy = Yes`; `tlsExpiryNotifyDays = [7, 14, 21]`; `searchEngineIndex = false`.
- **Tag**: `prod`, `dr`, `public`, `internal`, `api`, `ssl`, `critical`.
- **Notification**: `Discord – April Infra Alert` (reuse `DISCORD_WEBHOOK_URL` existing, `isDefault=true`); test notification terkirim `Sent Successfully.` Telegram tidak dikonfigurasi (kredensial belum tersedia).
- **Group (monitor type `group`)** dan isinya:

| Group | Monitor | Type | Target | Interval / Max retry |
| :--- | :--- | :--- | :--- | :--- |
| Prod · Public Web | Storefront Homepage | HTTP(s) | `https://aprileyewear.com/` | 60s / 2 |
| Prod · Public Web | SmartFit Kiosk | HTTP(s) | `https://smartfit.aprileyewear.com/` | 60s / 2 |
| Prod · API & Shipment | API Health (Main) | HTTP(s) Keyword `HEALTHY` | `https://api.aprileyewear.com/api/v1/health` | 60s / 3 |
| Prod · API & Shipment | API Database Connected | HTTP(s) Keyword `CONNECTED` | `https://api.aprileyewear.com/api/v1/health` | 60s / 3 |
| Prod · API & Shipment | Shipment API (areas lookup) | HTTP(s) | `https://api.aprileyewear.com/api/v1/shipments/areas?query=Jakarta` | 300s / 2 |
| Prod · Internal Services | Main Service :3000 | TCP Port | `127.0.0.1:3000` | 60s / 2 |
| Prod · Internal Services | Shipment Service :3002 | TCP Port | `127.0.0.1:3002` | 60s / 2 |
| Prod · Internal Services | PostgreSQL :5432 | TCP Port | `127.0.0.1:5432` | 60s / 2 |
| Prod · Internal Services | Redis :6379 | TCP Port | `127.0.0.1:6379` | 60s / 2 |
| DR · Connectivity | DR SSH | TCP Port | DR node port 22 (internal) | 60s / 3 |
| DR · Connectivity | DR HTTPS Endpoint | TCP Port | DR node port 443 (internal) | 60s / 3 |
| SSL Certificates | SSL · aprileyewear.com | HTTP(s) + expiry notification | `https://aprileyewear.com/` | 12h / 1 |
| SSL Certificates | SSL · smartfit.aprileyewear.com | HTTP(s) + expiry notification | `https://smartfit.aprileyewear.com/` | 12h / 1 |
| SSL Certificates | SSL · api.aprileyewear.com | HTTP(s) + expiry notification | `https://api.aprileyewear.com/api/v1/health` | 12h / 1 |

Catatan:
- `admin.aprileyewear.com` tidak dibuatkan monitor karena subdomain belum ada DNS-nya (NXDOMAIN).
- Uptime Kuma 2.5.13 tidak memiliki tipe monitor SSL terpisah; expiry certificate dipantau lewat HTTP(s) monitor dengan `expiryNotification=true` (threshold 21/14/7 hari).
- Semua monitor child punya default notification Discord dan tag sesuai group-nya; group monitor tidak diberi notifikasi agar alert tidak dobel.
- **Status page internal**: `April Eyewear – Infrastructure Status`, slug `april-eyewear` (`http://127.0.0.1:3001/status/april-eyewear` via tunnel), hanya menampilkan group Public Web, API & Shipment, dan DR Connectivity.
- Test alert down terkontrol tidak dijalankan agar tidak spam channel; gunakan tombol **Test** di Notification atau buat monitor sementara bila perlu.
- Maintenance window belum dibuat; saat deploy/reboot terjadwal, tambahkan maintenance di Uptime Kuma bila ingin menahan alert sementara.

## Public Status Page (`status.aprileyewear.com`)

Hanya **status page read-only** yang dibuka ke publik; dashboard, login, Socket.IO admin, dan API admin tetap tertutup total.

**Arsitektur**
```
Internet/HTTPS → Cloudflare edge (CNAME proxied)
  → Cloudflare Tunnel "april-status" (outbound-only, tanpa inbound port)
  → Nginx 127.0.0.1:18080 (strict allowlist, GET/HEAD, rate limit)
  → Uptime Kuma 127.0.0.1:3001 (hanya path status page)
```

- URL publik: `https://status.aprileyewear.com` → redirect `302` ke `/status/april-eyewear`.
- Public status page hanya memuat 3 group / 7 monitor (Public Web 2, API & Shipment 3, DR Connectivity 2); `showTags=false`; group Internal Services & SSL Certificates tidak ditampilkan. Nama monitor publik DR disamarkan menjadi `DR SSH` dan `DR HTTPS Endpoint` (tanpa nama provider/teknologi).
- Monitor tambahan `Public Status Page (via Edge)` (id 20, keyword `April Eyewear`) ada di group Internal Services dan tidak tampil di status page publik.
- Backup DB sebelum perubahan publik: `/home/ubuntu/backups/uptime-kuma-kuma-db-2026-12-27-092915-prespublic.db`.

**Cloudflare Tunnel**
- Tunnel: `april-status` — id `a7957a7c-d337-4a6e-948b-4151c3cd994a` (locally-managed; auth via `cloudflared tunnel login` browser — cert.pem tidak disimpan di server/repo).
- DNS: CNAME `status.aprileyewear.com` → `<tunnel-id>.cfargotunnel.com` (proxied), dibuat oleh `cloudflared tunnel route dns`.
- Binary prod: `/usr/local/bin/cloudflared` v`2026.12.2` (sha256 terverifikasi).
- Config: `/etc/cloudflared/config.yml` (640 root:cloudflared, ingress hanya `status.aprileyewear.com → http://127.0.0.1:18080` + `httpHostHeader`, fallback `http_status:404`); credentials `/etc/cloudflared/<tunnel-id>.json` (600 cloudflared:cloudflared); dir `/etc/cloudflared` 750 root:cloudflared.
- Service `cloudflared.service`: user `cloudflared`, `--no-autoupdate`, `Restart=always`, hardening systemd (`ProtectSystem=strict`, `ProtectHome=yes`, `NoNewPrivileges`, `PrivateTmp`, dll). Outbound QUIC saja; tidak ada listener publik baru.
- Recreate/rotate: jalankan `cloudflared tunnel login` di mesin lokal, `tunnel create`, `tunnel route dns`, copy credentials+config ke prod, `systemctl restart cloudflared`; atau kelola via Cloudflare Zero Trust dashboard. Jika tunnel dihapus, hapus juga CNAME.

**Nginx loopback allowlist** (`prod/nginx-status-public.conf` di repo → `/etc/nginx/sites-available/status.aprileyewear.com`)
- Listen hanya `127.0.0.1:18080`; tidak listen 80/443; `server_tokens off`.
- Hanya method GET/HEAD (method lain `405`); `client_max_body_size 1k`.
- Allowlist exact/anchored:
  - `/` → `302 /status/april-eyewear`
  - `/status/april-eyewear` (dan trailing slash), `/status/april-eyewear/rss`
  - `/api/status-page/april-eyewear`, `/api/status-page/heartbeat/april-eyewear`, `/api/status-page/april-eyewear/{incident-history,manifest.json,badge}`
  - `/assets/*`, serta ikon root `/favicon.ico`, `/icon.svg`, `/icon.png`, `/icon-192x192.png`, `/icon-512x512.png`, `/apple-touch-icon.png`
- Semua path lain (`/dashboard*`, `/login`, `/settings`, `/manage-status-page`, `/status-page`, `/status`, `/status/default`, `/socket.io/*`, `/api/collections/*`, `/api/beszel/*`, `/metrics`, `/api/status-page/heartbeat/default`, dll) → `404`; POST/PUT/PATCH/DELETE → `405`.
- Rate limit per real client IP: `limit_req_zone status_public 5r/s`, burst 10–60 per location, `limit_conn 20`, status `429`; real IP dari `CF-Connecting-IP` (teruji di access log).
- Security headers: `X-Frame-Options DENY`, `X-Content-Type-Options nosniff`, `Referrer-Policy no-referrer`, `Permissions-Policy`, HSTS, dan `Content-Security-Policy` enforced (`script-src 'self' 'unsafe-inline'` karena Kuma inject `window.preloadData`; style inline diperlukan); header duplikat dari backend di-hide via `proxy_hide_header`.
- Log: `/var/log/nginx/status_public_access.log` & `status_public_error.log`.

**Cloudflare edge / WAF**
- Token Cloudflare existing (`prod:/infra`) tidak memiliki izin Tunnel Edit maupun Rulesets/WAF (403); Tunnel dibuat via browser login, dan rate limit/WAF edge **belum** dibuat otomatis.
- Rate limit & allowlist sudah ditegakkan di origin Nginx (teruji burst: 21×200, 9×429; normal 200). Opsional: tambahkan Cloudflare Rate Limiting/WAF rule **scoped hanya hostname `status.aprileyewear.com`** via dashboard; jangan ubah setting zone-wide.
- Origin bypass teruji: akses langsung `103.197.191.124:443` dengan Host status → route API (404), bukan Kuma; port `18080` dari luar tertutup; Kuma/3001 dan Beszel/8090 tetap loopback.

**Hasil verifikasi publik (2026-12-27)**
- Positif: `/` 302; `/status/april-eyewear` 200; API config/heartbeat/manifest/incident-history 200; assets & ikon 200; JSON publik tidak memuat `discordWebhookUrl`, IP internal, `:3000/:3001`, token, secret, atau webhook.
- Negatif: semua path admin/login/socket/API admin → 404; POST → 405.
- Semua monitor & 5 group `up`; monitor edge id 20 `200 - OK, keyword is found`.

## Rollback

```bash
# prod-biznet
sudo systemctl disable --now uptime-kuma beszel-agent beszel-hub
# dr-tencent
sudo systemctl disable --now beszel-agent beszel-tunnel
```
Hapus `Match User beszel-tunnel` dan `Match User ubuntu` dari `/etc/ssh/sshd_config` prod (backup `sshd_config.bak-*-tunnel` / `-ubuntu-forward`) lalu `sshd -t && systemctl reload ssh`; hapus user `beszel-tunnel`, `/etc/beszel`, `/etc/beszel-agent.env`, `/opt/uptime-kuma`, `/opt/beszel`, `/opt/beszel-agent` bila diperlukan. Backend aplikasi/DB/Redis tidak tersentuh.
