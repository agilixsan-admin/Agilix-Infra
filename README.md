# Agilix Infra — Server Internal (Console + POS Demo)

Config dan panduan deploy server internal Agilix. Isinya: data tier, Nginx, dan console + POS demo (Saji).
**Cakupan:** internal + demo saja. POS prod untuk customer **belum** ada di sini.

> Memasang di server yang sudah menjalankan eplant (stack `stg`, Nginx + Postgres dipakai bersama)? Ikuti **[SERVER-STG.md](SERVER-STG.md)**, bukan README ini.

| | |
|---|---|
| **Server** | Ubuntu 24.04 LTS · 5 vCPU · 5 GB RAM · 40 GB NVMe |
| **Orkestrasi** | Docker Swarm 1 node (app + Nginx) + Docker Compose (data tier) |
| **Branch deploy** | `main` (console & POS) |
| **SMTP** | SumoPod |

---

## Daftar isi

1. [Arsitektur](#1-arsitektur)
2. [Isi folder](#2-isi-folder)
3. [DNS](#3-dns)
4. [Setup server](#4-setup-server)
5. [Secret & .env](#5-secret--env)
6. [Data tier](#6-data-tier)
7. [Nginx + SSL](#7-nginx--ssl)
8. [GitHub Secrets](#8-github-secrets)
9. [Deploy console](#9-deploy-console)
10. [Deploy POS demo](#10-deploy-pos-demo)
11. [Vercel & integrasi console → POS](#11-vercel--integrasi-console--pos)
12. [Verifikasi](#12-verifikasi)
13. [Operasional](#13-operasional)
14. [Keterbatasan saat ini](#14-keterbatasan-saat-ini)

---

## 1. Arsitektur

```
                 Vercel                                      Server internal
  invoice-manajemen.agilix.id ──► api-invoice.agilix.id ─┐
  saji-demo.agilix.id ─────────► api-saji-demo.agilix.id ─┤   Nginx (stack "infra", :80/:443)
  browser (gambar produk) ─────► s3.agilix.id ───────────┤      │
  admin ───────────────────────► minio-admin.agilix.id ──┘      │
                                                                ├─► console_app-console:3000   (stack "console", 1 replika)
                                                                ├─► agilix_pos-service:4501    (stack "agilix",  POS demo)
                                                                └─► agilix-minio:9000 / :9001
   Data tier (compose "agilix-data"):
     db-agilix (Postgres 16: agilix_console, saji_demo) · agilix-redis · agilix-minio · postgres-backup
```

**Network** (overlay, attachable):
- `infra_net`: Nginx, console, data tier
- `agilix_network`: Nginx, console, POS, data tier. Nama ini fixed di workflow repo POS.

**Object storage = Silo, bukan MinIO resmi.** Image resmi `minio/minio` dan `minio/mc` sudah tidak bisa ditarik dari Docker Hub maupun quay.io, karena MinIO menghentikan rilis community edition. Sebagai gantinya dipakai [`pgsty/silo`](https://silo.pgsty.com) + `pgsty/mc`: fork MinIO yang dirawat komunitas Pigsty, lisensi AGPL-3.0, dan kompatibel dengan env `MINIO_*`, API S3, perintah `mc`, serta panel admin. Nama service tetap `agilix-minio`, jadi aplikasi tidak perlu diubah. Tag image di-pin ke `RELEASE.2026-12-07T07-00-00Z`; upgrade dilakukan dengan mengganti tag di `data-tier/docker-compose.yml` dan `scripts/minio-init.sh`.

**Anggaran RAM**

| Komponen | Setting | Perkiraan |
|---|---|---|
| OS + Docker | | ~0,6 GB |
| PostgreSQL | shared_buffers 1 GB | ~1,2 GB |
| Redis | maxmemory 192 MB | ~0,2 GB |
| MinIO | | ~0,35 GB |
| Nginx | limit 128 MB | ~0,03 GB |
| Console ×1 | limit 384 MB | ~0,25 GB |
| POS demo ×3 (default workflow POS) | limit 384 MB/replika | ~0,6 GB |
| **Total** | | **~3,2 GB** + swap 2 GB |

PgBouncer sengaja **tidak** dipakai. Console 1 replika dan POS demo 15 koneksi masih jauh di bawah `max_connections=100`. Tambahkan PgBouncer saat prod sudah ramai.

---

## 2. Isi folder

```
agilix-infra/
├── data-tier/
│   ├── docker-compose.yml        Postgres, Redis, MinIO, backup
│   ├── .env.example
│   ├── init/01-databases.sh      buat DB + user agilix_console & saji_demo
│   └── stg/docker-compose.yml    varian server bersama: Redis, MinIO (tanpa Postgres; backup lewat cron, lihat SERVER-STG.md)
├── nginx/
│   ├── nginx-stack.yml           stack Swarm "infra"
│   ├── bootstrap.conf            HTTP saja (ambil SSL pertama kali)
│   ├── default.conf              config final HTTPS 4 domain
│   └── stg/                      varian server bersama: di-mount ke conf.d stg_nginx
├── console/
│   ├── stack.yml                 stack Swarm "console"
│   ├── deploy.sh                 tarik image GHCR + migrasi + deploy console (dipanggil CI)
│   └── .env.example
├── saji-demo/
│   └── .env.example              .env POS demo → disalin ke /home/deploy/agilix-pos/.env
└── scripts/
    ├── setup-server.sh           setup awal server (root, sekali)
    ├── init-env.sh               buat semua .env dengan secret acak yang cocok
    ├── block-swarm-ports.sh      blokir port 4501 dari internet (dipanggil setup-server.sh)
    ├── stg-create-databases.sh   varian server bersama: DB + user Agilix di stg_postgres
    ├── stg-attach.sh             varian server bersama: sambungkan stg_nginx + stg_postgres
    ├── minio-init.sh             bucket saji-demo + user MinIO khusus POS
    ├── backup-to-minio.sh        varian server bersama: backup harian DB per folder ke MinIO (cron 00:30)
    └── certbot-renew-hook.sh     reload Nginx setelah SSL diperpanjang
```

Di server, folder ini diletakkan di **`/opt/agilix/infra`**. Path ini dipakai di `nginx-stack.yml`, `console/stack.yml`, dan `console/deploy.sh`.

---

## 3. DNS

A record ke IP server internal:

| Host | Untuk |
|---|---|
| `api-invoice` | Console API |
| `api-saji-demo` *(baru)* | POS demo API |
| `s3` | File MinIO (publik) |
| `minio-admin` | Panel MinIO |

**Jangan diubah:** `invoice-manajemen` dan `saji-demo` (frontend di Vercel). `api-pos` disimpan untuk prod nanti.

Cek sebelum langkah SSL:

```bash
for d in api-invoice api-saji-demo s3 minio-admin; do echo "$d → $(dig +short $d.agilix.id)"; done
```

---

## 4. Setup server

### 4.1 Kirim folder ini ke server (dari laptop)

```bash
scp -r agilix-infra root@<IP_SERVER>:/root/agilix-infra
```

### 4.2 Jalankan setup (di server, sebagai root)

```bash
ssh root@<IP_SERVER>
bash /root/agilix-infra/scripts/setup-server.sh
```

### 4.3 Pindahkan folder ke /opt/agilix/infra

```bash
mv /root/agilix-infra /opt/agilix/infra && chown -R deploy:deploy /opt/agilix/infra
```

### 4.4 Uji login sebagai deploy

Buka terminal baru di laptop. Pastikan login ini **berhasil** sebelum lanjut.

```bash
ssh deploy@<IP_SERVER>
```

### 4.5 Matikan login root & password SSH (sebagai deploy)

```bash
sudo sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin no/; s/^#\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sudo systemctl restart ssh
```

Mulai dari sini semua perintah dijalankan sebagai **deploy** di `/opt/agilix/infra`.

---

## 5. Secret & .env

```bash
cd /opt/agilix/infra
bash scripts/init-env.sh
```

Script ini membuat `data-tier/.env`, `console/.env`, dan `saji-demo/.env`. Password database dan Redis otomatis cocok antar file, dan JWT serta key MinIO dibuat acak.

**Isi manual** nilai `<...>` yang ditampilkan script:

```bash
nano console/.env
```

```bash
nano saji-demo/.env
```

Yang perlu diisi:
- `SMTP_HOST`, `SMTP_PORT`, `SMTP_USERNAME`, `SMTP_PASSWORD`: dari dashboard SumoPod. Port 587 → `SMTP_SECURE=false`, port 465 → `SMTP_SECURE=true` (POS).
- `SEED_SUPER_ADMIN_EMAIL`: email super admin console.

Lalu **simpan isi `data-tier/.env`** di password manager. Isinya password root Postgres dan MinIO.

---

## 6. Data tier

```bash
cd /opt/agilix/infra
docker compose -f data-tier/docker-compose.yml --env-file data-tier/.env up -d
docker compose -f data-tier/docker-compose.yml --env-file data-tier/.env ps
```

Semua service harus `healthy`. Cek database:

```bash
docker exec db-agilix psql -U agilix_admin -d postgres -c '\l' | grep -E 'agilix_console|saji_demo'
```

Siapkan MinIO (bucket + user POS):

```bash
bash scripts/minio-init.sh
```

Hasilnya:
- Bucket `saji-demo`. File bisa dibuka publik lewat `https://s3.agilix.id/saji-demo/<path>`, tapi **isi bucket tidak bisa di-list** publik.
- User khusus POS (key dari `saji-demo/.env`), hanya bisa baca/tulis/hapus di bucket `saji-demo`. Tidak bisa membuat bucket, membuka bucket lain, atau mengakses fungsi admin.

Script aman dijalankan ulang.

> `init/01-databases.sh` hanya jalan saat volume Postgres **pertama kali** dibuat. Kalau password di `.env` diubah setelahnya, ubah juga di Postgres dengan `ALTER ROLE ... PASSWORD ...`.

---

## 7. Nginx + SSL

### 7.1 Tahap HTTP

```bash
cd /opt/agilix/infra
cp nginx/bootstrap.conf nginx/active.conf
docker stack deploy -c nginx/nginx-stack.yml infra
curl -s http://api-invoice.agilix.id    # → "nginx ok - menunggu SSL"
```

### 7.2 Ambil sertifikat

Satu sertifikat dipakai untuk keempat domain:

```bash
sudo certbot certonly --webroot -w /var/www/certbot --cert-name agilix-internal \
  -d api-invoice.agilix.id -d api-saji-demo.agilix.id -d s3.agilix.id -d minio-admin.agilix.id \
  --email <email-admin> --agree-tos --no-eff-email
```

### 7.3 Aktifkan config final

```bash
cp nginx/default.conf nginx/active.conf
docker kill -s HUP $(docker ps -q -f name=infra_nginx)
```

### 7.4 Perpanjangan otomatis

```bash
sudo install -m 755 scripts/certbot-renew-hook.sh /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
sudo certbot renew --dry-run
```

Sebelum console dan POS dideploy, `api-invoice` dan `api-saji-demo` akan membalas **502**. Ini normal.

---

## 8. GitHub Secrets

Buat SSH key khusus CI di laptop:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/agilix_ci -C "github-actions" -N ""
```

```bash
ssh-copy-id -i ~/.ssh/agilix_ci.pub deploy@<IP_SERVER>
```

**Repo `agilix-console-service`**: Settings → Environments → `Production`:

| Secret | Nilai |
|---|---|
| `SERVER_HOST` | `<IP_SERVER>` |
| `SERVER_USER` | `deploy` |
| `SERVER_PORT` | `22` |
| `SERVER_SSH_KEY` | isi `~/.ssh/agilix_ci` (private key) |
| `GHCR_DEPLOY_TOKEN` | PAT classic dengan scope `read:packages` (boleh sama dengan repo POS) |

**Repo `pos-erp-agilix-service`**: Settings → Secrets and variables → Actions:

| Secret | Nilai |
|---|---|
| `DEPLOY_HOST` | `<IP_SERVER>` |
| `DEPLOY_USER` | `deploy` |
| `DEPLOY_PORT` | `22` |
| `DEPLOY_SSH_KEY` | isi `~/.ssh/agilix_ci` |
| `GHCR_DEPLOY_TOKEN` | PAT classic dengan scope `read:packages` |

---

## 9. Deploy console

Alurnya sama dengan POS: CI repo console menjalankan test → build image →
push ke GHCR (`ghcr.io/agilixsan-admin/agilix-console-service:sha-xxxxxxx`) →
SSH ke server sebagai `deploy` → `console/deploy.sh <image>` (tarik image,
migrasi, deploy stack `console`). Server tidak menerima source code.

Sekali saja, izinkan user `deploy` membaca `console/.env`:

```bash
sudo chgrp deploy /opt/agilix/infra/console/.env && sudo chmod 640 /opt/agilix/infra/console/.env
```

1. Push ke `main` di repo console (atau **Re-run all jobs** run terakhir dari `main`).
   Tunggu job `deploy` hijau. Kalau console tidak sehat dengan image baru,
   Swarm otomatis rollback dan job `deploy` gagal (merah).
2. Deploy pertama: buat super admin + email template (di server):

```bash
/opt/agilix/infra/console/deploy.sh --seed
```

Login super admin memakai `SEED_SUPER_ADMIN_EMAIL` dan `SEED_SUPER_ADMIN_PASSWORD` dari `console/.env`.

Rollback manual ke versi tertentu (tag `sha-...` ada di halaman Packages repo console):

```bash
sudo -u deploy /opt/agilix/infra/console/deploy.sh ghcr.io/agilixsan-admin/agilix-console-service:sha-xxxxxxx
```

---

## 10. Deploy POS demo

Workflow POS sudah lengkap: test → build image ke GHCR → migrasi → `docker stack deploy ... agilix`. Yang disiapkan di server hanya `.env`:

```bash
cp /opt/agilix/infra/saji-demo/.env /home/deploy/agilix-pos/.env
chmod 600 /home/deploy/agilix-pos/.env
```

Lalu push ke `main` di repo POS, atau jalankan ulang workflow "Deploy Agilix POS Service".

> Setiap kali `saji-demo/.env` diubah, salin ulang ke `/home/deploy/agilix-pos/.env`. Workflow membaca file di path itu.

---

## 11. Vercel & integrasi console → POS

**Vercel:**
- Project frontend console (`invoice-manajemen.agilix.id`): ubah URL API ke `https://api-invoice.agilix.id`
- Project `agilix-pos-web` (`saji-demo.agilix.id`): ubah URL API ke `https://api-saji-demo.agilix.id`

**Webhook console → POS demo.** Isi di data tenant demo pada console:
- URL: `http://agilix_pos-service:4501/api/v1/webhooks/console`. Lewat network internal, tidak keluar ke internet.
- API key: nilai `CONSOLE_API_KEY` dari `saji-demo/.env`

---

## 12. Verifikasi

```bash
curl -s https://api-invoice.agilix.id/api/v1/health
curl -s https://api-saji-demo.agilix.id/health
curl -sI https://minio-admin.agilix.id | head -1
docker service ls
docker stats --no-stream
free -h && df -h /
```

Pastikan juga port POS tidak terbuka ke internet. Jalankan dari laptop; hasilnya harus timeout atau gagal:

```bash
curl -m 5 http://<IP_SERVER>:4501/health
```

---

## 13. Operasional

**Log**

```bash
docker service logs -f --tail 100 console_app-console
```

```bash
docker service logs -f --tail 100 agilix_pos-service
```

```bash
docker logs -f --tail 100 db-agilix
```

**Rollback**

```bash
docker service rollback console_app-console
```

```bash
docker service rollback agilix_pos-service
```

**Backup database.** Berjalan harian jam 02:00 ke volume `agilix-data_backups` (simpan 7 harian, 4 mingguan, 3 bulanan):

```bash
docker run --rm -v agilix-data_backups:/b alpine ls -lh /b/last
```

Volume ini ada di disk yang sama dengan server. **Salin ke luar server** secara rutin; tujuan off-site belum ditentukan. Data MinIO (file) **belum** ikut ter-backup.

**Restore** (contoh untuk `saji_demo`). Restore selalu ke **database kosong**, karena dump tidak bisa ditimpakan ke database yang masih berisi tabel.

1. Hentikan POS supaya tidak ada koneksi ke database:

```bash
docker service scale agilix_pos-service=0
```

2. Buat ulang database kosong:

```bash
docker exec db-agilix psql -U agilix_admin -d postgres -c "DROP DATABASE saji_demo WITH (FORCE);" -c "CREATE DATABASE saji_demo OWNER saji_demo;" -c "REVOKE ALL ON DATABASE saji_demo FROM PUBLIC;"
```

3. Isi dari backup terakhir **sebagai user aplikasi**, supaya pemilik tabel tetap `saji_demo`. Ganti `last/saji_demo-latest` dengan file lain di `daily/`, `weekly/`, `monthly/` kalau perlu:

```bash
cd /opt/agilix/infra && set -a && . data-tier/.env && set +a
docker run --rm -v agilix-data_backups:/b alpine cat /b/last/saji_demo-latest.sql.gz | gunzip | \
  docker exec -i -e PGPASSWORD="$SAJI_DEMO_DB_PASSWORD" db-agilix \
  psql -h localhost -U saji_demo -d saji_demo -q -v ON_ERROR_STOP=1
```

4. Nyalakan lagi POS:

```bash
docker service scale agilix_pos-service=3
```

Untuk console, langkahnya sama: ganti `saji_demo` → `agilix_console`, `SAJI_DEMO_DB_PASSWORD` → `CONSOLE_DB_PASSWORD`, dan service `console_app-console` (1 replika).

**Disk 40 GB**

```bash
docker system df
```

```bash
docker image prune -af --filter "until=168h"
```

**Restart data tier** (misalnya setelah ubah config):

```bash
docker compose -f data-tier/docker-compose.yml --env-file data-tier/.env up -d
```

---

## 14. Keterbatasan saat ini

Semua poin ini akan diselesaikan di Fase 1 (repo console) dan Fase 2 (repo POS).

| # | Keterbatasan | Dampak | Penanganan sementara |
|---|---|---|---|
| 1 | Scheduler invoice console tanpa lock | Console tidak boleh >1 replika | `replicas: 1` |
| 2 | `docker-stack.yml` POS: 3 replika, port 4501 di-publish | RAM lebih besar dari perlu, port terbuka | Masih muat di 5 GB; port diblokir `DOCKER-USER` (setup-server.sh) |
| 3 | Nama stack/service POS fixed (`agilix_pos-service`) | Belum bisa ada 2 instance POS di server ini | Cukup untuk demo; diubah saat prod dibuat |
| 4 | Presigned URL POS memakai host internal `agilix-minio:9000` | Link presigned (kalau dipakai) tidak bisa dibuka browser | File publik memakai `S3_PUBLIC_URL` |
| 5 | Backup hanya lokal, MinIO tidak di-backup | Data hilang kalau disk rusak | Tentukan tujuan backup off-site |
| 6 | Swagger console selalu aktif | `/api-docs` console terbuka publik | Diterima untuk server internal/demo |
| 7 | Object storage memakai fork komunitas (`pgsty/silo`), bukan MinIO resmi | Kelangsungan bergantung pada perawat fork | Tag di-pin; pantau rilis di silo.pgsty.com. Karena kompatibel S3, bisa pindah ke layanan lain tanpa ubah kode POS |
