#!/usr/bin/env bash
# Runs inside the build VM: install Docker, bake the Harbor offline installer and
# pre-load its component images, install the first-boot bootstrap, then generalize.
set -euxo pipefail

HARBOR_VERSION="${HARBOR_VERSION:?HARBOR_VERSION not set}"
export DEBIAN_FRONTEND=noninteractive

# Wait for cloud-init to finish so apt/dpkg is not locked
sudo cloud-init status --wait || true

sudo apt-get update
sudo apt-get install -y docker.io docker-compose-v2 openssl gettext-base ca-certificates curl
sudo systemctl enable --now docker

if [ "$HARBOR_VERSION" = "latest" ]; then
  HARBOR_VERSION="$(curl -fsSL https://api.github.com/repos/goharbor/harbor/releases/latest \
    | grep -oP '"tag_name":\s*"\K[^"]+')"
fi
echo "Harbor version: $HARBOR_VERSION"

curl -fL -o /tmp/harbor.tgz \
  "https://github.com/goharbor/harbor/releases/download/${HARBOR_VERSION}/harbor-offline-installer-${HARBOR_VERSION}.tgz"
sudo tar -xzf /tmp/harbor.tgz -C /opt
rm -f /tmp/harbor.tgz

# Pre-load component images so first boot is fast and needs no internet
sudo docker load -i /opt/harbor/harbor.*.tar.gz

# Bootstrap (first-boot service)
sudo mkdir -p /opt/harbor-bootstrap /etc/harbor/tls
sudo mv /tmp/firstboot.sh /tmp/harbor-start.sh /opt/harbor-bootstrap/
sudo chmod +x /opt/harbor-bootstrap/firstboot.sh /opt/harbor-bootstrap/harbor-start.sh
sudo mv /tmp/harbor-firstboot.service /etc/systemd/system/harbor-firstboot.service
sudo mv /tmp/harbor.service /etc/systemd/system/harbor.service
sudo systemctl enable harbor-firstboot.service harbor.service

# Generalize: let cloud-init run fresh on the real zCompute instance
sudo cloud-init clean --logs || true
sudo truncate -s 0 /etc/machine-id || true
sudo rm -f /var/lib/dbus/machine-id
sudo rm -f /etc/ssh/ssh_host_*
sudo rm -f /home/packer/.ssh/authorized_keys
sudo apt-get clean
sudo rm -rf /tmp/* /var/tmp/* /var/log/cloud-init*.log
