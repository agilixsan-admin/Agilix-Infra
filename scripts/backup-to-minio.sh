#!/usr/bin/env bash
# =============================================================================
# Backup harian database Agilix (server bersama) ke MinIO, satu folder per DB.
#
#   bash scripts/backup-to-minio.sh setup   # sekali: bucket + user MinIO khusus backup
#   bash scripts/backup-to-minio.sh run     # dump semua DB lalu upload (dipanggil cron)
#   bash scripts/backup-to-minio.sh list    # lihat isi bucket
#
# Cron (user developer_sag), setiap hari 00:30 WIB — lihat SERVER-STG.md soal zona waktu:
#   30 0 * * * bash /opt/agilix/infra/scripts/backup-to-minio.sh run >> $HOME/agilix-backup-minio.log 2>&1
#
# Hasil di bucket (satu folder per database = per instance):
#   agilix-backups/
#   ├── agilix_console/agilix_console-20261222.sql.gz
#   ├── saji_demo/saji_demo-20261222.sql.gz
#   └── saji_prod_xxx/...            ← DB instance baru otomatis ikut
#
# Database yang di-backup = semua database yang pemiliknya role yang diberikan
# ke agilix_backup (GRANT <role_db> TO agilix_backup). Database eplant tidak ikut.
# Bisa dipaksa lewat BACKUP_DATABASES="db1 db2" di data-tier/.env.
#
# Salinan lokal 7 hari terakhir: volume agilix-data_backups, folder by-db/<db>/.
#
# Nilai di data-tier/.env:
#   AGILIX_BACKUP_PASSWORD        (sudah ada) password role agilix_backup
#   BACKUP_S3_ACCESS_KEY/SECRET   dibuat otomatis oleh "setup"
#   BACKUP_PG_HOST                default stg_postgres
#   BACKUP_S3_URL                 default http://agilix-minio:9000 (ganti ke S3 lain untuk off-site)
#   BACKUP_S3_BUCKET              default agilix-backups
#   BACKUP_S3_RETENTION_DAYS      default 30 (objek lebih tua dihapus otomatis; jalankan setup lagi setelah diubah)
#   BACKUP_LOCAL_KEEP_DAYS        default 7
#
# CATATAN: MinIO ini di server & disk yang sama — melindungi dari salah hapus /
# data rusak, TIDAK dari server rusak. Untuk off-site cukup ganti BACKUP_S3_*.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

ENV=data-tier/.env
PG_IMAGE=postgres:16-alpine
MC_IMAGE=pgsty/mc:RELEASE.2026-12-07T07-00-00Z
VOLUME=agilix-data_backups
NETWORK=agilix_network
MODE=${1:-}

[ -f "$ENV" ] || { echo "❌ $ENV belum ada" >&2; exit 1; }

get() { grep -E "^$1=" "$ENV" | tail -1 | cut -d= -f2- || true; }
need() { local v; v=$(get "$1"); [ -n "$v" ] || { echo "❌ $1 kosong di $ENV" >&2; exit 1; }; printf '%s' "$v"; }

S3_URL=$(get BACKUP_S3_URL);        S3_URL=${S3_URL:-http://agilix-minio:9000}
BUCKET=$(get BACKUP_S3_BUCKET);     BUCKET=${BUCKET:-agilix-backups}
RETENTION=$(get BACKUP_S3_RETENTION_DAYS); RETENTION=${RETENTION:-30}
PG_HOST=$(get BACKUP_PG_HOST);      PG_HOST=${PG_HOST:-stg_postgres}
KEEP_DAYS=$(get BACKUP_LOCAL_KEEP_DAYS); KEEP_DAYS=${KEEP_DAYS:-7}
DATABASES=$(get BACKUP_DATABASES)

run_in() { # run_in <image> <docker run args...>  (perintah di $SCRIPT)
  local image=$1; shift
  docker run --rm --network "$NETWORK" "$@" --entrypoint sh "$image" -c "$SCRIPT"
}

case "$MODE" in
# -----------------------------------------------------------------------------
setup)
  ROOT_USER=$(need MINIO_ROOT_USER); ROOT_PASS=$(need MINIO_ROOT_PASSWORD)
  if [ -z "$(get BACKUP_S3_ACCESS_KEY)" ]; then
    {
      echo ""
      echo "# Backup Postgres ke object storage (scripts/backup-to-minio.sh)"
      echo "BACKUP_S3_ACCESS_KEY=agilix-backup-$(openssl rand -hex 4)"
      echo "BACKUP_S3_SECRET_KEY=$(openssl rand -hex 24)"
    } >> "$ENV"
    echo "   + BACKUP_S3_ACCESS_KEY/SECRET_KEY ditambahkan ke $ENV"
  fi
  ACCESS=$(need BACKUP_S3_ACCESS_KEY); SECRET=$(need BACKUP_S3_SECRET_KEY)
  POLICY_JSON=$(cat <<EOF
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["s3:GetBucketLocation","s3:ListBucket"],"Resource":["arn:aws:s3:::${BUCKET}"]},
 {"Effect":"Allow","Action":["s3:GetObject","s3:PutObject"],"Resource":["arn:aws:s3:::${BUCKET}/*"]}
]}
EOF
)
  SCRIPT='
    set -e
    mc alias set local "$S3_URL" "$ROOT_USER" "$ROOT_PASS" >/dev/null
    mc mb --ignore-existing "local/$BUCKET"
    mc anonymous set none "local/$BUCKET" >/dev/null
    # Aturan hapus otomatis selalu ditulis ulang, jadi perubahan RETENTION ikut berlaku
    mc ilm rule rm --all --force "local/$BUCKET" >/dev/null 2>&1 || true
    mc ilm rule add --expire-days "$RETENTION" "local/$BUCKET" >/dev/null
    printf "%s" "$POLICY_JSON" > /tmp/p.json
    mc admin policy create local agilix-backup-rw /tmp/p.json
    mc admin user add local "$ACCESS" "$SECRET"
    mc admin policy attach local agilix-backup-rw --user "$ACCESS" 2>/dev/null || true
  '
  S3_URL=$S3_URL ROOT_USER=$ROOT_USER ROOT_PASS=$ROOT_PASS BUCKET=$BUCKET RETENTION=$RETENTION \
  ACCESS=$ACCESS SECRET=$SECRET POLICY_JSON=$POLICY_JSON \
    run_in "$MC_IMAGE" -e S3_URL -e ROOT_USER -e ROOT_PASS -e BUCKET -e RETENTION -e ACCESS -e SECRET -e POLICY_JSON
  echo "✅ Bucket $BUCKET (privat, hapus otomatis > $RETENTION hari) + user backup siap"
  ;;
# -----------------------------------------------------------------------------
run)
  PG_PASS=$(need AGILIX_BACKUP_PASSWORD)
  ACCESS=$(need BACKUP_S3_ACCESS_KEY); SECRET=$(need BACKUP_S3_SECRET_KEY)
  echo "==> $(date '+%F %T') dump database dari $PG_HOST"

  # 1) Dump tiap database ke volume lokal: by-db/<db>/<db>-YYYYMMDD.sql.gz
  #    Ditulis ke .partial dulu, baru di-rename kalau sukses.
  SCRIPT='
    set -eu; set -o pipefail
    export PGHOST="$PG_HOST" PGUSER=agilix_backup PGPASSWORD="$PG_PASS" PGDATABASE=postgres
    if [ -z "$DATABASES" ]; then
      DATABASES=$(psql -Atq -c "SELECT datname FROM pg_database d
        WHERE NOT datistemplate AND datallowconn
          AND pg_has_role(current_user, d.datdba, '\''MEMBER'\'')
          AND d.datdba <> (SELECT oid FROM pg_roles WHERE rolname = current_user)
        ORDER BY 1")
    fi
    [ -n "$DATABASES" ] || { echo "❌ tidak ada database untuk di-backup"; exit 1; }
    DAY=$(TZ=Asia/Jakarta date +%Y%m%d)
    FAILED=0
    for DB in $DATABASES; do
      mkdir -p "/backups/by-db/$DB"
      OUT="/backups/by-db/$DB/$DB-$DAY.sql.gz"
      if pg_dump -d "$DB" | gzip -6 > "$OUT.partial"; then
        mv "$OUT.partial" "$OUT"
        echo "   ✓ $DB  $(du -h "$OUT" | cut -f1)"
      else
        rm -f "$OUT.partial"; echo "   ✗ $DB gagal di-dump"; FAILED=1
      fi
    done
    # Hapus salinan lokal yang lebih tua dari KEEP_DAYS hari
    find /backups/by-db -type f -name "*.sql.gz" -mtime +"$KEEP_DAYS" -delete
    exit $FAILED
  '
  DUMP_OK=1
  PG_HOST=$PG_HOST PG_PASS=$PG_PASS DATABASES=$DATABASES KEEP_DAYS=$KEEP_DAYS \
    run_in "$PG_IMAGE" -e PG_HOST -e PG_PASS -e DATABASES -e KEEP_DAYS -v "$VOLUME:/backups" \
    || DUMP_OK=0

  # 2) Upload ke bucket: <bucket>/<db>/<db>-YYYYMMDD.sql.gz
  #    Tanpa --remove: file yang sudah dihapus di lokal tetap ada di bucket
  #    (umur objek diatur aturan ILM bucket).
  echo "==> upload ke $S3_URL/$BUCKET"
  SCRIPT='
    set -e
    mc alias set dst "$S3_URL" "$ACCESS" "$SECRET" >/dev/null
    mc mirror --overwrite --exclude "*.partial" /backups/by-db "dst/$BUCKET"
  '
  S3_URL=$S3_URL ACCESS=$ACCESS SECRET=$SECRET BUCKET=$BUCKET \
    run_in "$MC_IMAGE" -e S3_URL -e ACCESS -e SECRET -e BUCKET -v "$VOLUME:/backups:ro"

  if [ "$DUMP_OK" = 1 ]; then
    echo "✅ $(date '+%F %T') selesai"
  else
    echo "⚠️  $(date '+%F %T') selesai, tapi ada database yang GAGAL di-dump (lihat ✗ di atas)" >&2
    exit 1
  fi
  ;;
# -----------------------------------------------------------------------------
list)
  ACCESS=$(need BACKUP_S3_ACCESS_KEY); SECRET=$(need BACKUP_S3_SECRET_KEY)
  SCRIPT='
    mc alias set dst "$S3_URL" "$ACCESS" "$SECRET" >/dev/null
    mc ls --recursive "dst/$BUCKET"
  '
  S3_URL=$S3_URL ACCESS=$ACCESS SECRET=$SECRET BUCKET=$BUCKET \
    run_in "$MC_IMAGE" -e S3_URL -e ACCESS -e SECRET -e BUCKET
  ;;
*)
  echo "Pemakaian: $0 setup|run|list" >&2; exit 1 ;;
esac
