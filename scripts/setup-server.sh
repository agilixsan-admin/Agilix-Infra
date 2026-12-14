#!/usr/bin/env bash
# =============================================================================
# Setup awal server internal Agilix — Ubuntu 24.04, dijalankan SEKALI sebagai root.
#   sudo bash scripts/setup-server.sh
#
# Yang dilakukan (aman dijalankan ulang):
#   1. Update OS, paket dasar, timezone Asia/Jakarta, unattended-upgrades
#   2. User "deploy" (sudo + docker), SSH key disalin dari root
#   3. Firewall UFW: hanya 22, 80, 443
#   4. Swap 2 GB + sysctl
#   5. Docker + rotasi log
#   6. Docker Swarm 1 node + overlay network infra_net & agilix_network
#   7. Blokir akses publik ke port Swarm ingress POS (4501), yang melewati UFW
#   8. Certbot + folder kerja
#
# TIDAK mematikan login root/password SSH otomatis (hindari terkunci).
# Lakukan manual setelah login sebagai deploy berhasil (lihat README).
# =============================================================================
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "Jalankan sebagai root (sudo)."; exit 1; }

DEPLOY_USER=deploy
export DEBIAN_FRONTEND=noninteractive

echo "==> [1/8] Update OS & paket dasar"
apt-get update -y
apt-get upgrade -y
apt-get install -y ca-certificates curl git ufw fail2ban unattended-upgrades \
  certbot jq htop
timedatectl set-timezone Asia/Jakarta
dpkg-reconfigure -f noninteractive unattended-upgrades

echo "==> [2/8] User $DEPLOY_USER"
if ! id "$DEPLOY_USER" >/dev/null 2>&1; then
  adduser --disabled-password --gecos "" "$DEPLOY_USER"
fi
usermod -aG sudo "$DEPLOY_USER"
echo "$DEPLOY_USER ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/90-$DEPLOY_USER
chmod 440 /etc/sudoers.d/90-$DEPLOY_USER
install -d -m 700 -o "$DEPLOY_USER" -g "$DEPLOY_USER" /home/$DEPLOY_USER/.ssh
if [ -f /root/.ssh/authorized_keys ]; then
  touch /home/$DEPLOY_USER/.ssh/authorized_keys
  cat /root/.ssh/authorized_keys /home/$DEPLOY_USER/.ssh/authorized_keys | sort -u \
    > /tmp/ak && mv /tmp/ak /home/$DEPLOY_USER/.ssh/authorized_keys
  chown "$DEPLOY_USER:$DEPLOY_USER" /home/$DEPLOY_USER/.ssh/authorized_keys
  chmod 600 /home/$DEPLOY_USER/.ssh/authorized_keys
fi

echo "==> [3/8] Firewall UFW"
ufw allow OpenSSH
ufw allow 80/tcp
ufw allow 443/tcp
ufw --force enable

echo "==> [4/8] Swap 2 GB + sysctl"
if ! swapon --show | grep -q /swapfile; then
  fallocate -l 2G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
cat > /etc/sysctl.d/99-agilix.conf <<'EOF'
vm.swappiness=10
vm.overcommit_memory=1
EOF
sysctl --system >/dev/null

echo "==> [5/8] Docker"
if ! command -v docker >/dev/null; then
  curl -fsSL https://get.docker.com | sh
fi
mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
EOF
systemctl restart docker
usermod -aG docker "$DEPLOY_USER"

echo "==> [6/8] Docker Swarm + overlay network"
if [ "$(docker info --format '{{.Swarm.LocalNodeState}}')" != "active" ]; then
  ADDR=$(ip route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')
  docker swarm init --advertise-addr "$ADDR"
fi
for NET in infra_net agilix_network; do
  docker network inspect "$NET" >/dev/null 2>&1 || \
    docker network create -d overlay --attachable "$NET"
done

echo "==> [7/8] Blokir port Swarm ingress dari internet (DOCKER-USER)"
# Port yang dipublish Swarm (mode ingress) TIDAK melewati UFW.
# Rule dipasang ulang setiap Docker start lewat systemd.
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

echo "==> [8/8] Folder kerja + certbot"
install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" /opt/agilix
install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" /home/agilix-data-tier/console-prod
install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" /home/$DEPLOY_USER/agilix-pos
install -d /var/www/certbot
install -d /etc/letsencrypt/renewal-hooks/deploy

echo
echo "✅ Setup server selesai."
echo "   Berikutnya: login sebagai '$DEPLOY_USER' (ssh $DEPLOY_USER@<IP_SERVER>)"
echo "   lalu taruh folder agilix-infra di /opt/agilix/infra (lihat README)."
