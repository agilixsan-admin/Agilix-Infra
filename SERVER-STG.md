# Agilix di Server Bersama (menumpang stack eplant `stg`)

Panduan ini untuk server Contabo yang sudah menjalankan aplikasi eplant
(stack Swarm `stg`). Agilix (console + POS demo) dipasang di server yang sama
**tanpa** Nginx dan Postgres sendiri.

Untuk server kosong khusus Agilix, pakai [README.md](README.md).

| | |
|---|---|
| **Server** | Ubuntu 22.04 · 3 vCPU · 7,8 GB RAM (tanpa swap) · 72 GB · SSH port **2503** |
| **User** | `developer_sag` |
| **Swarm** | 1 node, sudah aktif |
| **Folder eplant** | `/home/developer_sag/deployment` — **tidak diubah** oleh Agilix |
| **Folder Agilix** | `/opt/agilix` (repo infra + config Nginx aktif) |

## Pembagian

| Komponen | Milik | Dipakai Agilix |
|---|---|---|
| `stg_nginx` (80/443) | eplant | ✅ file `/opt/agilix/nginx-active/agilix.conf` di-mount ke `conf.d/` dan otomatis dimuat |
| `stg_postgres` (Postgres 15) | eplant | ✅ database `agilix_console` + `saji_demo`, user masing-masing |
| Cron perpanjang SSL 03:00 | eplant | ✅ ikut memperpanjang sertifikat `agilix-internal` |
| Redis, MinIO (Silo), backup DB Agilix | Agilix | `data-tier/stg/docker-compose.yml` |
| Console, POS demo | Agilix | sama dengan README utama |

Agilix hanya **menumpang Nginx dan database**. File stack dan config eplant
tidak disentuh; sambungan ke `stg_nginx` dan `stg_postgres` dipasang lewat
`scripts/stg-attach.sh` (`docker service update`). Sambungan ini tetap ada
selama eplant hanya meng-update frontend/backend. Kalau stack `stg` di-deploy
ulang penuh, cukup jalankan script itu lagi (langkah 8).

Isolasi database (diuji lokal dengan Postgres 15, 2026-12-21):
- user `agilix_console` tidak bisa masuk ke `saji_demo` dan tidak bisa membaca tabel eplant
- role `agilix_backup` hanya bisa membaca database Agilix; tabel eplant ditolak
- backup harian berisi tabel console/POS, tanpa data eplant

Yang **tidak** dipakai di server ini: `scripts/setup-server.sh` (mengubah
firewall/sysctl dan me-restart Docker → eplant ikut mati), `nginx/nginx-stack.yml`,
`nginx/default.conf`, `nginx/bootstrap.conf`, `data-tier/docker-compose.yml`.

---

## Langkah

Semua perintah dijalankan di server sebagai `developer_sag`, berurutan.

### 1. Ambil repo ke /opt/agilix/infra

Repo private: siapkan akses (PAT GitHub atau deploy key) sebelum clone.

```bash
sudo mkdir -p /opt/agilix && sudo chown developer_sag: /opt/agilix
git clone https://github.com/agilixsan-admin/Agilix-Infra.git /opt/agilix/infra
cd /opt/agilix/infra
```

### 2. Network Agilix

```bash
for n in infra_net agilix_network; do docker network inspect $n >/dev/null 2>&1 || docker network create -d overlay --attachable $n; done
```

### 3. File .env

```bash
bash scripts/init-env.sh
sed -i 's/^DB_HOST=db-agilix$/DB_HOST=stg_postgres/' console/.env saji-demo/.env
grep -H '^DB_HOST' console/.env saji-demo/.env
```

Isi nilai `<...>` yang ditampilkan `init-env.sh` (SMTP SumoPod, email super
admin). Di `data-tier/.env`, `POSTGRES_USER`/`POSTGRES_PASSWORD` tidak dipakai
di server ini.

### 4. Sambungkan stg_postgres ke network Agilix

⚠️ **stg_postgres restart** (eplant tidak bisa akses database ±10–30 detik).
Lakukan di jam sepi. Cek dulu pemakaian koneksi:

```bash
docker exec $(docker ps -qf name=stg_postgres) psql -U dbadmin -d postgres -tAc "show max_connections; select count(*) from pg_stat_activity;"
```

Agilix memakai maksimal 15 (console) + 15 (POS demo) + 3 (backup) koneksi.
Kalau `max_connections` 100 dan pemakaian sekarang di bawah 50, aman.

```bash
bash scripts/stg-attach.sh postgres
docker service ls --filter name=stg_ ; curl -sI https://eplant.sahabatagro.net | head -1
```

Pastikan `stg_backend` tetap `2/2` dan eplant `200`. Kalau backend error
setelah database restart: `docker service update --force stg_backend`.

### 5. Buat database + user Agilix

```bash
bash scripts/stg-create-databases.sh
```

Aman dijalankan ulang. Tidak butuh password `dbadmin`.

### 6. Jalankan data tier Agilix (Redis, MinIO)

```bash
docker compose -f data-tier/stg/docker-compose.yml --env-file data-tier/.env up -d
docker compose -f data-tier/stg/docker-compose.yml --env-file data-tier/.env ps
bash scripts/minio-init.sh
```

Backup database diatur terpisah lewat cron, lihat [Backup database ke MinIO](#backup-database-ke-minio).

### 7. Domain Agilix di stg_nginx

Prasyarat: DNS A `api-invoice`, `api-saji-demo`, `s3`, `minio-admin`
(.agilix.id) mengarah ke IP server ini.

File `agilix.conf` di-mount sebagai satu file. Saat isinya diganti, selalu
pakai `cat ... > agilix.conf` (menulis ulang file yang sama). Jangan `cp`,
`mv`, `sed -i`, atau editor yang menyimpan sebagai file baru: container tetap
membaca isi lama.

**7.1 Aktifkan bagian HTTP**

```bash
sudo mkdir -p /opt/agilix/nginx-active && sudo chown developer_sag: /opt/agilix/nginx-active
cat /opt/agilix/infra/nginx/stg/agilix-http.conf > /opt/agilix/nginx-active/agilix.conf
```

**7.2 Cek config SEBELUM menyentuh stg_nginx** (nginx sementara, eplant tidak tersentuh)

```bash
nginx_check() {
  docker run --rm --add-host frontend:127.0.0.1 --add-host backend:127.0.0.1 --add-host metabase:127.0.0.1 \
    -v /home/developer_sag/deployment/nginx/nginx.staging.conf:/etc/nginx/nginx.conf:ro \
    -v /home/developer_sag/deployment/nginx/default.conf:/etc/nginx/conf.d/default.conf:ro \
    -v /opt/agilix/nginx-active/agilix.conf:/etc/nginx/conf.d/agilix.conf:ro \
    -v /home/developer_sag/deployment/nginx/letsencrypt:/etc/letsencrypt:ro \
    nginx:latest nginx -t
}
nginx_check
```

Harus `test is successful`. Kalau gagal: berhenti di sini.

**7.3 Sambungkan stg_nginx** (restart, eplant terputus beberapa detik)

```bash
bash /opt/agilix/infra/scripts/stg-attach.sh nginx
curl -sI https://eplant.sahabatagro.net | head -1
curl -s -o /dev/null -w '%{http_code}\n' http://api-invoice.agilix.id/.well-known/acme-challenge/tes
```

eplant `200`; baris kedua `404` (domain Agilix sudah dilayani Nginx).

**7.4 Sertifikat Agilix**

```bash
docker run --rm \
  -v /home/developer_sag/deployment/nginx/letsencrypt:/etc/letsencrypt \
  -v /home/developer_sag/deployment/nginx/html:/var/www/html \
  certbot/certbot certonly --webroot -w /var/www/html \
  --cert-name agilix-internal \
  -d api-invoice.agilix.id -d api-saji-demo.agilix.id -d s3.agilix.id -d minio-admin.agilix.id \
  --email <email-admin> --agree-tos --no-eff-email
```

Sertifikat disimpan di folder letsencrypt yang sama dengan eplant, karena
`stg_nginx` hanya membaca dari situ. Perpanjangan otomatis sudah ditangani
cron eplant (03:00, `certbot renew` + reload `stg_nginx`). Tidak perlu cron baru.

**7.5 Aktifkan bagian HTTPS**

```bash
cat /opt/agilix/infra/nginx/stg/agilix-http.conf /opt/agilix/infra/nginx/stg/agilix-https.conf > /opt/agilix/nginx-active/agilix.conf
nginx_check
```

Hanya kalau `test is successful`:

```bash
docker exec $(docker ps -qf name=stg_nginx) nginx -s reload
curl -sI https://eplant.sahabatagro.net | head -1
curl -sI https://minio-admin.agilix.id | head -1
```

`minio-admin` sudah bisa dibuka. Domain console/POS membalas `502` sampai
aplikasinya dideploy — itu normal.

### 8. Setelah eplant di-deploy ulang

Update eplant yang hanya mengganti image frontend/backend tidak memutus
Agilix. Tapi kalau stack `stg` di-deploy ulang penuh
(`docker stack deploy -c docker-compose.yml stg`), Swarm mengembalikan
`stg_nginx` dan `stg_postgres` persis seperti file eplant, sehingga sambungan
Agilix hilang. Cek dan pulihkan:

```bash
bash /opt/agilix/infra/scripts/stg-attach.sh        # cek saja
bash /opt/agilix/infra/scripts/stg-attach.sh all    # pulihkan yang hilang
```

Service yang masih tersambung lengkap tidak di-restart. Sepakati dengan tim
eplant: setiap selesai deploy ulang penuh, jalankan perintah cek di atas.

### 9. Firewall port POS

UFW di server ini mati, dan port yang dipublish Swarm melewati UFW. Workflow
POS mempublish port 4501, jadi API POS akan terbuka langsung ke internet
tanpa lewat Nginx. Blokir sebelum POS dideploy:

```bash
sudo bash scripts/block-swarm-ports.sh
```

### 10. User CI + deploy aplikasi

CI console dan POS login lewat SSH. Buat user khusus `deploy` (anggota grup
docker) dan pasang public key CI ([README §8](README.md#8-github-secrets)):

```bash
sudo adduser --disabled-password --gecos "" deploy && sudo usermod -aG docker deploy
sudo install -d -o deploy -g deploy /home/deploy/agilix-pos
sudo chgrp deploy /opt/agilix/infra/console/.env && sudo chmod 640 /opt/agilix/infra/console/.env
```

Di GitHub Secrets, port SSH-nya **2503** (`SERVER_PORT`, `DEPLOY_PORT`).
Repo console juga butuh `GHCR_DEPLOY_TOKEN` di environment `Production`.

Lalu ikuti README utama:
- [§9 Deploy console](README.md#9-deploy-console)
- [§10 Deploy POS demo](README.md#10-deploy-pos-demo)
- [§11 Vercel & integrasi console → POS](README.md#11-vercel--integrasi-console--pos)

---

## Backup database ke MinIO

Setiap hari **00:30 WIB**, `scripts/backup-to-minio.sh run` mendump setiap database
Agilix (role `agilix_backup`, database eplant tidak ikut) lalu mengunggahnya ke
bucket privat `agilix-backups`, **satu folder per database**:

```
agilix-backups/
├── agilix_console/agilix_console-20261222.sql.gz
├── saji_demo/saji_demo-20261222.sql.gz
└── saji_prod_<tenant>/...      ← database instance baru otomatis ikut
```

- Database yang ikut: semua database yang pemiliknya role yang di-`GRANT` ke
  `agilix_backup`. Instance baru cukup `GRANT <role_db> TO agilix_backup;`.
- Di MinIO disimpan **30 hari**, lebih tua dihapus otomatis oleh MinIO
  (ubah lewat `BACKUP_S3_RETENTION_DAYS` di `data-tier/.env`, lalu jalankan `setup` lagi). Salinan lokal 7 hari di volume
  `agilix-data_backups`, folder `by-db/`.
- User MinIO khusus backup hanya bisa baca/tulis bucket itu, tidak bisa menghapus.

Pasang (sekali):

```bash
cd /opt/agilix/infra
bash scripts/backup-to-minio.sh setup     # bucket + user, kunci ditulis ke data-tier/.env
bash scripts/backup-to-minio.sh run       # uji: dump + upload sekarang
bash scripts/backup-to-minio.sh list
```

Cron dibaca dengan **zona waktu server**. Cek dulu:

```bash
timedatectl | grep "Time zone"
```

- Zona `Asia/Jakarta` → jam cron `30 0`
- Zona `UTC` / `Etc/UTC` → jam cron `30 17` (00:30 WIB = 17:30 UTC hari sebelumnya)

```bash
JAM="30 0"   # ganti "30 17" kalau server UTC
( crontab -l 2>/dev/null | grep -v backup-to-minio; echo "$JAM * * * bash /opt/agilix/infra/scripts/backup-to-minio.sh run >> \$HOME/agilix-backup-minio.log 2>&1" ) | crontab -
crontab -l | grep backup-to-minio
```

Pindah dari container backup lama (`agilix_postgres_backup`, jam 02:00): container itu
sudah tidak ada di `data-tier/stg/docker-compose.yml`. Hapus sekali setelah `git pull`:

```bash
docker rm -f agilix_postgres_backup
```

Dump lama di volume (`daily/`, `weekly/`, `monthly/`, `last/`) tidak terhapus otomatis;
hapus kalau sudah tidak perlu:
`docker run --rm -v agilix-data_backups:/b alpine rm -rf /b/daily /b/weekly /b/monthly /b/last`.

> MinIO ini di disk yang sama: melindungi dari salah hapus/data rusak, **bukan**
> dari server rusak. Untuk off-site, ganti `BACKUP_S3_URL`, `BACKUP_S3_ACCESS_KEY`,
> `BACKUP_S3_SECRET_KEY` di `data-tier/.env` ke S3 lain (R2, S3, MinIO server lain).

**Restore** (contoh `saji_demo`, ke database kosong, sebagai user aplikasi):

```bash
cd /opt/agilix/infra && set -a && . data-tier/.env && set +a
docker service scale agilix_pos-service=0
# buat ulang database kosong (sebagai dbadmin, lihat langkah 5), lalu:
docker run --rm -v agilix-data_backups:/b alpine cat /b/by-db/saji_demo/saji_demo-20261222.sql.gz | gunzip | \
  docker exec -i -e PGPASSWORD="$SAJI_DEMO_DB_PASSWORD" $(docker ps -qf name=stg_postgres) \
  psql -h localhost -U saji_demo -d saji_demo -q -v ON_ERROR_STOP=1
docker service scale agilix_pos-service=3
```

File yang sudah tidak ada di lokal (> 7 hari) bisa diunduh dari MinIO Console
(`minio-admin.agilix.id` → bucket `agilix-backups`).

---

## Membatalkan bagian Nginx

```bash
: > /opt/agilix/nginx-active/agilix.conf
docker exec $(docker ps -qf name=stg_nginx) nginx -s reload
```

File kosong tetap valid. Untuk melepas total:
`docker service update --network-rm infra_net --network-rm agilix_network --mount-rm /etc/nginx/conf.d/agilix.conf stg_nginx`.

## Risiko server bersama

| Risiko | Dampak |
|---|---|
| Restart/upgrade `stg_postgres` | console + POS demo ikut terputus |
| Config `stg_nginx` rusak | eplant **dan** Agilix mati. Selalu jalankan `nginx_check` (7.2) sebelum reload |
| RAM tanpa swap (sisa ±4,9 GB) | kalau penuh, kernel mematikan container mana saja, termasuk eplant |
| Postgres eplant terbuka di port 5432 ke internet | database Agilix tetap dilindungi password + REVOKE, tapi port ini sebaiknya ditutup |
| Stack eplant di-deploy ulang penuh | Agilix putus sampai `stg-attach.sh all` dijalankan (langkah 8) |
