#!/usr/bin/env bash
# =============================================================================
# Server bersama: buat database + user Agilix di dalam stg_postgres (eplant).
#
#   agilix_console  (user agilix_console, maks 15 koneksi)  → console
#   saji_demo       (user saji_demo,      maks 15 koneksi)  → POS demo
#   agilix_backup   (hanya untuk backup; anggota dua role di atas,
#                    tidak punya akses ke database eplant)
#
# Password diambil dari data-tier/.env (buat dulu dengan scripts/init-env.sh).
# Tidak butuh password superuser eplant: perintah dijalankan lewat
# "docker exec" memakai koneksi socket lokal di dalam container.
# Aman dijalankan ulang (yang sudah ada dilewati, password disamakan lagi).
#
#   bash scripts/stg-create-databases.sh
#   STG_PG_USER=dbadmin bash scripts/stg-create-databases.sh   # default dbadmin
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

PG_USER=${STG_PG_USER:-dbadmin}

get() {
  local v
  v=$(grep -E "^$1=" "$2" | tail -1 | cut -d= -f2-)
  [ -n "$v" ] || { echo "❌ $1 kosong/tidak ada di $2" >&2; exit 1; }
  printf '%s' "$v"
}
CONSOLE_PW=$(get CONSOLE_DB_PASSWORD data-tier/.env)
DEMO_PW=$(get SAJI_DEMO_DB_PASSWORD data-tier/.env)
BACKUP_PW=$(get AGILIX_BACKUP_PASSWORD data-tier/.env)

CID=$(docker ps -qf name=stg_postgres | head -1)
[ -n "$CID" ] || { echo "❌ container stg_postgres tidak ditemukan" >&2; exit 1; }

docker exec -i "$CID" psql -v ON_ERROR_STOP=1 -U "$PG_USER" -d postgres \
  -v console_pw="$CONSOLE_PW" -v demo_pw="$DEMO_PW" -v backup_pw="$BACKUP_PW" <<'EOSQL'
-- Role: buat kalau belum ada (psql \gexec menjalankan hasil SELECT sebagai perintah)
SELECT 'CREATE ROLE agilix_console LOGIN' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'agilix_console')\gexec
SELECT 'CREATE ROLE saji_demo LOGIN'      WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'saji_demo')\gexec
SELECT 'CREATE ROLE agilix_backup LOGIN'  WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'agilix_backup')\gexec

ALTER ROLE agilix_console PASSWORD :'console_pw' CONNECTION LIMIT 15;
ALTER ROLE saji_demo      PASSWORD :'demo_pw'    CONNECTION LIMIT 15;
ALTER ROLE agilix_backup  PASSWORD :'backup_pw'  CONNECTION LIMIT 3;

-- Database
SELECT 'CREATE DATABASE agilix_console OWNER agilix_console' WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'agilix_console')\gexec
SELECT 'CREATE DATABASE saji_demo OWNER saji_demo'           WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'saji_demo')\gexec

-- Hanya pemilik (dan backup) yang boleh masuk ke database Agilix
REVOKE ALL ON DATABASE agilix_console FROM PUBLIC;
REVOKE ALL ON DATABASE saji_demo      FROM PUBLIC;

-- Backup: mewarisi hak baca pemilik database, tanpa akses ke database eplant
GRANT agilix_console, saji_demo TO agilix_backup;
EOSQL

echo "✅ Database agilix_console + saji_demo dan role agilix_backup siap di stg_postgres"
