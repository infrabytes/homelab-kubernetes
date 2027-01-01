# Homelab Kubernetes

Talos Linux Kubernetes cluster on Proxmox VE, managed by **Terragrunt/OpenTofu** (see [`../README.md`](../README.md) for the workflow and SOPS/AGE secrets). This unit (`infra/cluster`) builds the cluster from Image Factory ISO schematics into UEFI (`ovmf`/q35) VMs: the Talos provider generates machine secrets/configs, applies them over maintenance mode, and drives in-place upgrades. Cilium is rendered as a controlplane inline manifest with Flannel disabled; the ArgoCD bootstrap is in `../addons`.

Non-secret inputs live in `terragrunt.hcl`; `proxmox_api_token` is in `../secrets.sops.yaml`.

## Layout

| File                     | Purpose                                                       |
| ------------------------ | --------------------------------------------------------------|
| `versions.tf`            | Provider pins + optional state backend                        |
| `providers.tf`           | `bpg/proxmox` + `siderolabs/talos` + `hashicorp/helm`         |
| `variables.tf`           | Cluster / version / storage / network variables               |
| `cilium.tf`              | Cilium chart render (`data.helm_template`)                    |
| `nodes.tf`               | IP-keyed nodes: role, sizing, VM IDs                          |
| `schematics.tf`          | Per-node `talos_image_factory_schematic` (extensions + `ip=`) |
| `main.tf`                | Composes the two modules                                      |
| `locals.tf`              | Derived ISO URLs + per-module node fields                     |
| `modules/proxmox-node/`  | Per-node ISO fetch/upload + VM resources                      |
| `modules/talos-cluster/` | Secrets, configs, `talos_machine` (apply + OS upgrade), `talos_cluster` (bootstrap + k8s upgrade) |
| `terragrunt.hcl`         | Inputs; points at SOPS secret                                 |

## Prerequisites

1. `terragrunt` and OpenTofu (≥ 1.11) on the runner; `talosctl` only for debugging/manual node operations.
2. Proxmox API token: bpg needs `Datastore.AllocateTemplate`, `Sys.Audit`/`Sys.Modify` (ISO upload) and VM permissions (`VM.Allocate`, `VM.Config.*`, `VM.PowerMgmt`, ...); see ["API Token Authentication" docs](https://bpg.sh/docs/#api-token-authentication). Simpler homelab option: `root@pam` username/password.
3. Image Factory (`factory.talos.dev`) reachable from the Terraform runner (schematics + ISO downloads); only extensions and kernel arguments are sent, cluster secrets stay local, and Proxmox nodes never contact it.
4. Standard `metal-amd64.iso` (non-secureboot): Secure Boot needs Sidero-signed OVMF firmware (plain Proxmox OVMF can't boot `metal-amd64-secureboot.iso`). Keep `secure_boot = false`; never set `secure_boot = true` without that firmware.

## Usage

Values live in `terragrunt.hcl` (non-secret) and `../secrets.sops.yaml` (SOPS-encrypted). Run here, or the whole stack from `../` with `--all`:

```sh
terragrunt plan
terragrunt apply
# from infra/: terragrunt apply --all
```

### ISO lifecycle

ISOs are content-addressed (`talos-<hostname>-<schematic-id-prefix>-<version>.iso`); `proxmox_virtual_environment_file` downloads each on the Terraform runner and uploads it to the node datastore (`overwrite = true`). Unchanged ISOs aren't re-downloaded; replacement happens only when the URL (schematic or Talos version) changes.

Download is on the runner because PVE's `download-url` queries `query-url-metadata` (HEAD uses LWP's 180s default timeout), exceeded by cold Image Factory builds (~40-60s each) with `HTTP 596 Connection timed out`. Plans HEAD each factory URL, so Image Factory must be reachable for `terragrunt plan` too. A full `terragrunt destroy` deletes ISOs; the next apply re-downloads them.

Rebuild nodes without touching ISOs or cluster identity:

```sh
terragrunt apply \
  -replace='module.proxmox_nodes.proxmox_virtual_environment_vm.node["192.168.0.67"]' \
  -replace='module.talos_cluster.talos_machine_configuration_apply.this["192.168.0.67"]'
# ...repeat for each node IP
```

After apply:

```sh
export KUBECONFIG="$PWD/artifacts/kubeconfig"
kubectl get nodes
# talosctl --talosconfig artifacts/talosconfig -n <ip> get machinestatus
```

Per-node schematics carry a static `ip=` in each ISO (`schematics.tf`), so VMs boot into maintenance mode **at their static IP**; `talos_machine` installs Talos to disk and reboots into the cluster config, then `talos_cluster` bootstraps etcd (idempotent, retries while the controlplane installs), waits for etcd/apiserver, and writes the kubeconfig. `boot_order = [scsi0, ide2]` boots from disk (ISO installs once); later applies upgrade the OS when the installer image changes (see [Upgrades](#upgrades-talos--kubernetes)).

> **First apply on an existing misprovisioned cluster:** destroy the VMs first (`terragrunt destroy`); fresh disks are required.

### Scaling up

Add an entry (free IP and unique `vm_id`) to `nodes` in `terragrunt.hcl`, then `terragrunt apply`. New workers join automatically.

## Cilium CNI (instead of Flannel)

Cilium is delivered as an **inline manifest** ([Sidero docs](https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium)):

- `KubeFlannelCNIConfig` is deleted from controlplane configs (`$patch: delete`), so Talos never installs Flannel; `KubeProxyConfig` is `enabled: false` (kubeProxyReplacement).
- `cilium.tf` renders locally via `data.helm_template` (`hashicorp/helm`, `ClientOnly` dry-run like `helm template`). `cilium_chart_version` in `terragrunt.hcl` pins the chart; `kube_version` matches cluster Kubernetes so `kubeVersion` passes pre-bootstrap.
- The render becomes a controlplane **inline manifest** (`KubeInlineManifestConfig`) applied at bootstrap, with no manual `helm install`/`kubectl apply` window.

> **Talos applies inline manifests only once.** Its apply controller skips objects already in the bootstrap inventory and backfills it for existing objects, so chart bumps/values changes never reach running objects. `converge.tf` renders both to `credentials_dir` (`/var/tmp/homelab-artifacts`, machine-invariant; see [`../../infra/README.md`](../../infra/README.md), "Artifact sync") and re-applies them with `kubectl apply --server-side --field-manager=talos` after the config apply (needs `kubectl` on PATH).

Upgrade Cilium: bump `cilium_chart_version` → `terragrunt apply`; the controlplane re-renders and converge re-applies, rolling the agent.

> Change `cilium.tf`'s `values` to enable extras (e.g. Hubble `hubble.enabled=true`, kube-proxy-free), then re-apply. `prometheus.enabled` (agent metrics), `hubble.metrics.enabled` (families + namespace context labels) and `dashboards`/`operator.dashboards` toggles feed the custom Network Policies dashboard and chart dashboards in `platform/observability/dashboards/`, scraped via PodMonitors in `platform/k8s-monitoring/`.

## Upgrades (Talos & Kubernetes)

Terraform-driven: bump `talos_version` / `kubernetes_version` in `env.hcl` (Renovate does this); the next `terragrunt apply` upgrades in place. No manual `talosctl upgrade`/`upgrade-k8s`; per-node ISOs cover fresh installs only (fetched/uploaded automatically on version bumps).

- **Talos OS** — `talos_machine` (one per node) syncs the running version with the installer image (`image` = the node's `UnattendedInstallConfig` installer image, both from `talos_version` + the node's schematic). On change, the node upgrades in place first (pull installer → install to disk → cordon+drain → reboot → wait for health → uncordon), then the regenerated machine config applies so the upgraded node validates it. Controlplanes go first, then workers one at a time (`-parallelism=1` injected by `terragrunt.hcl`: parallel worker reboots would take all Longhorn replicas down).
- **Kubernetes** — `talos_cluster.kubernetes_version` runs `upgrade-k8s`: sequential control-plane components with health gating, kubelet node-by-node, CoreDNS/kube-proxy manifests. `ignore_kubernetes_upgrade_drift = true` on `talos_machine` keeps config apply out of it (`talos_cluster` owns the upgrade). `kubernetes_version` in `data.talos_machine_configuration` still pins image tags for new nodes; keep both on the same `env.hcl` value. Bumping both together (Renovate may) is fine: OS upgrades land first, then Kubernetes.
- **Drift** — every plan/refresh reads each node's running Talos version and applied-config hash; manual `talosctl upgrade`/config edits or node field edits re-applied through config patches surface as drift and the next apply reconciles to the declared version, up or down.

Talos rules: only **adjacent minor** OS upgrades (through each minor's latest patch, don't skip), one Kubernetes minor at a time (`upgrade-k8s` validates the path), and a joining node's kubelet not above the API server's minor.

> **Config patch format:** Talos 1.14 moved install, network, kubelet, CNI and kube-proxy settings into separate documents; per-node patches target those (legacy v1alpha1 fields conflict and are rejected). Cluster-wide API server auth uses `KubeAuthenticationConfig` (see below).

The `siderolabs/talos` provider pin lives in `versions.tf` (currently `0.13.0-beta.1`: `drain_timeout` and uncordon after failed drains); Renovate skips pre-releases, so bump to stable manually once it lands.

## QEMU guest agent (optional)

For clean guest shutdowns and IP reporting, Talos needs the `siderolabs/qemu-guest-agent` extension **and** the VM guest agent enabled.

1. `enable_qemu_guest_agent = true` appends `siderolabs/qemu-guest-agent` to `talos_system_extensions` (baked into each schematic/ISO). The installed system also needs it: the installer image in `UnattendedInstallConfig`, built from `talos_scheme_id`, must include the extension.
2. Other official extensions go in `talos_system_extensions` (default: `["siderolabs/intel-ucode"]`).
3. `terragrunt apply`, then reprovision nodes whose images need the extension (`terragrunt destroy` + `apply`, or `talosctl reset`).

> Enabling the guest agent without the extension produces log spam and no functionality.

# External access (Cilium L2 LB + Gateway API)

Applications are exposed from the LAN via the boot networking stack (no separate ingress/load-balancer):

- **kube-proxy-free**: `cluster.proxy.disabled: true`; Cilium runs `kubeProxyReplacement: true` and reaches the API server via KubePrism (`localhost:7445`, on by default).
- **L2 announcements + LB-IPAM**: `l2announcements.enabled`; `CiliumLoadBalancerIPPool` elects `192.168.0.200-192.168.0.219` (outside router DHCP) and `CiliumL2AnnouncementPolicy` advertises them via ARP.
- **Gateway API** (Envoy): standalone Envoy Gateway (`platform/envoy-gateway/`); Cilium's `gatewayAPI.enabled` is off. Gateway API CRDs (pinned `gateway_api_crds_version`, standard channel) come from `addons.tf` as an inline manifest **before** Cilium. `Gateway` (`platform/network/gateway.yaml`) at fixed `192.168.0.200` terminates HTTP/HTTPS on Envoy proxies; apps get `HTTPRoute`s plus `SecurityPolicy`/`EnvoyProxy` resources. After adding a listener, check Gateway `status.listeners` and HTTPRoute `Accepted=True`.
- **TLS + DNS**: cert-manager (Let's Encrypt DNS-01 via Cloudflare) for LAN-only hostnames; external-dns updates Cloudflare records from Gateways/HTTPRoutes. Both GitOps-managed.

> ArgoCD bootstrapping and app delivery are **not** part of this unit; see [`../addons/README.md`](../addons/README.md) and [`../argocd-config/README.md`](../argocd-config/README.md).

## OIDC logins trust Authentik (`KubeAuthenticationConfig`)

Headlamp logins carry the user's identity because the API server accepts Authentik ID tokens: the controlplane patch list in `modules/talos-cluster/main.tf` adds `KubeAuthenticationConfig` with a JWT authenticator for issuer `https://authentik.icaninto.space/application/o/headlamp/` (audience `headlamp`, username claim `preferred_username` prefixed `oidc:`).

- **Why not `--oidc-*`?** Talos 1.14 rejects them on the kube-apiserver ("use KubeAuthenticationConfig"); the generated config already carries the document and the patch merges into it.
- **Merge gotcha:** Talos replaces the whole `configuration` blob, so the patch restates the generated `anonymous` health-endpoint allowlist; omitting it changes which paths answer unauthenticated.
- **IdP down ≠ cluster down.** Discovery fetch is async with background retries; while Authentik is down only new Headlamp logins fail (kubectl, ArgoCD, running workloads unaffected).
- **Validate before applying** (no cluster needed): build the patch from the module's `yamlencode({...})` document and run

  ```sh
  talosctl gen config schema-check https://192.168.0.67:6443 --output /tmp/tg --force
  talosctl machineconfig patch /tmp/tg/controlplane.yaml --patch @oidc.yaml -o /tmp/cp.yaml
  talosctl validate --config /tmp/cp.yaml --mode metal
  ```

  `terragrunt validate --all` covers the HCL shape.

# Spegel (P2P image mirroring)

[Spegel](https://spegel.app/) is a stateless OCI registry mirror letting nodes serve images to each other over a libp2p mesh, cutting external pulls and speeding distribution:

- **Unpacked layers**: `modules/talos-cluster/main.tf` writes `/etc/cri/conf.d/20-customization.part` with `discard_unpacked_layers = false` so nodes serve local layers. `machine.files` is not apply-immediate, so the next `terragrunt apply` reboots each node automatically (default `apply_mode = auto`); the provider retries while the node returns.
- **App deployment**: privileged DaemonSet via ArgoCD from `platform/spegel/` (OCI chart `ghcr.io/spegel-org/helm-charts/spegel`), pointed at Talos's non-default containerd config path (`spegel.containerdRegistryConfigPath: /etc/cri/conf.d/hosts`) to write the mirror config containerd reads.
- **Pod Security**: `spegel` namespace enforces `pod-security.kubernetes.io/enforce: privileged` (Talos PSA defaults are restrictive; the DaemonSet mounts host paths and writes host config).

## Notes & pitfalls

- **Don't lose the machine secrets** (`talos_machine_secrets`): `artifacts/talosconfig` and Terraform state carry them; back up `.tfstate` (ideally remote, see `versions.tf`) and `artifacts/talosconfig`. Lost state means no re-adoption. `talos_machine_secrets` regenerates on a fresh `apply` unless imported/kept in state; this scaffold keeps state local.
- VMs force-stop on destroy (`stop_on_destroy = true`) unless the guest agent is enabled (clean shutdowns; fine for re-applied VMs).
- **Stable IPs without DHCP reservations.** ISOs carry a static `ip=` kernel arg (`schematics.tf`) and the machine config pins the same IP on the interface. Two naming gotchas:
  - The `ip=` device must be `eth0` (`talos_maintenance_device`), its initramfs name; udev renames it to `ens18` seconds later, so `ens18`/`enx*` (or empty) silently fail.
  - The machine-config interface must be the **MAC-based name** (`enx<mac>`, from pinned `mac_address`); `eth0` doesn't survive the udev rename, but the MAC altname always resolves to the physical NIC.
  `embeddedMachineConfiguration` in schematics is silently dropped by the released talos provider (image-factory < v1.3.3); `ip=` via `extraKernelArgs` achieves the same.
- **VM-before-config is a value dependency, not module-level `depends_on`.** `module.talos_cluster` takes `vm_ids = module.proxmox_nodes.vm_ids` through the `terraform_data.node_vm` gate `talos_machine.*` depends on. Module-level `depends_on` is inherited by data sources and defers them on pending VM changes: the untargeted plan then reports unknown `local_sensitive_file.talosconfig` (delete+create) and an "update" on every `talos_machine` (byte-identical config) instead of the single in-place VM update. Don't replace the gate.
- **Bootstrap pauses at phase 18/19 ("node not ready").** Expected with `cni: none`; nodes can't be Ready until a CNI runs. Cilium is applied at bootstrap; `talos_cluster` retries internally. If an apply ends not-ready, re-run `terragrunt apply` (idempotent).
- **`cilium connectivity test` vs PodSecurity.** Test pods violate `baseline` (need `NET_RAW`). Workaround: label the test namespace `pod-security.kubernetes.io/enforce=privileged`.
- **CoreDNS + `bpf.masquerade`.** Known Cilium-on-Talos issue only if `bpf.masquerade` is enabled with Talos's `forwardKubeDNSToHost` (default); `bpf.masquerade` is off here by default.
