#!/bin/sh
# Dipanggil certbot setelah sertifikat berhasil diperpanjang.
# Pasang sekali:
#   sudo install -m 755 scripts/certbot-renew-hook.sh \
#     /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
# Reload Nginx (SIGHUP) tanpa restart container.
for ID in $(docker ps -q -f name=infra_nginx); do
  docker kill -s HUP "$ID"
done
