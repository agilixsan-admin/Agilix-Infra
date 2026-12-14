#!/usr/bin/env bash
# =============================================================================
# Siapkan MinIO untuk POS demo:
#   - bucket saji-demo: file bisa dibuka publik via https://s3.agilix.id/saji-demo/<path>,
#     tapi isi bucket TIDAK bisa di-list publik
#   - user khusus POS (S3_ACCESS_KEY_ID dari saji-demo/.env) yang hanya bisa
#     akses bucket saji-demo. POS tidak memakai akun root MinIO.
# Aman dijalankan ulang.
#   bash scripts/minio-init.sh
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

# Ambil hanya nilai yang dibutuhkan (jangan "source" seluruh .env: nilai
# seperti <host-smtp> atau berisi spasi akan dianggap perintah shell).
get() {
  local v
  v=$(grep -E "^$1=" "$2" | tail -1 | cut -d= -f2-)
  [ -n "$v" ] || { echo "❌ $1 kosong/tidak ada di $2" >&2; exit 1; }
  printf '%s' "$v"
}
MINIO_ROOT_USER=$(get MINIO_ROOT_USER data-tier/.env)
MINIO_ROOT_PASSWORD=$(get MINIO_ROOT_PASSWORD data-tier/.env)
S3_ACCESS_KEY_ID=$(get S3_ACCESS_KEY_ID saji-demo/.env)
S3_SECRET_ACCESS_KEY=$(get S3_SECRET_ACCESS_KEY saji-demo/.env)
S3_BUCKET=$(get S3_BUCKET saji-demo/.env)
export MINIO_ROOT_USER MINIO_ROOT_PASSWORD S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY S3_BUCKET

POLICY_NAME="${S3_BUCKET}-rw"

# JSON kebijakan dikirim lewat env var lalu ditulis di dalam container
# (tanpa bind mount file sementara).
POLICY_JSON=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:GetBucketLocation", "s3:ListBucket", "s3:ListBucketMultipartUploads"],
      "Resource": ["arn:aws:s3:::${S3_BUCKET}"]
    },
    {
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject",
                 "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"],
      "Resource": ["arn:aws:s3:::${S3_BUCKET}/*"]
    }
  ]
}
EOF
)

# Akses publik (tanpa login): HANYA baca file yang URL-nya diketahui.
# Listing isi bucket TIDAK diizinkan (mode "download" bawaan MinIO
# mengizinkan listing, sehingga nama semua file tenant bisa terlihat).
ANON_JSON=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {"AWS": ["*"]},
      "Action": ["s3:GetObject"],
      "Resource": ["arn:aws:s3:::${S3_BUCKET}/*"]
    }
  ]
}
EOF
)
export POLICY_NAME POLICY_JSON ANON_JSON

docker run --rm --network agilix_network \
  -e MINIO_ROOT_USER -e MINIO_ROOT_PASSWORD \
  -e S3_ACCESS_KEY_ID -e S3_SECRET_ACCESS_KEY -e S3_BUCKET -e POLICY_NAME -e POLICY_JSON -e ANON_JSON \
  --entrypoint sh pgsty/mc:RELEASE.2026-12-07T07-00-00Z -c '
    set -e
    mc alias set local http://agilix-minio:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD"
    mc mb --ignore-existing "local/$S3_BUCKET"
    printf "%s" "$ANON_JSON" > /tmp/anon.json
    mc anonymous set-json /tmp/anon.json "local/$S3_BUCKET"
    printf "%s" "$POLICY_JSON" > /tmp/policy.json
    mc admin policy create local "$POLICY_NAME" /tmp/policy.json
    mc admin user add local "$S3_ACCESS_KEY_ID" "$S3_SECRET_ACCESS_KEY"
    mc admin policy attach local "$POLICY_NAME" --user "$S3_ACCESS_KEY_ID" 2>/dev/null || true
    echo "--- user:"; mc admin user info local "$S3_ACCESS_KEY_ID"
  '

echo "✅ MinIO siap: bucket $S3_BUCKET + user POS ($S3_ACCESS_KEY_ID)"
