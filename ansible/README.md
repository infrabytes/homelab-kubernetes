# Proxmox node maintenance

Rolling, drain-aware patching of the four PVE hosts (`proxmox01`–`proxmox04`)
that host the Talos cluster. One Ansible playbook, one host at a time, reboots
only when required.

This supersedes the legacy `~/homelab/ansible/patching.yml` (single host
`.21`, VMs 100/1001); that playbook and its plaintext `root@pam` token in
`~/homelab/ansible/vars/patching_vars.yml` are out of scope here and should
be retired separately.

## What a run does

1. **Alert silences** (once per run, before the first host): creates a
   `grafana_folder=Talos` Alertmanager silence for `silence_duration_seconds`
   (default 5h, outliving the systemd `TimeoutStartSec=4h`) on both Grafana
   instances — Cloud (the watchdog rules) and the in-cluster Grafana
   (`grafana_url`), where the cluster-health rules (`Node is down`,
   `Longhorn manager down`, ...) notify Discord — so neither pages while a
   host is deliberately down. The job's own failure/dead-man rules sit in the
   Cloud folder and only fire on failure, so a failed run lifts both silences
   immediately (see below). If a silence API is unreachable the run proceeds
   (fail-open).
2. **Preflight** (once per host, before anything changes): secrets present in
   the environment, PVE quorate, all four Talos nodes `Ready`, every in-use
   (non-detached) Longhorn volume healthy. Any failure aborts before the host
   is touched.
2. **Patch**: installs `update-notifier-common` + `needrestart` (first run
   only), `apt update` + `full-upgrade` + `autoremove --purge`, then verifies
   zero pending upgrades remain.
3. **Reboot decision**: reboot only when the newest installed kernel differs
   from the running one, `/var/run/reboot-required` exists, or a
   reboot-relevant package (`proxmox-kernel`, `pve-manager`, `qemu-server`,
   `zfsutils-linux`, `libc6`, `systemd`) changed. Otherwise the host stays up.
4. **Maintenance window** (only on reboot): workers (`proxmox02`–`04`) cordon
   + drain their Talos node (PDBs respected — the drain waits for Longhorn's
   CSI controller PDBs to allow a disruption and retries blocked evictions —
   DaemonSets ignored), then the VM
   is stopped gracefully via the guest agent (`qm shutdown` semantics — never
   a hard stop), the host reboots, the VM starts, the node is waited to
   `Ready`, uncordoned, and all in-use Longhorn volumes must be healthy again
   before the next host. `proxmox01` (single control plane `talos-cp-1`) is never
   cordoned or drained — graceful VM shutdown only. Expect ~2–5 min without
   the Kubernetes API during its reboot.
6. **Report**: one k=v log line per host plus a run summary to Grafana Cloud
   Loki (`job="proxmox-node-updates"`). Alert rules live in
   `infra/grafana-cloud-config/maintenance_alerts.tf` (failed run + 8-day
   dead-man). A successful run leaves the silence to run out its 5h on its
   own: the roll's pod restarts keep the crash-loop rule firing for up to an
   hour after the last health gate, so lifting early released that tail as
   notifications. On a failed or aborted run the rescue lifts the silence
   instead and pushes a `result=failed` line, so the failed-run alert fires
   immediately. The 5h expiry is also the backstop for a `--limit` canary.
   The results are visualised in the
   "PVE Host Maintenance" dashboard (Talos folder in Grafana Cloud, managed by
   `infra/grafana-cloud-config/dashboards/proxmox-maintenance.json`): run
   health stats, reporting activity per host, and the raw log.

Roll order is the inventory order: `proxmox02 → proxmox03 → proxmox04 →
proxmox01` (`serial: 1`, `any_errors_fatal`). Any failed step aborts the
remaining hosts, leaves the current node cordoned, and exits non-zero naming
the host and step. The secrets come from the same SOPS file as everything
else: `proxmox_api_token`, `grafana_cloud_loki_username`,
`grafana_cloud_loki_token`, `grafana_cloud_stack_url` and
`grafana_cloud_stack_sa_token` (the stack service-account token, used for
the silence API).

## Commands

Secrets come from the environment, never disk — wrap every run:

```sh
cd ansible
sops exec-env ../infra/secrets.sops.yaml \
  'ansible-playbook -i inventory.json proxmox-node-updates.yml --check --diff'
```

- **Dry run** (`--check --diff`): nothing is installed, cordoned, stopped or
  rebooted; VM/reboot tasks print what they would do.
- **Canary a single host** (needs an explicit go-ahead — it performs a real
  roll of that host):

  ```sh
  sops exec-env ../infra/secrets.sops.yaml \
    'ansible-playbook -i inventory.json proxmox-node-updates.yml --limit proxmox02'
  ```

  The preflight still gates on the whole cluster (all nodes Ready, all in-use
  volumes healthy), so it aborts on an unhealthy night.
- **Full run**: same without `--limit`. Normally driven by the windrunner
  timer, not by hand.

## Recovery: a host fails to return

An abort during the maintenance window — a blocked drain, a node that stays
`NotReady`, a Longhorn gate timeout — leaves the node cordoned:

1. Check the host over SSH (`ssh root@192.168.0.1X`) and the VM in the PVE
   UI; start the VM by hand if the playbook died between stop and start.
2. Wait for the Talos node to go `Ready`, then uncordon:
   `kubectl uncordon talos-worker-N`.
3. Re-run the playbook — hosts with zero pending upgrades and no reboot
   marker are no-ops, so it resumes with the first unfinished host.

If `proxmox01` fails to return, the whole cluster is down until it does:
console into the VM from the PVE UI, then continue as above.

## Windrunner + NAS maintenance

`windrunner-node-updates.yml` patches the windrunner k3s host and the NAS LXC
(`192.168.0.22` over root SSH) in that order: apt update + full-upgrade +
autoremove --purge, restarting the NAS via `pct` on `192.168.0.21` only when
required (`/var/run/reboot-required` or a reboot-relevant package: libc6,
systemd, NFS or Samba), then patching windrunner and either health-checking
it or quiescing k3s and rebooting. Before windrunner stops k3s, it cordons and
drains the node (each pod's grace period applies), verifies no non-DaemonSet
pods remain, stops k3s cleanly and waits for its container shims to exit.
The post-boot half is `windrunner-node-updates-postboot.yml`, run by the
boot-time `windrunner-node-updates-postboot.service`:
it reads `/var/lib/windrunner-node-updates/pending-reboot.json`, waits for
the node Ready, uncordons it, gates on Atlantis `/healthz`, SeaweedFS S3 and
master and a ready Envoy Gateway service, lifts the silences, pushes the
completed result lines and removes the pending state. k3s itself stays owned
by `windrunner-k3s.yml` and is not upgraded here.

Runs that will restart either host create `grafana_folder=Talos` Alertmanager
silences on both Grafana Cloud and the in-cluster Grafana before the first
stop, and lift them after the final health gate or immediately on failure;
non-restart runs create no silence. Per-host and summary k=v lines go to
Grafana Cloud Loki under `job="windrunner-node-updates"`. The failed-run +
8-day dead-man alert rules and the "Windrunner Host Maintenance" dashboard
live in `infra/grafana-cloud-config/`.

The Saturday 04:00 Europe/Vienna `windrunner-node-updates.timer`
(`Persistent=false`, missed windows skipped) starts
`windrunner-node-updates.service`; `run-windrunner-maintenance.sh` takes the
`flock -n` lock on `/var/lib/windrunner-node-updates/lock` and wraps
`sops exec-env`. The legacy `~/homelab/ansible/patching.yml` and its plaintext
token file are left untouched.

### Commands

Dry run (changes nothing):

```sh
cd ansible
./run-windrunner-maintenance.sh pre --check --diff
./run-windrunner-maintenance.sh post --check --diff
```

Single-host canary (needs explicit go-ahead — it performs a real patch; use
`--limit nas` or `--limit windrunner` to restrict which host is touched):

```sh
./run-windrunner-maintenance.sh pre --limit nas
./run-windrunner-maintenance.sh pre --limit windrunner
```

`windrunner-setup.sh` (run as `deschain`) installs and enables the timer and
post-boot unit, creates `/var/lib/windrunner-node-updates`, adds
`192.168.0.21`/`192.168.0.22` to known_hosts and verifies all units with
`systemd-analyze verify` before printing `VERIFY-OK`.

### Recovery: windrunner does not return

If windrunner fails to boot, the 5h silences expire and the 8-day dead-man
alert fires. Console into VM `1001` on Proxmox `192.168.0.21`, check k3s and
`/var/lib/windrunner-node-updates/pending-reboot.json`, then finish the
post-boot playbook by hand once the node is back. If a failure left the node
cordoned and k3s stopped without a scheduled reboot, the pre-phase rescue
restarts k3s and uncordons it; otherwise uncordon with
`kubectl --kubeconfig ~/.kube/windrunner.yaml uncordon windrunner` and remove
the pending state file before the next run. Check
`journalctl -u windrunner-node-updates-postboot -b` for the resume log.

## node_exporter on the PVE hosts

`proxmox-node-exporter.yml` targets all five PVE hosts: the clustered
`proxmox01`-`proxmox04` hosts in the `pve` group and the standalone
`proxmox` host at `192.168.0.21` in the `pve_standalone` group. It installs
the Debian `prometheus-node-exporter` and
`prometheus-node-exporter-collectors` packages (upgrades then ride the Sunday
`full-upgrade` rolls on the cluster; the standalone host is not part of
`proxmox-node-updates.yml`) plus a systemd drop-in,
`systemd/prometheus-node-exporter-override.conf`. The drop-in runs the
service as root because the RAPL energy counters
(`/sys/class/powercap/*/energy_uj`) are 0400 root-only — with the packaged
`User=prometheus` the rapl collector exports nothing — and adds
`--collector.rapl.enable-zone-label`, so power comes out as
`node_rapl_joules_total` with a `rapl_zone` label (package/core/uncore/dram).
The collectors package supplies the SMART, NVMe and APT textfile timers
(`node_exporter` 1.9.0 has no `smartctl` collector, so SMART health comes from
the `smartmon.sh` textfile series instead). Hosts that carry the earlier
standalone binary install are migrated idempotently (unit stopped and removed,
binary deleted).

The Talos nodes are QEMU guests — `/sys/class/hwmon` and
`/sys/class/powercap` are empty inside the guests — so the Node Exporter Full
dashboard's hardware row can only fill from the hypervisors. The
k8s-monitoring Alloy scrapes the hosts as job `pve-node`
(`collectors.alloy-metrics.extraConfig` in
`platform/k8s-monitoring/application.yaml`), with `instance` set to the
hostname.

Run it with `ansible-playbook proxmox-node-exporter.yml` (no secrets needed);
re-runs are no-ops.

## windrunner setup

`windrunner-setup.sh` (run as the `deschain` user; the systemd step calls
`sudo`) installs the pinned `sops` binary, a
venv with `ansible-core` + `proxmoxer` + `kubernetes` + the collections, the
age key, known_hosts entries, and the system units:

- `proxmox-node-updates.service`: `ExecStartPre` pulls the repo and re-runs
  `windrunner-setup.sh` (tolerated failure, so a flaky pip/curl step cannot
  block a roll whose venv still works), then
  `run-maintenance.sh` takes the `flock -n` lock on
  `/run/proxmox-node-updates/lock` (so a manual run colliding with the
  Sunday roll exits immediately instead of rolling two hosts at once) and
  wraps `sops exec-env ... ansible-playbook`.
- `proxmox-node-updates.timer`: `OnCalendar=Sun *-*-* 04:00:00`
  (Europe/Vienna), `Persistent=true` (catch-up at the next boot).
- `windrunner-node-updates.service` / `.timer`: the Saturday 04:00
  (Europe/Vienna) pre-reboot phase, `Persistent=false`; the timer and the
  enabled boot-time `windrunner-node-updates-postboot.service` run the same
  wrapper (`pre` / `post`).

The venv is tied to the system python, so setup rebuilds it whenever the
`ansible-core` version inside it differs from `ANSIBLE_CORE_VERSION`. That
covers both an `ansible-core` bump and an OS upgrade that swaps the
interpreter: the old packages stay in `lib/pythonX.Y/site-packages` while every
`bin/` entrypoint still exists, so an existence check passes on a venv that
imports nothing (a 12 → 13 upgrade on 2026-10-24 did exactly that and cost the
2026-10-25 run).

Never `systemctl start proxmox-node-updates` as a test — that performs a
real roll. Use the dry run above instead.

## windrunner k3s cluster (Atlantis, SeaweedFS, migrated apps)

`windrunner-k3s.yml` (host `windrunner` in the `management` group) provisions
the single-node k3s cluster that runs Atlantis, SeaweedFS and the migrated
applications: installs or upgrades k3s (`--disable traefik`; windrunner's
standalone Envoy Gateway owns public 80/443 through the k3s ServiceLB),
publishes the kubeconfig, stages the `atlantis-env` Secret from
`~/appdata/atlantis/atlantis.env`, renders the `seaweedfs-s3-config` Secret from
`infra/secrets.sops.yaml`, stages the `windrunner-eso-openbao` AppRole Secret in
`external-secrets`, creates the `argocd-manager` service account with a
non-expiring token, and renders the ArgoCD cluster registration to
`~/appdata/atlantis/cluster-windrunner.yaml`. The play also writes
`/etc/rancher/k3s/config.yaml` to allow the two WireGuard pod sysctls
(`net.ipv4.conf.all.src_valid_mark`, `net.ipv4.ip_forward`) in kubelet (the
minimal host-level exception for wg-easy); a config change notifies a k3s
restart. Applying the cluster registration manifest to Talos and the workloads
is manual; see the root README's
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

Re-running is idempotent and is the refresh path for the staged Secrets when the
GitHub token, the SOPS age key, the SeaweedFS S3 keys or the windrunner ESO
AppRole credentials rotate (SeaweedFS S3 keys also need a
`kubectl rollout restart deploy/seaweedfs-all-in-one`, since SeaweedFS only
reads the file at start). It needs SSH to `ssh.icaninto.space:21496`
as `deschain` with passwordless sudo, sops plus the age key on the controller
(the `sops exec-env` wrapper is what supplies `seaweedfs_access_key` /
`seaweedfs_secret_key` and the AppRole credentials), and the `kubernetes`
Python package (this laptop has it; otherwise run it from windrunner's
maintenance venv). `WINDRUNNER_KUBECONFIG` overrides where the fetched k3s
kubeconfig lands (`/tmp/windrunner-kubeconfig` by default).

## Requirements

- ansible-core with the collections pinned in `requirements.yml`
  (`community.proxmox`, `kubernetes.core`) plus `proxmoxer` and
  `kubernetes` Python packages.
- Root SSH to the four clustered PVE hosts, the standalone `.21` host, and an
  admin kubeconfig at `infra/cluster/artifacts/kubeconfig`.
- `sops` + the age key for `infra/secrets.sops.yaml`.
