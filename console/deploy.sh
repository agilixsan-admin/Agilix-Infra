#!/usr/bin/env bash
# =============================================================================
# Build + migrasi + deploy console service.
#
# Source console dikirim CI (workflow repo console) ke:
#   /home/agilix-data-tier/console-prod
# Jalankan setelah CI selesai:
#   /opt/agilix/infra/console/deploy.sh          # build + migrate + deploy
#   /opt/agilix/infra/console/deploy.sh --seed   # + seed super admin & email template
# =============================================================================
set -euo pipefail

SRC=${CONSOLE_SRC:-/home/agilix-data-tier/console-prod}
INFRA=/opt/agilix/infra
ENV_FILE=$INFRA/console/.env
TAG=$(date +%Y%m%d-%H%M%S)

[ -f "$ENV_FILE" ] || { echo "❌ $ENV_FILE belum ada. Jalankan scripts/init-env.sh"; exit 1; }
[ -f "$SRC/Dockerfile" ] || { echo "❌ Source console tidak ada di $SRC"; exit 1; }

echo "==> Build image agilix-console:$TAG"
docker build -t "agilix-console:$TAG" -t agilix-console:latest "$SRC"

echo "==> Migrasi database (dist/migrate.js, langsung ke Postgres)"
docker run --rm --network infra_net --env-file "$ENV_FILE" \
  "agilix-console:$TAG" node dist/migrate.js

if [ "${1:-}" = "--seed" ]; then
  echo "==> Seed super admin + email template"
  docker run --rm --network infra_net --env-file "$ENV_FILE" \
    "agilix-console:$TAG" node dist/seed.js
fi

echo "==> Deploy stack console"
# --resolve-image never: image lokal (tidak di registry) pada Swarm 1 node
TAG=$TAG docker stack deploy --resolve-image never \
  -c "$INFRA/console/stack.yml" console

echo "==> Menunggu service stabil"
for i in $(seq 1 30); do
  REPLICAS=$(docker service ls --filter name=console_app-console --format '{{.Replicas}}')
  echo "    $REPLICAS ($i/30)"
  [ "${REPLICAS%%/*}" = "1" ] && [ "${REPLICAS##*/}" = "1" ] && break
  sleep 5
done

echo "==> Bersihkan image console lama (>72 jam)"
docker image prune -f --filter "until=72h" >/dev/null

echo "✅ Console agilix-console:$TAG terdeploy"
echo "   Cek: curl -s https://api-invoice.agilix.id/api/v1/health"
echo "   Rollback: docker service rollback console_app-console"
