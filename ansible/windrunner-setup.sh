#!/bin/sh
# Idempotent windrunner setup for the proxmox-node-updates job; run as deschain
# (ssh ican 'bash -s' < ansible/windrunner-setup.sh); the systemd step calls sudo.
set -eu

REPO=~/homelab/homelab-kubernetes
VENV=~/.local/share/proxmox-maintenance/venv
BIN=~/.local/bin
SOPS_VERSION=3.13.3
ANSIBLE_CORE_VERSION=2.22.1

mkdir -p "$BIN"

# sops --version also advertises the latest release on its second line, so compare the first one.
if [ ! -x "$BIN/sops" ] || [ "$("$BIN/sops" --version 2>/dev/null | head -1 | awk '{print $2}')" != "$SOPS_VERSION" ]; then
  curl -fsSL "https://github.com/getsops/sops/releases/download/v${SOPS_VERSION}/sops-v${SOPS_VERSION}.linux.amd64" -o "$BIN/.sops.new"
  chmod 700 "$BIN/.sops.new"
  mv "$BIN/.sops.new" "$BIN/sops"
fi

# An OS python bump leaves bin/ intact but importing nothing: probe the package, not the file.
if [ "$("$VENV/bin/python" -c 'import importlib.metadata as m; print(m.version("ansible-core"))' 2>/dev/null)" != "$ANSIBLE_CORE_VERSION" ]; then
  python3 -m venv --clear "$VENV"
  "$VENV/bin/pip" install --quiet "ansible-core==${ANSIBLE_CORE_VERSION}" proxmoxer kubernetes
fi
"$VENV/bin/ansible-galaxy" collection install -r "$REPO/ansible/requirements.yml"

KEYS=~/.config/sops/age/keys.txt
if [ ! -f "$KEYS" ]; then
  mkdir -p ~/.config/sops/age
  grep -oE 'SOPS_AGE_KEY=[^ ]+' ~/appdata/atlantis/atlantis.env | head -1 | cut -d= -f2- > "$KEYS"
  chmod 600 "$KEYS"
fi

for ip in 192.168.0.11 192.168.0.12 192.168.0.13 192.168.0.14 192.168.0.21 192.168.0.22; do
  ssh-keyscan -H "$ip" >> ~/.ssh/known_hosts 2>/dev/null || true
done
sort -u ~/.ssh/known_hosts -o ~/.ssh/known_hosts

CURRENT=$(git -C "$REPO" remote get-url origin 2>/dev/null || true)
if [ -n "$CURRENT" ] && ! echo "$CURRENT" | grep -q 'git@github.com:infrabytes/homelab-kubernetes.git'; then
  git -C "$REPO" remote set-url origin git@github.com:infrabytes/homelab-kubernetes.git
fi

sudo install -d -o deschain -g deschain -m 0700 /var/lib/windrunner-node-updates
sudo install -d -o deschain -g deschain -m 0755 /run/windrunner-node-updates

sudo install -m 644 "$REPO/ansible/systemd/proxmox-node-updates.service" /etc/systemd/system/
sudo install -m 644 "$REPO/ansible/systemd/proxmox-node-updates.timer" /etc/systemd/system/
sudo install -m 644 "$REPO/ansible/systemd/windrunner-node-updates.service" /etc/systemd/system/
sudo install -m 644 "$REPO/ansible/systemd/windrunner-node-updates.timer" /etc/systemd/system/
sudo install -m 644 "$REPO/ansible/systemd/windrunner-node-updates-postboot.service" /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now proxmox-node-updates.timer
sudo systemctl enable --now windrunner-node-updates.timer
sudo systemctl enable windrunner-node-updates-postboot.service

systemctl list-timers proxmox-node-updates.timer windrunner-node-updates.timer --no-pager | head -4
systemd-analyze verify \
  /etc/systemd/system/proxmox-node-updates.service \
  /etc/systemd/system/proxmox-node-updates.timer \
  /etc/systemd/system/windrunner-node-updates.service \
  /etc/systemd/system/windrunner-node-updates.timer \
  /etc/systemd/system/windrunner-node-updates-postboot.service && echo VERIFY-OK
