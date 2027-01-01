# Proxmox node maintenance

Rolling drain-aware patching of PVE hosts `proxmox01`–`proxmox04` (Talos
cluster): one playbook, one host at a time, reboot only when required.

Legacy `~/homelab/ansible/patching.yml` (host `.21`, VMs 100/1001) and its
plaintext `root@pam` token in
`~/homelab/ansible/vars/patching_vars.yml` are superseded: out of scope, left
untouched, retire separately.

## What a run does

1. **Alert silences** (once/run, pre-first-host): `grafana_folder=Talos`
   Alertmanager silence for `silence_duration_seconds` (default 5h, > systemd
   `TimeoutStartSec=4h`) on Grafana Cloud (watchdog rules) + in-cluster Grafana
   (`grafana_url`; cluster-health rules `Node is down`,
   `Longhorn manager down`, ... notify Discord), so planned downtime does not
   page. Cloud folder's failure/dead-man rules fire only on failure: a
   failed/aborted run lifts both silences, pushes `result=failed`, alerts
   immediately. Unreachable silence API fails open.
2. **Preflight** (once/host, pre-change): secrets in env, PVE quorate, all
   four Talos nodes `Ready`, all in-use (non-detached) Longhorn volumes
   healthy; any failure aborts before touching the host.
3. **Patch**: `update-notifier-common` + `needrestart` (first run only),
   `apt update` + `full-upgrade` + `autoremove --purge`, verify zero pending
   upgrades.
4. **Reboot decision**: reboot only when newest installed kernel differs from
   running, `/var/run/reboot-required` exists, or a reboot-relevant package
   (`proxmox-kernel`, `pve-manager`, `qemu-server`, `zfsutils-linux`, `libc6`,
   `systemd`) changed; else stay up.
5. **Maintenance window** (reboot only): workers (`proxmox02`–`04`) cordon +
   drain Talos node (PDBs respected: drain waits for Longhorn CSI controller
   PDBs, retries blocked evictions; DaemonSets ignored); VM stops gracefully
   via guest agent (`qm shutdown`, never hard stop); host reboots, VM starts,
   node waits for `Ready`, uncordoned; all in-use Longhorn volumes healthy
   before next host. `proxmox01` (single control plane `talos-cp-1`) never
   cordoned/drained, graceful VM shutdown only; ~2–5 min no Kubernetes API
   during its reboot.
6. **Report**: one k=v line per host + run summary to Grafana Cloud Loki
   (`job="proxmox-node-updates"`); alert rules in
   `infra/grafana-cloud-config/maintenance_alerts.tf` (failed run + 8-day
   dead-man). Success lets the 5h silence expire (roll pod restarts keep
   crash-loop rule firing up to an hour after the last health gate; early lift
   leaked that tail as notifications); 5h expiry also backstops a `--limit`
   canary. "PVE
   Host Maintenance" dashboard (Talos folder, Grafana Cloud,
   `infra/grafana-cloud-config/dashboards/proxmox-maintenance.json`): run
   health stats, per-host reporting activity, raw log.

Roll order = inventory: `proxmox02 → proxmox03 → proxmox04 → proxmox01`
(`serial: 1`, `any_errors_fatal`). A failed step aborts remaining hosts, leaves
the current node cordoned, exits non-zero naming host and step. Secrets from
the same SOPS file: `proxmox_api_token`, `grafana_cloud_loki_username`,
`grafana_cloud_loki_token`, `grafana_cloud_stack_url`,
`grafana_cloud_stack_sa_token` (stack service-account token for silence API).

## Commands

Secrets from env, never disk; wrap every run:

```sh
cd ansible
sops exec-env ../infra/secrets.sops.yaml \
  'ansible-playbook -i inventory.json proxmox-node-updates.yml --check --diff'
```

- **Dry run** (`--check --diff`): nothing installed, cordoned, stopped or
  rebooted; VM/reboot tasks print intended actions.
- **Canary one host** (explicit go-ahead; real roll):

  ```sh
  sops exec-env ../infra/secrets.sops.yaml \
    'ansible-playbook -i inventory.json proxmox-node-updates.yml --limit proxmox02'
  ```

  Preflight still gates the whole cluster (all nodes Ready, in-use volumes
  healthy); aborts on unhealthy nights.
- **Full run**: same without `--limit`, normally via windrunner timer.

## Recovery: a host fails to return

Maintenance-window abort (blocked drain, node stays `NotReady`, Longhorn gate
timeout) leaves the node cordoned:

1. Check host over SSH (`ssh root@192.168.0.1X`) and VM in PVE UI; start VM by
   hand if playbook died between stop and start.
2. Wait for Talos node `Ready`, then `kubectl uncordon talos-worker-N`.
3. Re-run playbook; hosts with zero pending upgrades + no reboot marker are
   no-ops; resumes at first unfinished host.

`proxmox01` failure takes the whole cluster down until it returns: console
into its VM from the PVE UI, then as above.

## Windrunner + NAS maintenance

`windrunner-node-updates.yml` patches windrunner k3s host then NAS LXC
(`192.168.0.22`, root SSH): apt update + full-upgrade + autoremove --purge;
NAS restarts via `pct` on `192.168.0.21` only if `/var/run/reboot-required` or
a reboot-relevant package (libc6, systemd, NFS, Samba) changed; then
windrunner is health-checked or k3s quiesced + rebooted. Before stopping k3s:
cordon + drain node (per-pod grace periods), verify no non-DaemonSet pods,
stop k3s cleanly, wait for container shims to exit.

`windrunner-node-updates-postboot.yml`, run by boot-time
`windrunner-node-updates-postboot.service`: reads
`/var/lib/windrunner-node-updates/pending-reboot.json`, waits node `Ready`,
uncordons, gates on Atlantis `/healthz`, SeaweedFS S3 + master, ready Envoy
Gateway service, pushes completed result lines, removes pending state. k3s
stays owned by `windrunner-k3s.yml`, not upgraded here.

Restart runs create `grafana_folder=Talos` Alertmanager silences on Grafana
Cloud + in-cluster Grafana before first stop, lifting after the final health
gate or immediately on failure; non-restart runs create none. Per-host +
summary k=v lines go to Grafana Cloud Loki (`job="windrunner-node-updates"`).
Failed-run + 8-day dead-man rules and "Windrunner Host Maintenance" dashboard:
`infra/grafana-cloud-config/`.

`windrunner-node-updates.timer` starts `windrunner-node-updates.service`;
`run-windrunner-maintenance.sh` takes `flock -n` on
`/var/lib/windrunner-node-updates/lock`, wraps `sops exec-env`.

### Commands

Dry run (changes nothing):

```sh
cd ansible
./run-windrunner-maintenance.sh pre --check --diff
./run-windrunner-maintenance.sh post --check --diff
```

Single-host canary (explicit go-ahead; real patch; `--limit nas` or
`--limit windrunner` restricts the touched host):

```sh
./run-windrunner-maintenance.sh pre --limit nas
./run-windrunner-maintenance.sh pre --limit windrunner
```

### Recovery: windrunner does not return

If windrunner fails to boot, the 5h silences expire and the 8-day dead-man
alerts. Console into VM `1001` on Proxmox `192.168.0.21`, check k3s and
`/var/lib/windrunner-node-updates/pending-reboot.json`, finish the post-boot
playbook by hand once back. If failure left the node cordoned and k3s stopped
without a scheduled reboot, the pre-phase rescue restarts k3s and uncordons;
else uncordon with
`kubectl --kubeconfig ~/.kube/windrunner.yaml uncordon windrunner`, and remove
pending state before the next run. Resume log:
`journalctl -u windrunner-node-updates-postboot -b`.

## node_exporter on the PVE hosts

`proxmox-node-exporter.yml` targets all five PVE hosts: clustered
`proxmox01`-`proxmox04` in `pve` group and standalone `proxmox` (`192.168.0.21`)
in `pve_standalone`. Installs Debian `prometheus-node-exporter` +
`prometheus-node-exporter-collectors` (upgrades ride Sunday `full-upgrade`
cluster rolls; standalone host not in `proxmox-node-updates.yml`) and systemd
drop-in `systemd/prometheus-node-exporter-override.conf`. Drop-in runs as root
for RAPL counters (`/sys/class/powercap/*/energy_uj`, 0400 root-only; packaged
`User=prometheus` exports no rapl data) and adds `--collector.rapl.enable-zone-label`,
so power exports as `node_rapl_joules_total` with `rapl_zone` label
(package/core/uncore/dram). Collectors package supplies SMART, NVMe, APT
textfile timers (`node_exporter` 1.9.0 lacks `smartctl`; SMART health via
`smartmon.sh` textfile series). Earlier standalone binary installs migrate
idempotently (unit stopped/removed, binary deleted).

Talos nodes are QEMU guests (`/sys/class/hwmon`, `/sys/class/powercap` empty),
so Node Exporter Full's hardware row fills only from the hypervisors.
k8s-monitoring Alloy scrapes hosts as job `pve-node`
(`collectors.alloy-metrics.extraConfig` in
`platform/k8s-monitoring/application.yaml`), `instance` = hostname.

Run `ansible-playbook proxmox-node-exporter.yml` (no secrets needed); re-runs
are no-ops.

## windrunner setup

`windrunner-setup.sh` (run as `deschain`; systemd step calls `sudo`) installs
pinned `sops`, venv (`ansible-core` + `proxmoxer` + `kubernetes` +
collections), age key, known_hosts (`192.168.0.21`, `192.168.0.22`), system
units; creates `/var/lib/windrunner-node-updates`, enables the timer +
boot-time post-boot unit, verifies units via `systemd-analyze verify` before
printing `VERIFY-OK`.

- `proxmox-node-updates.service`: `ExecStartPre` pulls repo, re-runs
  `windrunner-setup.sh` (tolerated failure: a flaky pip/curl step cannot block
  a working venv's roll); `run-maintenance.sh` takes `flock -n` on
  `/run/proxmox-node-updates/lock` (a manual run colliding with the Sunday roll
  exits instead of double-rolling) and wraps
  `sops exec-env ... ansible-playbook`.
- `proxmox-node-updates.timer`: `OnCalendar=Sun *-*-* 04:00:00`
  (Europe/Vienna), `Persistent=true` (catch-up at next boot).
- `windrunner-node-updates.service` / `.timer`: Saturday 04:00
  (Europe/Vienna) pre-reboot phase, `Persistent=false` (missed windows
  skipped); same wrapper (`pre` / `post`) as the enabled boot-time
  `windrunner-node-updates-postboot.service`.

Venv tied to system python: setup rebuilds when its `ansible-core` differs
from `ANSIBLE_CORE_VERSION` (an `ansible-core` bump or interpreter-swapping OS
upgrade). Old packages persist in `lib/pythonX.Y/site-packages` while `bin/`
entrypoints exist, so existence checks pass on a venv that imports nothing.

Never `systemctl start proxmox-node-updates` as a test — real roll. Use the
dry run above.

## windrunner k3s cluster (Atlantis, SeaweedFS, migrated apps)

`windrunner-k3s.yml` (host `windrunner`, `management` group) provisions
single-node k3s running Atlantis, SeaweedFS and migrated apps:
installs/upgrades k3s (`--disable traefik`; windrunner's standalone Envoy
Gateway owns public 80/443 via k3s ServiceLB), publishes kubeconfig, stages
`atlantis-env` Secret from `~/appdata/atlantis/atlantis.env`, renders
`seaweedfs-s3-config` from `infra/secrets.sops.yaml`, stages
`windrunner-eso-openbao` AppRole Secret in `external-secrets`, creates
non-expiring `argocd-manager` service-account token, renders ArgoCD cluster
registration to `~/appdata/atlantis/cluster-windrunner.yaml`. Writes
`/etc/rancher/k3s/config.yaml` allowing two WireGuard pod sysctls
(`net.ipv4.conf.all.src_valid_mark`, `net.ipv4.ip_forward`) in kubelet (minimal
host-level exception for wg-easy); config change notifies k3s restart. Applying
the cluster registration manifest to Talos + workloads is manual; see root
README's
[Atlantis management cluster](../README.md#atlantis-management-cluster-k3s).

```sh
ansible-galaxy collection install -r requirements.yml      # pinned collections
sops exec-env ../infra/secrets.sops.yaml \
  'ansible-playbook -i inventory.json windrunner-k3s.yml --check --diff'
sops exec-env ../infra/secrets.sops.yaml \
  'ansible-playbook -i inventory.json windrunner-k3s.yml'
kubectl --kubeconfig ../infra/cluster/artifacts/kubeconfig \
  apply -f ~/appdata/atlantis/cluster-windrunner.yaml
```

Re-running is idempotent and refreshes staged Secrets when GitHub token, SOPS
age key, SeaweedFS S3 keys or windrunner ESO AppRole credentials rotate
(SeaweedFS S3 keys also need
`kubectl rollout restart deploy/seaweedfs-all-in-one`; SeaweedFS reads the file
only at start). Needs SSH to `ssh.icaninto.space:21496` as `deschain` with
passwordless sudo, sops + age key on controller (`sops exec-env` supplies
`seaweedfs_access_key` / `seaweedfs_secret_key` and AppRole credentials),
`kubernetes` Python package (on this laptop; else windrunner maintenance
venv). `WINDRUNNER_KUBECONFIG` overrides fetched k3s kubeconfig path
(`/tmp/windrunner-kubeconfig` default).

## Requirements

- ansible-core + collections pinned in `requirements.yml`
  (`community.proxmox`, `kubernetes.core`), plus `proxmoxer` and `kubernetes`
  Python packages.
- Root SSH to the four clustered PVE hosts and standalone `.21`, plus admin
  kubeconfig at `infra/cluster/artifacts/kubeconfig`.
- `sops` + age key for `infra/secrets.sops.yaml`.
