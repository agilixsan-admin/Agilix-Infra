# Agilix di server bersama (menumpang Nginx stack `stg`)

Server ini sudah menjalankan aplikasi eplant (stack `stg`), dan port 80/443
dipegang oleh `stg_nginx`. Karena itu Agilix tidak memakai Nginx sendiri
(`nginx/nginx-stack.yml` dan `nginx/default.conf` tidak dipakai di sini).
Domain Agilix ditambahkan ke `stg_nginx` lewat satu folder include.

| File | Isi | Kapan aktif |
|---|---|---|
| `agilix-http.conf` | port 80: ACME + redirect ke HTTPS | Fase 1, sebelum sertifikat ada |
| `agilix-https.conf` | port 443: console, POS demo, s3, minio-admin | Fase 2, setelah sertifikat `agilix-internal` ada |

Diuji lokal (2026-12-21) di atas tiruan `nginx.conf` stg (resolver, upstream
frontend/backend/metabase, server_tokens di level http): `nginx -t` lolos
untuk fase 1, fase 2, dan folder kosong.

Path milik stg yang dipakai (dari `docker service inspect stg_nginx`):

| Di host | Di container |
|---|---|
| `/home/developer_sag/deployment/nginx/nginx.staging.conf` | `/etc/nginx/nginx.conf` |
| `/home/developer_sag/deployment/nginx/default.conf` | `/etc/nginx/conf.d/default.conf` |
| `/home/developer_sag/deployment/nginx/html` | `/var/www/html` (webroot ACME) |
| `/home/developer_sag/deployment/nginx/letsencrypt` | `/etc/letsencrypt` |

Folder baru untuk Agilix: `/opt/agilix/nginx-active` → `/etc/nginx/agilix.d` (read-only).

---

## Langkah

Prasyarat: DNS A `api-invoice`, `api-saji-demo`, `s3`, `minio-admin`
(.agilix.id) sudah mengarah ke IP server ini, dan repo ini sudah ada di
`/opt/agilix/infra`.

### 1. Backup config stg

```bash
cp /home/developer_sag/deployment/nginx/default.conf ~/default.conf.bak-$(date +%F)
```

### 2. Buat network Agilix

```bash
docker network create --driver overlay --attachable infra_net
docker network create --driver overlay --attachable agilix_network
```

### 3. Aktifkan bagian HTTP

```bash
sudo mkdir -p /opt/agilix/nginx-active
sudo cp /opt/agilix/infra/nginx/stg/agilix-http.conf /opt/agilix/nginx-active/
```

### 4. Tambahkan satu baris include di default.conf stg

```bash
sed -i '1i include /etc/nginx/agilix.d/*.conf;' /home/developer_sag/deployment/nginx/default.conf
head -2 /home/developer_sag/deployment/nginx/default.conf
```

`sed -i` membuat file baru, jadi container yang sedang jalan masih membaca isi
lama sampai di-restart di langkah 6. Itu disengaja.

### 5. Cek config SEBELUM menyentuh stg_nginx

Menjalankan nginx sementara dengan file yang sama persis. eplant tidak tersentuh.

```bash
docker run --rm --add-host frontend:127.0.0.1 --add-host backend:127.0.0.1 --add-host metabase:127.0.0.1 \
  -v /home/developer_sag/deployment/nginx/nginx.staging.conf:/etc/nginx/nginx.conf:ro \
  -v /home/developer_sag/deployment/nginx/default.conf:/etc/nginx/conf.d/default.conf:ro \
  -v /opt/agilix/nginx-active:/etc/nginx/agilix.d:ro \
  -v /home/developer_sag/deployment/nginx/letsencrypt:/etc/letsencrypt:ro \
  nginx:latest nginx -t
```

Harus berakhir dengan `test is successful`. Kalau gagal: berhenti, kembalikan
backup dari langkah 1.

### 6. Sambungkan stg_nginx ke network + folder Agilix

stg_nginx di-restart (eplant terputus beberapa detik).

```bash
docker service update \
  --network-add infra_net --network-add agilix_network \
  --mount-add type=bind,source=/opt/agilix/nginx-active,target=/etc/nginx/agilix.d,readonly \
  stg_nginx
curl -sI https://eplant.sahabatagro.net | head -1
curl -s -o /dev/null -w '%{http_code}\n' http://api-invoice.agilix.id/.well-known/acme-challenge/tes
```

eplant harus `200`; baris kedua harus `404` (artinya domain Agilix sudah
dilayani Nginx, tinggal sertifikat).

### 7. Ambil sertifikat Agilix

```bash
docker run --rm \
  -v /home/developer_sag/deployment/nginx/letsencrypt:/etc/letsencrypt \
  -v /home/developer_sag/deployment/nginx/html:/var/www/html \
  certbot/certbot certonly --webroot -w /var/www/html \
  --cert-name agilix-internal \
  -d api-invoice.agilix.id -d api-saji-demo.agilix.id -d s3.agilix.id -d minio-admin.agilix.id \
  --email <email-admin> --agree-tos --no-eff-email
```

### 8. Aktifkan bagian HTTPS

```bash
sudo cp /opt/agilix/infra/nginx/stg/agilix-https.conf /opt/agilix/nginx-active/
# ulangi perintah cek di langkah 5, harus "test is successful", lalu:
docker exec $(docker ps -qf name=stg_nginx) nginx -s reload
curl -sI https://eplant.sahabatagro.net | head -1
curl -sI https://minio-admin.agilix.id | head -1
```

Sebelum app Agilix dideploy, domain Agilix membalas `502` — itu normal.

### 9. Supaya tidak hilang saat stack stg di-deploy ulang

`docker service update` di langkah 6 akan dibatalkan kalau stack `stg`
di-deploy ulang dari file stack-nya. Tambahkan ke file stack stg (di Portainer
atau di repo deploy stg), pada service `nginx`:

```yaml
    volumes:
      # ...mount yang sudah ada...
      - /opt/agilix/nginx-active:/etc/nginx/agilix.d:ro
    networks:
      # ...network yang sudah ada...
      - infra_net
      - agilix_network

# di bagian networks paling bawah:
networks:
  infra_net:
    external: true
  agilix_network:
    external: true
```

### 10. Perpanjangan sertifikat

`certbot renew` memperpanjang semua sertifikat di folder letsencrypt stg,
termasuk `agilix-internal`. Setelah renew, Nginx perlu di-reload. Cek dulu
bagaimana sertifikat eplant diperpanjang selama ini (`crontab -l`,
`sudo crontab -l`); kalau belum ada, contoh cron harian:

```
30 3 * * * docker run --rm -v /home/developer_sag/deployment/nginx/letsencrypt:/etc/letsencrypt -v /home/developer_sag/deployment/nginx/html:/var/www/html certbot/certbot renew --quiet && docker exec $(docker ps -qf name=stg_nginx) nginx -s reload
```

## Membatalkan

```bash
sudo rm /opt/agilix/nginx-active/*.conf
docker exec $(docker ps -qf name=stg_nginx) nginx -s reload
```

Folder kosong tetap valid (sudah diuji). Untuk bersih total: kembalikan
`default.conf` dari backup dan
`docker service update --network-rm infra_net --network-rm agilix_network --mount-rm /etc/nginx/agilix.d stg_nginx`.
