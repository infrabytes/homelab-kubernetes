#!/bin/sh
set -eu

phase="${1:-pre}"
if [ "$#" -gt 0 ]; then
  shift
fi
case "$phase" in
  pre) playbook=windrunner-node-updates.yml ;;
  post) playbook=windrunner-node-updates-postboot.yml ;;
  *)
    echo "usage: $0 [pre|post] [ansible-playbook args...]" >&2
    exit 2
    ;;
esac

cd ~/homelab/homelab-kubernetes/ansible
exec flock -n /var/lib/windrunner-node-updates/lock ~/.local/bin/sops exec-env \
  ../infra/secrets.sops.yaml \
  "~/.local/share/proxmox-maintenance/venv/bin/ansible-playbook -i inventory.json $playbook $*"
