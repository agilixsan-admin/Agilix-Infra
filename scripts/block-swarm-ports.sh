#!/usr/bin/env bash
# =============================================================================
# Blokir akses dari internet ke port Swarm ingress yang tidak boleh publik
# (saat ini: 4501, port POS yang dipublish oleh workflow repo POS).
#
# Port yang dipublish Swarm (mode ingress) TIDAK melewati UFW, jadi diblokir di
# chain DOCKER-USER. Rule dipasang ulang setiap Docker start lewat systemd.
# Akses dari Nginx (lewat overlay network) tidak terpengaruh.
#
# Dipanggil oleh setup-server.sh. Di server bersama (stg), jalankan sendiri:
#   sudo bash scripts/block-swarm-ports.sh
# Aman dijalankan ulang.
# =============================================================================
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "Jalankan sebagai root (sudo)."; exit 1; }

cat > /usr/local/sbin/agilix-docker-user-fw.sh <<'EOF'
#!/bin/sh
# Blokir akses dari interface publik ke port ingress Swarm yang tidak boleh publik.
IFACE=$(ip route show default | awk '{print $5; exit}')
for PORT in 4501; do
  iptables -C DOCKER-USER -i "$IFACE" -p tcp -m conntrack --ctorigdstport "$PORT" --ctdir ORIGINAL -j DROP 2>/dev/null || \
  iptables -I DOCKER-USER -i "$IFACE" -p tcp -m conntrack --ctorigdstport "$PORT" --ctdir ORIGINAL -j DROP
done
EOF
chmod 755 /usr/local/sbin/agilix-docker-user-fw.sh

cat > /etc/systemd/system/agilix-docker-user-fw.service <<'EOF'
[Unit]
Description=Agilix: blokir port Swarm ingress dari internet
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStartPre=/bin/sleep 5
ExecStart=/usr/local/sbin/agilix-docker-user-fw.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now agilix-docker-user-fw.service
echo "✅ Port 4501 diblokir dari internet (DOCKER-USER)"
