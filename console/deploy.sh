#!/usr/bin/env bash
# =============================================================================
# Migrasi + deploy console service dari image GHCR.
#
# Image dibangun oleh CI repo console (ghcr.io/agilixsan-admin/agilix-console-service).
# Server tidak menerima source code dan tidak build apa pun.
#
# Dipanggil otomatis oleh job "deploy" di CI console (sebagai user deploy):
#   /opt/agilix/infra/console/deploy.sh ghcr.io/agilixsan-admin/agilix-console-service:sha-xxxxxxx
#
# Manual:
#   deploy.sh <image>           # migrasi + deploy (juga untuk rollback ke tag lama)
#   deploy.sh <image> --seed    # + seed super admin & email template
#   deploy.sh --seed            # seed saja, memakai image yang sedang jalan
#
# User yang menjalankan harus bisa membaca console/.env (lihat panduan:
# chgrp deploy + chmod 640) dan sudah "docker login ghcr.io" kalau image
# belum ada di server.
# =============================================================================
set -euo pipefail

INFRA=/opt/agilix/infra
ENV_FILE=$INFRA/console/.env
SERVICE=console_app-console

[ -r "$ENV_FILE" ] || { echo "❌ $ENV_FILE tidak ada / tidak bisa dibaca user $(id -un)" >&2; exit 1; }

IMAGE=""
SEED=0
for arg in "$@"; do
  case "$arg" in
    --seed) SEED=1 ;;
    -*) echo "❌ opsi tidak dikenal: $arg" >&2; exit 1 ;;
    *) IMAGE=$arg ;;
  esac
done

run_in_image() {
  docker run --rm --network infra_net --env-file "$ENV_FILE" "$1" "${@:2}"
}

# --- Seed saja, image yang sedang jalan -------------------------------------
if [ -z "$IMAGE" ]; then
  [ "$SEED" = 1 ] || { echo "Pemakaian: $0 <image> [--seed] | $0 --seed" >&2; exit 1; }
  IMAGE=$(docker service inspect "$SERVICE" --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' 2>/dev/null | cut -d@ -f1)
  [ -n "$IMAGE" ] || { echo "❌ $SERVICE belum terdeploy" >&2; exit 1; }
  echo "==> Seed memakai image yang sedang jalan: $IMAGE"
  run_in_image "$IMAGE" node dist/seed.js
  echo "✅ Seed selesai"
  exit 0
fi

# --- Deploy -------------------------------------------------------------------
echo "==> Tarik image $IMAGE"
if ! docker pull "$IMAGE"; then
  docker image inspect "$IMAGE" >/dev/null 2>&1 \
    || { echo "❌ Gagal menarik image. Sudah docker login ghcr.io?" >&2; exit 1; }
  echo "    (pakai image yang sudah ada di server)"
fi

echo "==> Migrasi database (dist/migrate.js)"
run_in_image "$IMAGE" node dist/migrate.js

if [ "$SEED" = 1 ]; then
  echo "==> Seed super admin + email template"
  run_in_image "$IMAGE" node dist/seed.js
fi

echo "==> Deploy stack console"
CONSOLE_IMAGE=$IMAGE docker stack deploy --with-registry-auth \
  -c "$INFRA/console/stack.yml" console

echo "==> Menunggu service stabil"
OK=0
for i in $(seq 1 36); do
  REPLICAS=$(docker service ls --filter name=$SERVICE --format '{{.Replicas}}')
  RUNNING=$(docker service inspect $SERVICE --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' | cut -d@ -f1)
  STATE=$(docker service inspect $SERVICE --format '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}')
  echo "    $REPLICAS  update:${STATE:-baru} ($i/36)"
  if [ "$RUNNING" = "$IMAGE" ] && [ "$REPLICAS" = "1/1" ] && [[ "$STATE" == "" || "$STATE" == "completed" ]]; then
    OK=1; break
  fi
  [[ "$STATE" == rollback_* ]] && break
  sleep 5
done

if [ "$OK" != 1 ]; then
  echo "❌ Console tidak stabil dengan image baru (status: ${STATE:-?})" >&2
  docker service ps --no-trunc $SERVICE | head -5 >&2
  exit 1
fi

echo "==> Bersihkan image lama (>72 jam)"
docker image prune -af --filter "until=72h" >/dev/null || true

echo "✅ Console terdeploy: $IMAGE"
echo "   Rollback: $0 <image tag sebelumnya>"
