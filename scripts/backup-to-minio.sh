#!/usr/bin/env bash
# =============================================================================
# Salin backup Postgres (volume agilix-data_backups) ke object storage S3.
#
# Default tujuannya MinIO Agilix sendiri (bucket privat "agilix-backups").
# CATATAN: MinIO ini ada di server & disk yang sama — melindungi dari salah
# hapus/data rusak, TIDAK dari server/disk rusak. Untuk off-site, cukup isi
# BACKUP_S3_URL/KEY ke layanan S3 lain (R2, S3, MinIO server lain); script
# yang sama tetap dipakai.
#
#   bash scripts/backup-to-minio.sh setup   # sekali: bucket + user khusus backup
#   bash scripts/backup-to-minio.sh run     # salin backup (dipanggil cron)
#   bash scripts/backup-to-minio.sh list    # lihat isi bucket backup
#
# Cron (user developer_sag), setelah backup harian 02:00:
#   30 2 * * * bash /opt/agilix/infra/scripts/backup-to-minio.sh run >> $HOME/agilix-backup-minio.log 2>&1
#
# Nilai di data-tier/.env (dibuat otomatis oleh "setup" kalau belum ada):
#   BACKUP_S3_URL         default http://agilix-minio:9000
#   BACKUP_S3_BUCKET      default agilix-backups
#   BACKUP_S3_ACCESS_KEY / BACKUP_S3_SECRET_KEY   user MinIO khusus backup
#   BACKUP_S3_RETENTION_DAYS  default 120 (objek lebih tua dihapus otomatis)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

ENV=data-tier/.env
MC_IMAGE=pgsty/mc:RELEASE.2026-12-07T07-00-00Z
VOLUME=agilix-data_backups
NETWORK=agilix_network
MODE=${1:-}

[ -f "$ENV" ] || { echo "❌ $ENV belum ada" >&2; exit 1; }

get() { grep -E "^$1=" "$ENV" | tail -1 | cut -d= -f2- || true; }
need() { local v; v=$(get "$1"); [ -n "$v" ] || { echo "❌ $1 kosong di $ENV" >&2; exit 1; }; printf '%s' "$v"; }

S3_URL=$(get BACKUP_S3_URL);      S3_URL=${S3_URL:-http://agilix-minio:9000}
BUCKET=$(get BACKUP_S3_BUCKET);   BUCKET=${BUCKET:-agilix-backups}
RETENTION=$(get BACKUP_S3_RETENTION_DAYS); RETENTION=${RETENTION:-120}

mc_run() {
  docker run --rm --network "$NETWORK" "$@" --entrypoint sh "$MC_IMAGE" -c "$MC_SCRIPT"
}

case "$MODE" in
# -----------------------------------------------------------------------------
setup)
  # Hanya untuk MinIO Agilix sendiri (butuh akun root MinIO).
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
  MC_SCRIPT='
    set -e
    mc alias set local "$S3_URL" "$ROOT_USER" "$ROOT_PASS" >/dev/null
    mc mb --ignore-existing "local/$BUCKET"
    mc anonymous set none "local/$BUCKET" >/dev/null
    mc ilm rule ls "local/$BUCKET" 2>/dev/null | grep -q "Expiration" \
      || mc ilm rule add --expire-days "$RETENTION" "local/$BUCKET"
    printf "%s" "$POLICY_JSON" > /tmp/p.json
    mc admin policy create local agilix-backup-rw /tmp/p.json
    mc admin user add local "$ACCESS" "$SECRET"
    mc admin policy attach local agilix-backup-rw --user "$ACCESS" 2>/dev/null || true
    echo "--- user backup:"; mc admin user info local "$ACCESS"
  '
  S3_URL=$S3_URL ROOT_USER=$ROOT_USER ROOT_PASS=$ROOT_PASS BUCKET=$BUCKET RETENTION=$RETENTION \
  ACCESS=$ACCESS SECRET=$SECRET POLICY_JSON=$POLICY_JSON \
    mc_run -e S3_URL -e ROOT_USER -e ROOT_PASS -e BUCKET -e RETENTION -e ACCESS -e SECRET -e POLICY_JSON
  echo "✅ Bucket $BUCKET (privat, hapus otomatis > $RETENTION hari) + user backup siap"
  ;;
# -----------------------------------------------------------------------------
run)
  ACCESS=$(need BACKUP_S3_ACCESS_KEY); SECRET=$(need BACKUP_S3_SECRET_KEY)
  echo "==> $(date '+%F %T') salin backup ke $S3_URL/$BUCKET/postgres"
  # Tanpa --remove: file yang dirotasi/hilang di server TIDAK ikut terhapus di
  # bucket (kalau volume lokal rusak, salinan di bucket tetap aman).
  # Umur objek diatur oleh aturan ILM bucket (setup).
  # last/ dilewati: isinya sama dengan daily/.
  MC_SCRIPT='
    set -e
    mc alias set dst "$S3_URL" "$ACCESS" "$SECRET" >/dev/null
    mc mirror --overwrite --exclude "last/*" /backups "dst/$BUCKET/postgres"
  '
  S3_URL=$S3_URL ACCESS=$ACCESS SECRET=$SECRET BUCKET=$BUCKET \
    mc_run -e S3_URL -e ACCESS -e SECRET -e BUCKET -v "$VOLUME:/backups:ro"
  echo "✅ $(date '+%F %T') selesai"
  ;;
# -----------------------------------------------------------------------------
list)
  ACCESS=$(need BACKUP_S3_ACCESS_KEY); SECRET=$(need BACKUP_S3_SECRET_KEY)
  MC_SCRIPT='
    mc alias set dst "$S3_URL" "$ACCESS" "$SECRET" >/dev/null
    mc ls --recursive "dst/$BUCKET/postgres"
  '
  S3_URL=$S3_URL ACCESS=$ACCESS SECRET=$SECRET BUCKET=$BUCKET \
    mc_run -e S3_URL -e ACCESS -e SECRET -e BUCKET
  ;;
*)
  echo "Pemakaian: $0 setup|run|list" >&2; exit 1 ;;
esac
