# Homelab Kubernetes

GitOps-driven homelab Kubernetes cluster. A Talos Linux cluster (1 controlplane,
3 workers) runs on Proxmox VE; it is provisioned with Terragrunt + OpenTofu
(`infra/`) and applications are delivered by ArgoCD from this same repo
(`platform/` + `apps/`). Pushing to `main` deploys.

## Stack

| Component                    | Role                                                                 |
|------------------------------|----------------------------------------------------------------------|
| Talos Linux                  | Immutable OS; machines built from Image Factory schematics (system extensions: intel-ucode, iscsi-tools, util-linux-tools) with static-IP kernel args |
| Kubernetes                   | Cluster on Proxmox VE (4 nodes), LAN 192.168.0.0/24                  |
| Terragrunt + OpenTofu        | Infrastructure provisioning: `cluster -> addons -> argocd-config`    |
| Cilium                       | CNI, kube-proxy-free, L2 LB (LB-IPAM 192.168.0.200-219), WireGuard encryption, Hubble; Gateway API is served by standalone Envoy Gateway |
| Envoy Gateway                | Standalone Gateway API on both clusters (`platform/envoy-gateway/`, `platform/windrunner-envoy-gateway/`): Talos Gateway `homelab` at 192.168.0.200, windrunner Gateway `public` at 192.168.0.23 owning public 80/443 plus qBittorrent 22548 TCP/UDP and WireGuard 51820 UDP; port 80 redirects to HTTPS; windrunner forwards selected Host routes over the LAN to the Talos edge via an Envoy `Backend` |
| Network policies             | Phase-1 namespace isolation for the chart-value workloads: chart values + per-namespace ingress default-deny + egress derived from Hubble flow audits, all co-located with their component under `platform/<component>/`; posture, verified gotchas and the phase-2 backlog in `docs/network-policies.md` |
| ArgoCD                       | GitOps delivery: a `platform` app-of-apps (one Application per component, chart + its folder) and an `apps` ApplicationSet (one Application per folder), plus the `pdeu`/`tenants` ApplicationSets and the Terraform-managed `windrunner-apps` project/repository/ApplicationSet for the private `bbayrakt/homelab-apps` repository; committed in `argocd/appsets/` and applied by a Terraform-managed bootstrap ApplicationSet; UI at argocd.icaninto.space |
| Windrunner k3s apps          | The accepted Docker Compose workloads migrated to the windrunner k3s cluster (sonarr, radarr, lidarr, prowlarr, qBittorrent, Plex, Audiobookshelf, Nextcloud, MariaDB, wg-easy; Unpackerr retired) are managed from the private `bbayrakt/homelab-apps` repo (`apps/*`), pinned by image digest, with ESO/OpenBao secrets, local-path PVCs and the `nas-media` NFS PVC; public routes terminate at the windrunner Envoy Gateway |
| cheat.sh                     | Self-hosted cheat sheets (`apps/cheat-sh/`, namespace `cheat-sh`): manually versioned private `ghcr.io/infrabytes/cheat.sh` image (pull secret reconciled by ESO/OpenBao); LAN/tailnet at https://cheat.icaninto.space, with baked-in sheets and caching disabled |
| Atlantis (k3s)               | Terraform PR automation for `infra/**` (plan per unit, apply, squash-merge) in the single-node k3s cluster on the `windrunner` VM, registered in ArgoCD as cluster `windrunner` and deployed from `platform/atlantis/`; windrunner's Envoy Gateway terminates TLS at atlantis.icaninto.space and gates the UI through Authentik (`/events` stays open for signed GitHub webhooks) |
| SeaweedFS (k3s)              | S3 object store backing the Terragrunt state bucket, Velero and Authentik Postgres backups, in the windrunner k3s cluster (`platform/seaweedfs/`): chart `allInOne` on a `local-path` PVC; `s3.icaninto.space` and `seaweedfs.icaninto.space` are private-only (static A `192.168.0.23`, Envoy Gateway SecurityPolicy CIDR allowlists, admin UI behind Authentik extAuth); S3 (30833), admin (32346) and metrics (30924, scraped by the Talos k8s-monitoring Alloy) keep their NodePorts for rollback; S3 stays key-authenticated |
| cert-manager                 | TLS via Let's Encrypt DNS-01 (Cloudflare), ClusterIssuer `letsencrypt-dns01` on Talos for LAN hostnames and a separate windrunner cert-manager for the public Envoy Gateway hostnames |
| external-dns                 | Creates/updates Cloudflare DNS records from Gateways/HTTPRoutes: Talos owner `homelab` for direct LAN records, windrunner owner `windrunner` for public hostnames targeting `213.255.219.230`; SeaweedFS names are manual static `.23` records and non-Kubernetes names are static (cloudflare-ddns retired) |
| OpenBao                      | Cluster secrets manager (Vault fork), managed by the kubebao **OpenBao Operator** (HA raft 3 replicas, Longhorn, operator-generated static seal, in-cluster TLS, Gateway exposure): self-init bootstrap revokes the root token; everything inside OpenBao (auth methods, policies, roles, mounts, secret values) is Terraform (`infra/openbao-config`, hashicorp/vault provider, AppRole from SOPS); ESO syncs per-namespace stores (k8s auth + operator CA); SSO via Authentik (`sso-admin`/`sso-user`); UI at bao.icaninto.space (LAN + tailnet via the subnet router) |
| Authentik                    | Identity provider (`platform/authentik/`, namespace `authentik`) for every SSO client in the cluster: local accounts only (no external OAuth source), TOTP enforced at first login, password reset by a Blueprint recovery flow over an SMTP relay, config-as-code from Blueprint ConfigMaps; own CloudNativePG database, secrets synced by ESO from OpenBao. Public issuer at authentik.icaninto.space terminates at the windrunner Envoy Gateway and forwards plain HTTP to the Talos edge; LAN clients reach the Talos edge VIP directly and tailnet clients use the public or subnet-router path. OIDC for the apps that speak it, forward auth on the embedded outpost for the ones that do not (Longhorn, CF2CNP, Hubble UI on Talos; Atlantis and SeaweedFS admin on windrunner) |
| Headlamp                     | Kubernetes SIGs dashboard in its own `headlamp` namespace with **native OIDC login** against Authentik: the API server trusts that issuer (Talos `KubeAuthenticationConfig`, issuer `https://authentik.icaninto.space/application/o/headlamp/`), so every request carries the user's own `oidc:<login>` identity and the per-user bindings in `platform/headlamp/rbac.yaml` decide access; the pod's ServiceAccount is read-only `cluster-viewer` instead of the chart's cluster-admin. LAN at headlamp.icaninto.space, tailnet via `headlamp.<tailnet>.ts.net` |
| Tailscale Operator            | Exposes cluster services on the tailnet (Headlamp) and provides in-process API server proxy for kubectl from tailnet devices; the `lan-subnet-router` Connector advertises only the gateway VIPs (`192.168.0.200/32`, `192.168.0.23/32`, never the LAN subnet) so tailnet devices reach the LAN-only UIs and private SeaweedFS endpoints |
| External Secrets Operator   | Syncs Secrets from OpenBao through per-consumer namespaced stores on Talos and a dedicated `openbao-windrunner` ClusterSecretStore on windrunner (read-only AppRole `eso-windrunner`, paths `secret/windrunner-*`); e.g. the ARC runner PAT (`arc-runner-auth`) and the migrated app credentials |
| Reloader                     | Rolls a pod when a ConfigMap/Secret it references changes, opt-in per workload (`reloader.stakater.com/auto`): velero + node-agent, tailscale operator, external-dns, headlamp, grafana-mcp, and Grafana's datasource ConfigMap — rotating a credential no longer needs a manual `kubectl rollout restart` |
| Longhorn                     | Block storage on the worker nodes (dedicated 100 GiB disks, no reserved space, 150% scheduled-size overprovisioning); UI at longhorn.icaninto.space, behind Authentik forward auth. Carries small state only (Grafana's Postgres cluster, ARC tool cache) — the observability TSDBs live on the NAS |
| csi-driver-nfs + `nfs-nas`   | NFS CSI driver and the `nfs-nas` StorageClass (NAS 192.168.0.22:/nas, Retain) on both clusters: Talos backs the VictoriaMetrics and Loki PVCs; windrunner backs the shared `nas-media` RWX PV/PVC for the migrated app media
| Velero                       | Cluster backups: kopia fs-backup (no CSI snapshots) of k8s metadata + Longhorn PVC filesets to the SeaweedFS bucket `homelab-kubernetes-backups` (dedicated key via OpenBao/ESO); daily 03:30, 14d TTL; `emptyDir` + `nfs-nas` volumes excluded by the Velero resource policy; ServiceMonitor + two Grafana alert rules in `infra-health` |
| VictoriaMetrics + Loki       | Self-hosted observability stores in namespace `observability`: VictoriaMetrics single-node (metrics, 90-day retention) and Loki single binary (logs, filesystem TSDB v13, 2160h retention), both on `nfs-nas` PVCs |
| Grafana (OSS, local)         | Single Grafana instance managed by grafana-operator (namespace `observability`): datasources, folders, alert rules, contact point and notification policy are `platform/observability/` CRs; LAN at grafana.icaninto.space (Authentik SSO) and on the tailnet (Tailscale identity headers), both the same instance |
| Grafana MCP server           | Read-only mcp-grafana chart app (`platform/grafana-mcp/`, namespace `observability`) for MCP clients: Viewer-role service account, `--disable-write --disable-api`, caller bearer token on `/mcp`; LAN at grafana-mcp.icaninto.space — Pi reads dashboards, metrics, logs and alert rules through it |
| Grafana Cloud (free tier)    | Out-of-cluster watchdog only: the two `proxmox-maintenance` rules plus the `cluster-heartbeat` dead-man rule, notified to Discord; no cluster metrics/logs remote-write |
| grafana-operator             | Manages the local Grafana instance and delivers the chart-shipped dashboards from `platform/observability/dashboards/` (Cilium ×7 incl. the restored DNS Overview, Hubble flows, External Secrets, OpenBao), imported from the chart ConfigMaps (or the chart's OCI artifact) |
| Hubble Observer + CF2CNP     | Streams Cilium Hubble flows (DROPPED verdicts) to Loki; Grafana dashboard "Cilium Flows - Hubble Observer" (grafana.com #23862) on the local instance; CF2CNP web UI generates CiliumNetworkPolicies from flows at cf2cnp.icaninto.space, behind Authentik forward auth |
| Hubble UI                    | Cilium's live service map (allowed vs dropped edges per namespace/workload), deployed standalone from the Cilium chart by ArgoCD in `kube-system`; LAN at hubble.icaninto.space behind Authentik forward auth, and not public — the tailnet reaches the same gated route through the subnet router |
| Network Policies dashboard   | Grafana dashboard "Network Policies" on the local instance: endpoint enforcement status (`cilium_policy_endpoint_enforcement_status` = wide-open endpoints), policies per namespace and namespaces without any policy (KSM `kube_networkpolicy_*`), allowed-vs-denied flows and drop reasons (Hubble metrics); scraped through the `cilium-agent` PodMonitor |
| Node Exporter Full           | Host metrics for all four Talos nodes: the node-exporter DaemonSet is scraped by the k8s-monitoring Alloy into VictoriaMetrics (the chart allowlists unioned with 58 extra families, ~5.3k series); the vendored grafana.com #1860 "Node Exporter Full" (in-repo ConfigMap) renders in the Grafana Talos folder. All five PVE hosts (`proxmox01`-`proxmox04` plus standalone `.21`) run node_exporter (the Debian `prometheus-node-exporter` and `prometheus-node-exporter-collectors` packages, installed by `ansible/proxmox-node-exporter.yml`, SMART via the collectors textfile timers) and are scraped by the same Alloy as job `pve-node`: the Talos nodes are QEMU guests with empty hwmon/powercap sysfs, so the dashboard's Hardware row (temps, RAPL package/DRAM watts via an added "Hardware Power (RAPL)" panel) only fills for the hypervisors |
| Proxmox host/guest dashboard | In-repo `proxmox` dashboard (Talos folder) over `pve-node` and `prometheus-pve-exporter`: host fleet telemetry, all six guests with state and CPU/memory/disk/network, cluster quorum, storage and ZFS health, SMART/NVMe wear. The exporter queries both Proxmox APIs with read-only `PVEAuditor` tokens from SOPS (Secret `pve-exporter-config`); the `proxmox` alert group in `platform/observability/alerting/proxmox.yaml` covers availability, capacity, hardware and saturation |
| Container Logs dashboard     | Cluster-wide log triage on the local instance (Logs folder): log volume by namespace, error/warn rate from Loki's `detected_level`, top noisy pods, crash/kill events (`reason`) and a filterable log explorer; grafana.com #16976 rev 7 adapted to this cluster's labels (in-repo ConfigMap), with a pre-commit hook that executes every dashboard LogQL query against Loki |
| Loki dashboards              | Loki chart 7.7.0's 9 self-monitoring dashboards (Loki folder), vendored from the chart ConfigMap sources: chunks, deletion, logs, operational, reads/resources, retention, writes/resources. The chart's `monitoring.serviceMonitor` scrapes Loki into VictoriaMetrics with `cluster=talos-cluster`; SingleBinary job/pod matchers are broadened to the one `observability/loki` job and `loki-.*` pod, mixin recording-rule expressions are inlined for the latency panels, Loki 3.6 metric names are mapped, and datasource/cluster/namespace variables are pinned in each CR. The recording-rules dashboard and optional backend rows are omitted because the stack runs SingleBinary on filesystem storage with no ruler metrics |
| Grafana Operator dashboard   | grafana-operator chart 5.26.0's operator dashboard (Observability folder), vendored from the chart `files/dashboard.json`; the raw ServiceMonitor in `platform/k8s-monitoring/grafana-operator-servicemonitor.yaml` scrapes it as job `grafana-operator-metrics-service`, and the KSM resource panels point at namespace `k8s-monitoring` with job `integrations/kubernetes/kube-state-metrics` |
| SeaweedFS dashboard          | SeaweedFS chart 4.58's dashboard (Storage folder), vendored with the distributed master/filer job matchers dropped for the allInOne deployment and panels needing 4.49+ metrics or the disabled vector engine pruned; the k8s-monitoring Alloy scrapes its metrics NodePort on windrunner as job `seaweedfs` with namespace/pod/exported_instance labels |
| Longhorn dashboard           | grafana.com #16888 Longhorn Monitoring & Backups (Storage folder), with the backup row and unused backup variables removed because no Longhorn backup target is configured; volume, node, disk, CPU/Memory and alert panels over the scraped `longhorn-backend` job |
| Velero dashboard             | Grafana `velero-2-mixin` overview (Backups folder), adapted to the `velero` scrape job with the instance variable selectable as All so historical pod IPs do not hide current backup data |
| cert-manager dashboard       | grafana.com #11001 cert-manager (Kubernetes folder), with the ACME client row removed because this cert-manager version exports no `certmanager_http_acme_client_request_count`; certificate expiry and readiness panels over the `integrations/cert-manager` job |
| External DNS dashboard       | grafana.com #15038 External DNS (Kubernetes folder), with the A/AAAA record gauges adapted to the current `record_type` label on `external_dns_registry_records`, `external_dns_source_records` and `external_dns_controller_verified_records` |
| VictoriaMetrics dashboard    | grafana.com #10229 VictoriaMetrics single-node (Observability folder), covering ingestion, query latency/errors, storage, merges and process resources from the `vmsingle-victoria-metrics-single-server` job |
| Kubernetes Views dashboards  | Upstream dotdc "Kubernetes / Views" suite on the local instance (Kubernetes folder): Global, Namespaces, Nodes and Pods views over the Alloy-scraped cAdvisor/kube-state-metrics/node-exporter series; grafana-operator imports grafana.com 15757-15760 by ID and re-resolves the newest revision each reconcile, and the k8s-monitoring allowlists were extended for the pod status/QoS, OOM/throttle and resource-count metrics the panels read |
| Dashboard alerts            | Grafana alert groups ported from the dashboards' upstream projects: the kubernetes-mixin workload/storage/node rules (`platform/observability/alerting/kubernetes.yaml`) and the adinhodovic/argo-cd-mixin rules (`platform/observability/alerting/argocd.yaml`); expressions stay upstream-verbatim minus the job/metrics_path matchers this cluster doesn't produce, and only firing series are returned, so the threshold evaluator fires on any result |
| GitHub Actions runners dashboard | In-repo dashboard (GitHub Actions folder) over the ARC listener/controller metrics: jobs and failures per workflow job, runner-minutes consumed per workflow, queue wait vs execution percentiles, pool desired/registered/busy/idle with saturation and queue depth, per-runner-pod CPU/memory/restarts/OOMs and controller reconcile health. Failure columns are summed as `failed or started*0` so a failure-free range keeps them. Runner job lines come from Loki; per-run links (run number, branch, SHA, conclusion) come from Grafana's GitHub data source (`platform/observability/grafana-github-datasource.yaml`, plugin installed through the CR's `plugins`, read-only PAT from SOPS) because ARC metrics carry no run id |
| ArgoCD dashboard            | Official ArgoCD example dashboard (`examples/dashboard.json`, pinned to the deployed ArgoCD version) on the local instance (ArgoCD folder): application health/sync overview, sync failures, reconciliation and kubectl performance, repo-server Git activity and component resources; imported from the argoproj repo URL, with the `datasource` variable pointed at VictoriaMetrics |
| spegel                       | Peer-to-peer container image distribution between nodes              |
| Agent Sandbox                | Sandboxed agent workloads (`agents.x-k8s.io` CRDs + controller, extensions enabled) from the upstream git-pinned Helm chart; ArgoCD-managed, metrics scraped into VictoriaMetrics |
| Alert triage                 | Every Grafana alert also starts a sandboxed pi agent (`platform/alert-triage/`, namespace `alert-triage`): Argo Events webhook intake → `SandboxClaim` → pi with the read-only Grafana MCP server and read-only `kubectl`, posting a verdict (actionable? root cause, suggested fix) to Discord; a Loki-backed flap gate (suppressed while the prior verdict was NOISE/NO_ACTION, re-armed after ACTIONABLE), a 6h memory digest (earlier triages, cluster events, ArgoCD syncs) in every prompt, 3-claim quota, 20-min deadline |
| Memory rightsize             | The two memory rules (90% of limit, OOMKilled) start a second sandbox from the same webhook (`platform/alert-triage/memory-rightsize-*.yaml`): pi measures 14d of `container_memory_working_set_bytes`, applies the repo sizing convention (request = p95 → 64Mi, limit = max(1.5x request, 1.25x peak)) and the sandbox opens a PR touching only `platform/`/`apps/`/`charts/`; declines (Discord note only) on leaks and other non-size problems, one proposal per workload per 7d |
| PR preview                   | Every same-repo PR gets an Argo CD diff comment (`.github/workflows/pr-preview.yaml`): on a GitHub-hosted runner, `argocd-diff-preview` creates a throwaway kind cluster, installs Argo CD into it and posts the rendered diff — this check is the whole render gate; it is a required check on `main`, and PRs touching no `platform/`/`apps/`/`argocd/`/`charts/` manifest skip straight to a passing check |
| prometheus-operator-crds     | CRDs for the monitoring stack                                        |
| Actions Runner Controller    | Self-hosted GitHub Actions runners in-cluster (ARC), scale set `homelab-runner` |
| Cluster viewer role          | View-only user `viewer@talos-cluster`: built-in `view` aggregation, Secrets fully excluded; kubeconfig generated by the `viewer-kubeconfig` unit (CSR API, no CA key extraction) |
| Tenant access framework      | Data-driven tenants (`argocd/tenants/tenants.json` → `tenants` ApplicationSet + `charts/tenant-access`): namespace admin + cluster-wide read-only RBAC, ESO identity and a namespaced OpenBao store; the OpenBao mount/policies/roles come from the same file via the `openbao-config` unit |
| SOPS + age                   | One encrypted secrets file (`infra/secrets.sops.yaml`), age key never in git |
| Renovate                     | Automated dependency bumps (versions in `infra/env.hcl`, chart `targetRevision`s, workflows), self-hosted from `.github/workflows/renovate.yaml` with a GitHub App token |

## Repository layout

```
infra/              Terragrunt/OpenTofu units: cluster -> viewer-kubeconfig, addons -> argocd-config
  env.hcl           ALL unit inputs centralized (versions, nodes, secrets)
  root.hcl          shared remote_state (S3 backend on SeaweedFS, pbkdf2-encrypted) +
                    artifact-sync hooks (kubeconfig/talosconfig <-> bucket `artifacts/` prefix)
  secrets.sops.yaml single SOPS-encrypted secrets file (never plaintext)
  scripts/          sync-artifacts.sh (Terragrunt hook script)
  cluster/          Talos cluster + Cilium; writes artifacts/kubeconfig + talosconfig,
                    and converges the rendered inline manifests on every apply
  viewer-kubeconfig/ Mints the view-only client cert + kubeconfig (CSR API, no CA key extraction)
  addons/           Installs ArgoCD, cert-manager, external-dns, OpenBao namespace + OIDC Secret (self-init dataFrom), headlamp namespace + OIDC Secret, ARC namespaces (runner PAT now synced by ESO from OpenBao)
  openbao-config/   unit: everything inside OpenBao (hashicorp/vault provider, AppRole from SOPS; tenants, windrunner ESO role, secret data)
  argocd-config/    ArgoCD bootstrap ApplicationSet (app-of-appsets) + the `windrunner-apps` project, private-repo credential and ApplicationSet
argocd/appsets/     committed ApplicationSets (apps, pdeu, tenants) and the `platform`
                    app-of-apps, applied via the Terraform bootstrap ApplicationSet
argocd/tenants/     tenant list (source of truth for the tenants ApplicationSet and the
                    openbao-config unit)
charts/             in-repo Helm charts rendered by ApplicationSets (tenant-access)
platform/           ArgoCD-managed cluster-level resources: one folder per
                    component with an application.yaml that applies the Helm
                    chart plus every manifest beside it (namespace, ESO
                    store/secret, routes, network policies); e.g. velero/,
                    openbao/, tailscale-operator/, arc/, observability/,
                    atlantis/, seaweedfs/, envoy-gateway/, and the windrunner
                    networking/platform components (windrunner-envoy-gateway/,
                    windrunner-network/, windrunner-cert-manager/,
                    windrunner-external-dns/, windrunner-external-secrets/,
                    windrunner-csi-driver-nfs/, windrunner-storage/).
                    (Atlantis, SeaweedFS and the migrated apps run in the
                    windrunner k3s cluster, registered as a second ArgoCD
                    destination)
apps/               ArgoCD-managed end-user applications (one Application per
                    immediate folder: `argocd/`, `cheat-sh/`, `external-secrets-demo/`)
                    plus the private `bbayrakt/homelab-apps` repository's
                    `apps/*` paths managed by the `windrunner-apps` AppSet
docs/               cross-cutting ops docs (network-policies.md)
hack/               laptop-side dev tooling; grafana-dev/ runs a disposable local Grafana
                    and exports authored dashboards into the ConfigMap-backed CRs
ansible/            rolling PVE host maintenance playbook (proxmox01-04), the
                    node_exporter rollout for all five PVE hosts (standalone
                    `.21` in its own group), windrunner + NAS maintenance
                    playbooks/systemd units (Saturday 04:00 timer, post-boot
                    resume), and windrunner-k3s.yml (k3s management cluster +
                    Atlantis/SeaweedFS/ESO bootstrap and kubelet sysctls);
                    see ansible/README.md
.github/            CI workflows + scripts (pre-commit, PR preview diff)
.pre-commit-config.yaml  the single lint/format gate
renovate.json       dependency automation
```

## External apps (pdeu)

`argocd/appsets/pdeu/` onboards `github.com/dhaustein/pdeu-discord-bot` as a
externally-managed application, fully GitOps: the directory carries the `pdeu`
AppProject (namespace `pdeu` only, that one repo as source, no cluster-scoped
resources), the `pdeu` Namespace itself, and an ApplicationSet whose git
directory generator watches the repo's `deploy/` folder on `main` and
auto-syncs it into namespace `pdeu`. The generator yields no applications
until a `deploy/` folder is pushed to the repo's `main` branch; when it is,
the `pdeu-discord-bot` Application is generated and auto-synced.

## PR preview

Every same-repo PR runs `.github/workflows/pr-preview.yaml` on a **GitHub-hosted**
runner (`ubuntu-latest`), not on the self-hosted scale set: the diff builds its own
cluster and needs no cluster access or host credentials, so the self-hosted runners
keep only the jobs that do. It is a required check, so the workflow itself runs on
every PR (a paths-filtered required check that never runs would leave a PR pending
forever); an in-job changed-files check gates the expensive steps, so PRs touching no
GitOps-managed manifests (`platform/`, `apps/`, `argocd/`, `charts/`) skip straight to
a passing check.

1. **Diff:** `argocd-diff-preview` creates its own kind cluster on the runner's
   dockerd, installs Argo CD `10.10.5` into it — the same chart `infra/addons`
   deploys — and renders base vs. target there. It only renders the applications
   the diff touches (its own `--auto-detect-files-changed`).
2. **Comment:** the rendered diff is posted as one PR comment. Render errors
   (bad values, missing chart, template errors) fail the check — the render
   gate is Argo CD's own rendering, so there is no helm-vs-kubectl divergence.

That is the entire gate: no preview deployment, no health checks. Coverage now:
render errors in this workflow, raw-manifest schema validation (kubeconform) in
pre-commit, and human review of the diff (resource declarations included).
Runtime behavior (crashloops, image errors, webhook rejections) is a post-merge
concern: ArgoCD syncs on merge, the local Grafana watches the result, rollback
is a git revert.

The workflow needs no credentials and no host-cluster access: the repository and
every chart it renders are public, so the ephemeral cluster clones them anonymously
(`arc-runner` holds no RBAC), and everything the preview creates dies with the runner
VM. Its cost is the cluster build: ~2.5 GB of kind-node and Argo CD image pulls on
every run, into a store that is never warm — hence the GitHub-hosted VM, whose native
dockerd and network do that in 21s + 36s (job 1m22s end to end). One image is
redirected: the chart's redis lives on ECR Public, which rate-limits anonymous
pulls per IP, so `.github/argocd-config/values.yaml` pulls the same tag from
Docker Hub.

Runner pods keep their caches pod-local and hydrate them from a shared
Longhorn RWX seed volume (`gha-runner-tool-cache` PVC in `arc-runners`, from
`platform/arc/`):

- `local/` (emptyDir, `sizeLimit: 10Gi` — a pod exceeding it is evicted
  instead of silently eating node disk) — the pod's own working cache:
  `runner/`
  (`RUNNER_TOOL_CACHE` for `Azure/setup-kubectl`, `Azure/setup-helm`,
  `actions/setup-python` and `terraform-linters/setup-tflint`; kubectl must
  match `kubernetes_version` in `env.hcl`), `mise/` (`MISE_DATA_DIR` for
  the pre-commit workflow's `jdx/mise-action` terragrunt/tofu installs) and
  `pre-commit/` (`PRE_COMMIT_HOME` hook environments).
- `seed/` (RWX volume) — tarballs of the warmed `runner`, `mise` and
  `pre-commit` (hook environments) trees, published by the
  `.github/workflows/warm-tool-cache.yaml` workflow (the only writer,
  atomic `tar` + `mv`). The warm workflow wipes the pod-local trees before
  rebuilding, so the seed is a pure function of the repo's current pins —
  setup actions and pre-commit never prune old versions, and without the
  wipe every Renovate pin/rev bump would accumulate in the seed forever
  (measured: 5.5 GB of dead hook envs, 1.45 GB seed). mise runs with
  `cache: false` (the pod-local cache replaces it; a GitHub-cache restore
  would cost ~200 MB per job and could resurrect pre-wipe versions). At
  every pod start
  the runner command extracts them into the emptyDir (best-effort: a missing
  or torn archive means a cold start with downloads).

Caches are per-pod by design, so jobs run fully concurrent: setup actions
only ever write pod-local paths and never race each other on the shared
volume. The scale set runs `minRunners: 1` so one pod is always alive with
warm caches; extra pods scale up under backlog and hydrate in seconds. The
warming workflow runs nightly, on `workflow_dispatch`, and on pushes to its
own file, `pre-commit.yaml` or `.pre-commit-config.yaml` (Renovate version
bumps re-warm automatically).

These directories must be writable by the job user for the setup actions to
populate them, and the tool-cache actions trust cache hits without
verification. Job code could plant a fake kubectl/helm/tflint there that
later runs would execute. Accepted trade-off for a homelab with trusted PR
authors: code running in a PR's own job already has the same-run exposure
(runner SA token).

`pre-commit.yaml` runs on this self-hosted runner, so the warmed tools are
consumed by every push and same-repo PR. Fork PRs skip both gates: the trade-off
above assumes trusted PR authors, `pre-commit` executes the PR's own hook config,
and a fork's token cannot write the preview comment. PR runs are diff-scoped
(`pre-commit run --from-ref <base> --to-ref HEAD` — only files changed by the
PR are checked, so a docs-only PR skips the chart renders and tflint/kubeconform
passes); pushes to `main` always run the full `--all-files` sweep, as do PRs
whose diff touches hook config (`.pre-commit-config.yaml`, `.yamllint.yaml`,
`.secrets.baseline`, `infra/cluster/.tflint.hcl`, the local hook scripts). One
exception: kubeconform — `bmuschko/setup-kubeconform` cannot use the tool
cache (it always downloads), and we deliberately do not hand-download
binaries into the cache, so its binary stays per-run (~5 MB, same cost as
on `ubuntu-latest`) — only its CRD schema downloads are cached
(`kubeconform.sh` passes `-cache` into `RUNNER_TOOL_CACHE/kubeconform`, the
nightly warm wipe is the schema refresh).

The seed volume uses a dedicated StorageClass (`longhorn-rwx-cache`, see
`platform/arc/storage-class.yaml`) that tunes the NFS mount
options for cache-like data: `async` (writes acknowledged without waiting for
the server commit — the cache is disposable, so the small crash-loss risk is
acceptable), `noatime`, and 1 MiB `rsize`/`wsize`.

The CLIs without setup actions (argocd-diff-preview, gh, kind) are
installed per-run by the PR preview workflow itself from its `*_VERSION` job
env pins (Renovate-tracked), so a bump is a single value and no cache warm-up
is needed.

Any workflow that later moves to the self-hosted runner just uses the same
setup actions; the warming workflow keeps the cache warm.

## Dependency automerge

Renovate automerges routine dependency PRs (see `renovate.json`): patch and digest
updates merge themselves by squash once the release is at least 3 days old. The
`renovate` group (the self-hosted engine and its pre-commit validator) also
automerges, including majors, without `needs-review` or analysis. Every other
minor and major bump is held — Renovate's own `automerge: false` plus a
`needs-review` label — so it waits for one merge click. Infra PRs (`infra/**`)
use Atlantis as their sole merger (plan → apply → squash-merge, apply-before-merge
preserved), and the apply automation skips any PR carrying the hold label.

The two required checks on `main` are `pre-commit` and `preview` (the Argo CD diff
from the PR preview workflow).

A held PR also starts a sandboxed analysis of the bump
(`platform/alert-triage/breaking-change-agent-config.yaml`) when it receives the
`needs-review` label and when its head SHA changes
(`.github/workflows/breaking-change-analysis.yaml`): the agent reads the release
notes (following a link-only body to the real changelog), greps this repository
for the setting, Helm value or API the change touches, and updates one marked PR
comment with `VERDICT: IMPACT | NO_IMPACT | UNKNOWN`, what changed, whether this
repository is exposed, and the concrete action. A new push cancels only that
PR's previous run and deletes its superseded claim before starting the replacement;
the comment records the analyzed head and is not updated by a stale run. Renovate
self-updates skip analysis. The agent never writes, and the PR still needs a human
merge.

Infra PRs get their apply comment on their own:
`.github/workflows/renovate-atlantis-apply.yaml` runs
`.github/scripts/renovate-atlantis-apply.py` when the `pre-commit`,
`preview` or `breaking-change-analysis` workflow completes and whenever a commit
status changes on the repository — the status trigger is what picks a PR up when
Atlantis posts its `atlantis/plan` status, which is usually the last gate to turn
green. The script comments `atlantis apply` on the head SHA once, and only when
every commit status and check run on that SHA is green and Atlantis has posted a
successful `atlantis/plan` status for that same SHA. A failed `atlantis/apply`
earns one retry, allowed past the red combined status while that failure is the
only non-green context and the bot has commented once already — two comments per
SHA is the ceiling, so a permanently failing apply cannot loop. A PR carrying
`needs-review` is never auto-applied: Renovate holds exactly the bumps a human has
to decide on, and one `atlantis apply` comment from that human applies and merges.
The comment is authored by
`github-actions[bot]` with the workflow's `GITHUB_TOKEN`, adds no secret, and a
rebase or new push is evaluated afresh.

One-time admin setup (idempotent, re-runnable):

```sh
gh api -X PATCH repos/infrabytes/homelab-kubernetes -F allow_squash_merge=true
gh label create needs-review --repo infrabytes/homelab-kubernetes \
  --description 'Renovate hold: minor/major bump needs a human merge' --force
gh api -X PUT repos/infrabytes/homelab-kubernetes/branches/main/protection --input - <<'EOF'
{
  "required_status_checks": {"strict": false, "contexts": ["pre-commit", "preview"]},
  "enforce_admins": true,
  "required_pull_request_reviews": null,
  "restrictions": null,
  "allow_force_pushes": false,
  "allow_deletions": false
}
EOF
```

`pre-commit` and `preview` run on the self-hosted runner, so a stalled runner
stalls all merges (required checks never complete); Renovate retries on later runs
and nothing is lost.

### Self-hosted Renovate

`.github/workflows/renovate.yaml` runs on `ubuntu-latest`:
`actions/create-github-app-token` mints a one-hour installation token for the
`infrabytes-renovate` GitHub App and `renovatebot/github-action` runs the engine
version pinned in `RENOVATE_VERSION` — the same release stream as the
`renovatebot/pre-commit-hooks` rev in `.pre-commit-config.yaml`, and one
`renovate` group bump moves both. Global config is env-only
(`RENOVATE_PLATFORM`, `RENOVATE_REPOSITORIES`), so `renovate.json` stays the
repository config instead of doubling as global config.

Triggers: `0 5 * * *` UTC as the baseline, `workflow_dispatch` for a run on
demand, `pre-commit`/`PR Preview` completions on `renovate/*` branches, and
`issues`/`pull_request` `edited` events so ticking a Dependency Dashboard box
(matched by title) or a PR's "rebase/retry" box starts a run in seconds. The job
`if` narrows those edits to the dashboard and to `renovate/*` branches and
ignores the bot's own edits — Renovate rewrites both bodies on every run and an
App token's writes do fire workflow events. Renovate only manages dashboards it
authored itself (the issue query is filtered by author), so the self-hosted bot
creates its own dashboard rather than adopting the Mend-hosted one.

The `workflow_run` edge is what actually merges: Renovate merges only inside a
run, and a branch it just created or rebased is waiting on CI, so a later pass
does the merge. The cron cannot fill that role here, because GitHub's scheduler
runs hours late in this repo (`warm-tool-cache`'s `03:23` landed at 08:16-08:46
UTC on five consecutive days). The daily run is the backstop for discovering new
releases, not the merge path.

`prHourlyLimit: 0` in `renovate.json` compensates for the daily schedule: the
default of 2 would cap creation at ~2 PRs per day, while `prConcurrentLimit`
(20) bounds open PRs. The default of 10 is too low now that most minor and
major PRs wait for a human: ten parked bumps would stop Renovate from creating
the patch PRs that merge themselves. The `renovate` group rule turns
`minimumReleaseAge` off: only the pre-commit hook reports a release timestamp,
so the 3-day gate would hold the validator back while the image (no timestamp)
ran ahead, leaving the engine and its validator on different versions. The same
rule automerges the pair without analysis.

One-time setup (App creation is web-UI only; repository permissions
`Contents`, `Issues`, `Pull requests`, `Commit statuses` and `Checks` at
read+write, `Metadata: read`, and `Workflows: read+write` — the last is what
lets Renovate bump action pins inside `.github/workflows/**`. Renovate's docs
list more, but no administration, merge-queue, Dependabot-alert or
organization-members access is used here):

```sh
gh variable set RENOVATE_CLIENT_ID --body <app-client-id>
gh secret set RENOVATE_APP_PRIVATE_KEY < renovate-app.private-key.pem
gh workflow run renovate.yaml && gh run list -w renovate.yaml
```

The run needs no `GITHUB_TOKEN` permission: the App token does the writing, and
because it is an installation token the PRs it opens do trigger `pre-commit`
and `preview`, which a `GITHUB_TOKEN` PR would not. Uninstall the Mend
Renovate app once the self-hosted run is verified, so a single engine manages
branches — until then the old app keeps reading this repo's `renovate.json`
and can open branches under the same names. Renovate looks for its PRs with a
query filtered by author, so the new bot cannot see the old app's PRs at all:
tick their rebase boxes on the new dashboard **and close them**, or reusing
those branch names fails and the dashboard lists the updates as "Errored". The
legacy `renovate[bot]` login stays accepted by the apply script until its PRs
close.

## Getting started

### Prerequisites

- [Terragrunt](https://terragrunt.com/) and [OpenTofu](https://opentofu.org/)
- [talosctl](https://www.talos.dev/) (debugging and manual node operations;
  cluster upgrades are provider-driven)
- [sops](https://getsops.io/) + [age](https://github.com/FiloSottile/age) with the
  age key at `~/.config/sops/age/keys.txt` (or `SOPS_AGE_KEY_FILE`)
- Proxmox API token (bpg provider; see `infra/cluster/README.md` for required
  permissions)
- Cloudflare API token (DNS-01 certs + external-dns), set in
  `infra/secrets.sops.yaml`
- GitHub PAT (private `bbayrakt/homelab-apps` repo access for ArgoCD) + GitHub OIDC client for ArgoCD
  SSO login (GitHub-only, org-restricted; the local admin and password login
  are disabled) + the `argocd_tf_token` for the Terraform provider, all in
  `infra/secrets.sops.yaml`

### Bootstrap

```sh
cd infra
terragrunt apply --all    # cluster -> viewer-kubeconfig, addons (ArgoCD, cert-manager, external-dns) -> argocd-config (bootstrap ApplicationSet)
```

The `argocd-config` unit creates a bootstrap ApplicationSet that applies the
committed `platform` Application and `apps` ApplicationSet from
`argocd/appsets/`. ArgoCD syncs `platform/` and automatically creates one
Application per immediate `apps/<folder>/` directory; each recursively syncs
that folder with prune + selfHeal.

### Day-2 workflows

Infra changes go through PRs: open a PR touching `infra/` (or an `env.hcl`
version bump) and [Atlantis](https://www.runatlantis.io) autoposts a
`terragrunt plan` per affected unit; when all plans succeed, Atlantis applies
and squash-merges the PR (`automerge`). Comment commands (`atlantis plan`,
`atlantis apply -d <unit>`) still work for targeted runs. Plans and applies are
ordered by each project's `execution_order_group` in `atlantis.yaml` (cluster,
then viewer-kubeconfig/addons, then argocd-config), so the terragrunt dependency
graph, `errors.retry` and `-parallelism=1` all hold; a failed group aborts the
later ones.

Manual runs still work from a host with the age key:

```sh
cd infra
terragrunt plan --all     # infra changes: nodes, versions, Talos/Cilium config
terragrunt apply --all    # apply them
```

App changes: edit `platform/` or `apps/`, push to `main`. ArgoCD deploys. PRs
touching `platform/` or `apps/` get a diff comment
(see [PR preview](#pr-preview)). The migrated windrunner applications live in
the private `bbayrakt/homelab-apps` repository (`apps/<namespace>.yaml`); ArgoCD
watches its CI-validated `deploy` branch through the `windrunner-apps`
ApplicationSet and syncs each path to the matching namespace, with the
repository's own CI (`validate`) advancing `deploy` only after YAML and
manifests pass on `main`.

Version bumps (Renovate PRs on the `env.hcl` pins) apply the same way:
`terragrunt apply --all` upgrades Talos nodes in place (drain → reboot,
controlplane first, workers one at a time) and rolls Kubernetes via Talos's
`upgrade-k8s` (see
[`infra/cluster/README.md`](infra/cluster/README.md#upgrades-talos--kubernetes)).

Pushes to this repo also trigger an instant ArgoCD app refresh via a GitHub
webhook (shared secret + payload cap; see
[`infra/addons/README.md`](infra/addons/README.md#argocd-github-webhook)),
and a second webhook drives Atlantis PR automation
(`atlantis.icaninto.space`, a Helm release in the k3s management cluster on
`windrunner`, public through windrunner's Envoy Gateway, see
[Atlantis management cluster](#atlantis-management-cluster-k3s)).

Secrets: edit `infra/secrets.sops.yaml` with `sops` (re-encrypts on save). The
age key is not in the repo; all units decrypt via `env.hcl`. Runtime secrets
for workloads are synced from OpenBao by External Secrets Operator (see
[`platform/openbao/README.md`](platform/openbao/README.md)).

Validation: `pre-commit run --all-files` (terragrunt fmt/validate/tflint,
yamllint, kubeconform, ansible-lint, detect-secrets, sops-encrypted, ruff,
renovate-config-validator). CI runs the same on push/PR.

### Atlantis management cluster (k3s)

Atlantis applies `infra/cluster` (Talos/k8s upgrades, Cilium, the Proxmox VMs),
so it does not live in the cluster it repairs. It runs in the single-node k3s
cluster on the `windrunner` VM (192.168.0.23), registered in ArgoCD as cluster
`windrunner` and deployed from `platform/atlantis/` (chart
`runatlantis/atlantis` pinned in that Application, namespace `atlantis`). The
same cluster runs SeaweedFS and the migrated Compose applications; SWAG and
cloudflare-ddns are retired. Windrunner's Envoy Gateway (`platform/windrunner-network/`)
owns public ports 80 and 443 plus the qBittorrent and WireGuard listeners.

What lives where:

- The chart's `initConfig` fetches terragrunt, sops, kubectl and tofu into
  `/plugins` (first on PATH) at every pod start. tofu is the one that has to be
  there by name: terragrunt resolves `tofu` from PATH, and chart 7's images ship
  no terraform/tofu. The pin also feeds `defaultTFVersion`/`atlantis.yaml`'s
  `terraform_version`, so all three stay on one version. The server-side repo
  settings (formerly `repos.yaml` on the VM) are the chart's `repoConfig` value.
- `kubeconfig`/`talosconfig` and the two rendered inline manifests reach each
  checkout from the state bucket
  (`infra/scripts/sync-artifacts.sh`, run by the Terragrunt hooks), so the old
  `pre_workflow_hooks` copy is gone. Their home (`/var/tmp/homelab-artifacts`)
  is the `atlantis-credentials` `local-path` PVC, so it survives pod rolls.
- Credentials are not in git: the `atlantis-env` Secret in namespace `atlantis`
  holds `ATLANTIS_GH_USER`, `ATLANTIS_GH_TOKEN`, `ATLANTIS_GH_WEBHOOK_SECRET`,
  `ATLANTIS_API_SECRET` and `SOPS_AGE_KEY`, staged by the playbook from the
  VM's `~/appdata/atlantis/atlantis.env`.
- Windrunner's Envoy Gateway terminates TLS for `atlantis.icaninto.space` and
  routes it to the Atlantis Service; an Envoy `SecurityPolicy` runs Authentik
  forward auth in front of the UI while the exact `POST /events` route stays
  open for GitHub's signed webhook deliveries. The outpost check reaches the
  Talos embedded outpost through the `talos-edge` Backend (192.168.0.200:8080).
  The Service keeps its NodePort 30414 for the temporary SWAG rollback path.

Bootstrap, from a host with the Talos kubeconfig and the pinned collections
(`ansible-galaxy collection install -r ansible/requirements.yml`):

```sh
sops exec-env infra/secrets.sops.yaml \
  'ansible-playbook -i ansible/inventory.json ansible/windrunner-k3s.yml --check --diff'
sops exec-env infra/secrets.sops.yaml \
  'ansible-playbook -i ansible/inventory.json ansible/windrunner-k3s.yml'
kubectl --kubeconfig infra/cluster/artifacts/kubeconfig \
  apply -f ~/appdata/atlantis/cluster-windrunner.yaml  # written on windrunner
```

Re-runs are safe: they refresh `atlantis-env` after a GitHub token or age key
rotation and install k3s version bumps. Merge the PRs touching
`platform/atlantis/` and `platform/windrunner-*`; ArgoCD creates the `atlantis`
app and deploys the release. The GitHub webhook URL is unchanged
(`https://atlantis.icaninto.space/events`) and signature-verified through the
windrunner Envoy Gateway. Rollback to the preserved Compose stack is documented
below; the k3s side keeps nothing worth preserving, so open PRs just need a
fresh `atlantis plan`.

#### SeaweedFS

The same k3s cluster hosts the S3 store the repo depends on
(`platform/seaweedfs/`, chart `seaweedfs` pinned in that Application). Its
`allInOne` mode is the exact single `weed server -dir=/data -s3` process the
Docker container ran, now on a 100 Gi `local-path` PVC
(`seaweedfs-all-in-one-data`) with the `seaweedfs-admin` UI beside it. S3
(NodePort 30833), the admin UI (32346) and the metrics endpoint (30924, scraped
by the Talos k8s-monitoring Alloy) keep their NodePorts for the rollback path;
normal traffic enters through windrunner's Envoy Gateway over its ClusterIP
Services. Envoy `SecurityPolicy` allowlists restrict both `s3.icaninto.space`
and `seaweedfs.icaninto.space` to LAN, WireGuard and tailnet CIDRs; the admin UI
is additionally gated by Authentik forward auth, while S3 stays sigv4
key-authenticated. The names are manual static Cloudflare A records pointing to
`192.168.0.23` (the router resolves them for LAN/tailnet clients; the FRITZ!Box
exception for the exact FQDNs is host-side). `infra/root.hcl`, Velero and
Authentik backups keep using `https://s3.icaninto.space/` unchanged.

The S3 identities are not in git: the playbook renders the
`seaweedfs-s3-config` Secret (key `seaweedfs_s3_config`, the `-s3.config`
file) from `infra/secrets.sops.yaml`, which is why it runs under
`sops exec-env`. SeaweedFS reads that file at start, so a key rotation needs a
`kubectl rollout restart deploy/seaweedfs-all-in-one` afterwards.

The release was cut over on 2026-10-24: the claim was seeded from the old
`~/appdata/seaweedfs/data` (a throwaway pod mounted the claim while the Docker
containers were stopped, `rsync -a` into the bound PV, then the pod was
deleted). That directory, both containers and their compose services are gone,
so the claim is the only copy of the buckets — rsync the PV directory off-host
if they should survive a windrunner reinstall.

### Windrunner k3s migration (2026-12-31)

The accepted Compose workloads now run in windrunner k3s from
`bbayrakt/homelab-apps` (pinned image digests, unchanged versions);
`config`/`data` live in local-path PVCs, media and downloads mount the NAS via
the `nas-media` RWX PVC, and credentials come from OpenBao through the windrunner
ESO store. Plex keeps host networking and `/dev/dri`; wg-easy keeps UDP 51820
and its sysctls (kubelet allowlist in `ansible/windrunner-k3s.yml`); qBittorrent
keeps 22548 TCP/UDP. The Servarr apps trust Envoy's pod CIDR for
`X-Forwarded-Proto` in their `config.xml` (`TrustedNetworks=10.42.0.0/16`), and
`https://s3.icaninto.space` remains the SeaweedFS endpoint for Velero, Authentik
backups and Terragrunt.

Original Compose (`/home/deschain/docker-compose.yml`), SWAG config and source
data remain under `/home/deschain/` with all Compose containers stopped; the
pre-migration backup (including the verified MariaDB dump) is at
`/var/backups/windrunner-pre-k3s-20261231/`. Two disk-damaged Nextcloud zips
were accepted as excluded from backup and sync.

### Dashboard authoring (grafana-dev sandbox)

Dashboards are authored against real data before they land in the repo.
`hack/grafana-dev/run.sh` starts a disposable Grafana on
`http://127.0.0.1:33000` with the production image (resolved from the live
Deployment), the production datasource names/UIDs pointed at port-forwarded
VictoriaMetrics and Loki, and every ConfigMap-backed dashboard preloaded.
After editing in the UI (Pi can drive it with the headless browser),
`./export-dashboard.py <uid> <dashboards-file.yaml>` writes the sandbox version
back into its ConfigMap and flips the `resyncPeriod` so grafana-operator
re-reads it; `./stop.sh` removes only what the sandbox started. See
[`hack/grafana-dev/README.md`](hack/grafana-dev/README.md).

Pi can also query the production stack directly through the read-only MCP
server at `https://grafana-mcp.icaninto.space/mcp` (caller bearer token; see
[`platform/grafana-mcp/README.md`](platform/grafana-mcp/README.md)).

### Alert triage

Alerts are not just announced: every notification also starts a triage sandbox
(`platform/alert-triage/`, namespace `alert-triage`). Grafana's alertmanager
posts the webhook to an Argo Events `EventSource`; the `Sensor` turns the
fingerprint into one `SandboxClaim`, which cold-starts a pi agent from
`SandboxTemplate/alert-triage`. The agent investigates with the read-only Grafana
MCP tools (metrics, Loki, alert rules, dashboards) and read-only `kubectl`
(`cluster-viewer`), then posts a verdict to Discord: `ACTIONABLE`/`NOISE`/
`NO_ACTION`, the evidence, the most likely root cause and a concrete fix. The
full report stays in the pod log (`{namespace="alert-triage"}` in Loki); a
`triage-failed:` line triggers its own Grafana rule.

Guardrails: claim names derive from the alert fingerprint (a re-fire while the
triage exists is skipped), a `ResourceQuota` holds at most three claims across both
agents, pods die at 20 minutes, and the claim (with its Sandbox) is collected five
minutes after the run finishes. Credentials live in OpenBao (`secret/alert-triage`) and
reach the pod through ESO; the webhook bearer token is Terraform-owned from SOPS.
See [`platform/alert-triage/README.md`](platform/alert-triage/README.md) for the
manifests, the secret layout and how to run a triage by hand.

### Memory rightsize

`Container memory above 90% of limit` and `Container OOMKilled` start a second agent
from the same webhook. It measures 14 days of the container's working set through the
MCP server, applies the repo's sizing convention, edits the owning manifest in a fresh
checkout and lets the sandbox push the branch and open the PR: one `rightsize/*` PR per
workload, deduped on the agent's own records (7 days) and on open PRs. When the series
climbs without a plateau the agent declines and says so on Discord — a bigger limit does
not fix a leak. The entrypoint commits only `platform/`, `apps/` and `charts/`, so a
rightsize PR can never trigger Atlantis; CI (pre-commit, the chart render check and the
PR diff) stays the gate before merge. The repository token is a fine-grained PAT at
`secret/memory-rightsize`, separate from the triage credentials.

### Cluster backups (Velero)

Velero (namespace `velero`, chart app in `platform/velero/`) keeps
one combined copy of the cluster: all namespaced and cluster-scoped resources
plus, via kopia filesystem backup, the Longhorn PVC filesets. The Schedule
`velero-daily-all` (note the chart's release-name prefix) runs daily at 03:30
into the SeaweedFS bucket `homelab-kubernetes-backups` with a 14-day TTL. There
is deliberately no CSI path: no snapshots, no VolumeSnapshotClasses, and the
aws credentials come from the ESO-owned `cloud-credentials` Secret (dedicated
bucket-scoped key from `secret/velero` in OpenBao — never the state-bucket
admin key).

The Velero server is cluster-internal only (nothing on a gateway); operations
run the `velero` CLI locally against the same kubeconfig as `kubectl`:

```sh
velero backup get                                   # list scheduled + manual backups
velero backup describe daily-all-<date> --details   # filesets: grafana-pg present, nfs-nas absent
velero backup logs daily-all-<date>                 # kopia upload log
velero backup create manual-<name> --from-schedule velero-daily-all  # run one now
velero restore create <name> --from-backup <backup> \
  --namespace-mapping <src-ns>:<scratch-ns>         # restore into a scratch namespace only
velero backup delete <backup>                       # prune early if needed
```

Restores always go to a scratch namespace via `--namespace-mapping` — never
over the original workload. Two caveats are accepted by design: the fileset
copies are crash-consistent (no fsfreeze), and Grafana's Postgres
(`grafana-pg`, Longhorn) is covered by that fileset alone. There is no
point-in-time recovery: a restore returns the cluster to the last fileset.
An operator who wants a second copy writes it to a bucket-scoped S3 key,
never the state-bucket admin pair, whose credentials also reach
`artifacts/kubeconfig` and `artifacts/talosconfig`.

Standing convention: `nfs-nas` and `emptyDir` volumes stay out of the kopia
filesets, enforced by the Velero resource policy the schedule template
references — a new NAS-backed workload needs no per-pod annotation. Keep the
pod annotation `backup.velero.io/backup-volumes-excludes: <volume-name>` for
one-off exclusions the policy can't infer (vmsingle and Loki still carry it
as belt & braces; see
[`platform/velero/README.md`](platform/velero/README.md)).

### PVE host maintenance

The four PVE hosts are patched automatically every Sunday 04:00
(Europe/Vienna) by the Ansible playbook in [`ansible/`](ansible/README.md),
run from the windrunner systemd timer: one host at a time (workers first with
cordon + drain, `proxmox01` last with a graceful VM shutdown only — expect
~2-5 min without the Kubernetes API during its reboot), reboots only when
required, waits for the Talos node and all Longhorn volumes to be healthy
before the next host, and reports per-host lines to Grafana Cloud Loki
(`job="proxmox-node-updates"`; failed-run + 8-day dead-man alerts live in
`infra/grafana-cloud-config/maintenance_alerts.tf`). Manual dry run and
single-host canary commands are in
[`ansible/README.md`](ansible/README.md#commands).

### Windrunner + NAS host maintenance

The windrunner k3s host and the NAS LXC are patched automatically every
Saturday 04:00 (Europe/Vienna) by `ansible/windrunner-node-updates.yml` from
the windrunner systemd timer: the NAS is patched (and restarted cleanly via
`pct` only when required) before windrunner; windrunner is patched, and only
when required quiesced (graceful drain, clean k3s stop), rebooted and resumed
by the boot-time `windrunner-node-updates-postboot.service` with a health gate
before the Talos-folder Alertmanager silences are lifted on both Grafanas.
Reports go to Grafana Cloud Loki under `job="windrunner-node-updates"`; the
failed-run + 8-day dead-man alert rules and the Windrunner Host Maintenance
dashboard live in `infra/grafana-cloud-config/`. Dry run, canary and recovery
commands are in [`ansible/README.md`](ansible/README.md). k3s itself stays
owned by `ansible/windrunner-k3s.yml`.

## Further reading

- [`infra/README.md`](infra/README.md): Terragrunt workflow, SOPS/age, unit ordering, view-only cluster access (`viewer@talos-cluster` kubeconfig)
- [`infra/cluster/README.md`](infra/cluster/README.md): Talos provisioning, Cilium inline manifest, networking, upgrades
- [`infra/addons/README.md`](infra/addons/README.md): ArgoCD bootstrap, adding apps
- [`infra/argocd-config/README.md`](infra/argocd-config/README.md): bootstrap ApplicationSet
- [`AGENTS.md`](AGENTS.md): guidance for AI coding agents working in this repo
