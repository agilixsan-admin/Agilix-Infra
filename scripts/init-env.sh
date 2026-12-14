#!/usr/bin/env bash
# =============================================================================
# Membuat file .env dari .env.example dengan secret acak yang saling cocok:
#   data-tier/.env  → password Postgres, Redis, MinIO root
#   console/.env    → password DB/Redis diambil dari data-tier, JWT acak
#   saji-demo/.env  → password DB diambil dari data-tier, JWT + key MinIO acak
#
# File yang sudah ada TIDAK ditimpa. Nilai <...> tetap harus diisi manual.
#   bash scripts/init-env.sh
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

gen()       { openssl rand -hex 24; }   # 48 karakter
gen_short() { openssl rand -hex 8; }    # 16 karakter (access key MinIO)

render() {
  local src=$1 dst=$2 line name ref
  if [ -f "$dst" ]; then
    echo "   - $dst sudah ada, dilewati"
    return
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^([A-Z0-9_]+)=__GEN__$ ]]; then
      echo "${BASH_REMATCH[1]}=$(gen)"
    elif [[ "$line" =~ ^([A-Z0-9_]+)=__GEN_SHORT__$ ]]; then
      echo "${BASH_REMATCH[1]}=$(gen_short)"
    elif [[ "$line" =~ ^([A-Z0-9_]+)=__REF:([A-Z0-9_]+)__$ ]]; then
      name=${BASH_REMATCH[1]}
      ref=${BASH_REMATCH[2]}
      [ -n "${!ref:-}" ] || { echo "❌ $ref tidak ada di data-tier/.env" >&2; exit 1; }
      echo "$name=${!ref}"
    else
      echo "$line"
    fi
  done < "$src" > "$dst"
  chmod 600 "$dst"
  echo "   + $dst dibuat"
}

echo "==> Membuat file .env"
render data-tier/.env.example data-tier/.env

set -a
# shellcheck disable=SC1091
source data-tier/.env
set +a

render console/.env.example   console/.env
render saji-demo/.env.example saji-demo/.env

echo
echo "Nilai yang masih harus diisi manual:"
grep -Hn '^[^#].*<[^>]*>' console/.env saji-demo/.env || echo "   (tidak ada)"
echo
echo "Simpan isi data-tier/.env di password manager (password root Postgres & MinIO)."
