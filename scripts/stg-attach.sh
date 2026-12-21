#!/usr/bin/env bash
# =============================================================================
# Server bersama: sambungkan service eplant yang dipakai Agilix, TANPA
# mengubah file stack eplant.
#
#   stg_postgres → network infra_net + agilix_network
#   stg_nginx    → network infra_net + agilix_network
#                  + mount file /opt/agilix/nginx-active/agilix.conf
#                    → /etc/nginx/conf.d/agilix.conf (ro, otomatis dimuat
#                    oleh "include conf.d/*.conf" milik eplant)
#
# Perubahan dilakukan lewat "docker service update", jadi tetap ada selama
# eplant hanya meng-update image frontend/backend. Kalau stack stg di-deploy
# ulang penuh ("docker stack deploy ... stg"), sambungan ini hilang:
# jalankan script ini lagi.
#
#   bash scripts/stg-attach.sh            # cek saja, tidak mengubah apa pun
#   bash scripts/stg-attach.sh postgres   # sambungkan stg_postgres (RESTART DB)
#   bash scripts/stg-attach.sh nginx      # sambungkan stg_nginx (restart nginx)
#   bash scripts/stg-attach.sh all        # keduanya
#
# Service yang sudah tersambung lengkap tidak disentuh (tidak di-restart).
# =============================================================================
set -euo pipefail

NETS=(infra_net agilix_network)
MOUNT_SRC=/opt/agilix/nginx-active/agilix.conf
MOUNT_DST=/etc/nginx/conf.d/agilix.conf
MODE=${1:-check}

net_id() { docker network inspect -f '{{.Id}}' "$1"; }

missing_nets() {
  local svc=$1 have n id
  have=$(docker service inspect -f '{{range .Spec.TaskTemplate.Networks}}{{.Target}} {{end}}' "$svc")
  for n in "${NETS[@]}"; do
    id=$(net_id "$n")
    [[ " $have " == *" $id "* || " $have " == *" $n "* ]] || printf '%s ' "$n"
  done
}

has_mount() {
  docker service inspect -f '{{range .Spec.TaskTemplate.ContainerSpec.Mounts}}{{.Target}} {{end}}' stg_nginx \
    | tr ' ' '\n' | grep -qx "$MOUNT_DST"
}

net_status() { local m; m=$(missing_nets "$1"); [ -n "$m" ] && echo "KURANG network: $m" || echo "network OK"; }

status() {
  echo "stg_postgres : $(net_status stg_postgres)"
  echo "stg_nginx    : $(net_status stg_nginx) | mount agilix.conf: $(has_mount && echo OK || echo BELUM ADA)"
}

attach_postgres() {
  local m args=()
  m=$(missing_nets stg_postgres)
  [ -n "$m" ] || { echo "stg_postgres sudah tersambung, dilewati"; return; }
  for n in $m; do args+=(--network-add "$n"); done
  echo "==> stg_postgres: tambah network $m (database restart sebentar)"
  docker service update --quiet "${args[@]}" stg_postgres
}

attach_nginx() {
  local m args=()
  [ -f "$MOUNT_SRC" ] || { echo "❌ $MOUNT_SRC belum ada (lihat SERVER-STG.md langkah 7.1)" >&2; exit 1; }
  m=$(missing_nets stg_nginx)
  for n in $m; do args+=(--network-add "$n"); done
  has_mount || args+=(--mount-add "type=bind,source=$MOUNT_SRC,target=$MOUNT_DST,readonly")
  [ ${#args[@]} -gt 0 ] || { echo "stg_nginx sudah tersambung, dilewati"; return; }
  echo "==> stg_nginx: ${args[*]} (nginx restart sebentar)"
  docker service update --quiet "${args[@]}" stg_nginx
}

case "$MODE" in
  check)    status ;;
  postgres) attach_postgres; status ;;
  nginx)    attach_nginx; status ;;
  all)      attach_postgres; attach_nginx; status ;;
  *) echo "Pemakaian: $0 [check|postgres|nginx|all]" >&2; exit 1 ;;
esac
