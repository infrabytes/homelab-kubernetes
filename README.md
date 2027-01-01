# Homelab Kubernetes

GitOps-driven homelab Kubernetes cluster: Talos Linux (1 controlplane, 3 workers)
on Proxmox VE, provisioned with Terragrunt + OpenTofu (`infra/`) and delivered by
ArgoCD from this repo (`platform/` + `apps/`). Pushing to `main` deploys.

## Stack

| Component                    | Role                                                                 |
|------------------------------|----------------------------------------------------------------------|
| Talos Linux                  | Immutable OS from Image Factory schematics (extensions intel-ucode, iscsi-tools, util-linux-tools), static-IP kernel args |
| Kubernetes                   | Proxmox VE cluster, 4 nodes, LAN 192.168.0.0/24                      |
| Terragrunt + OpenTofu        | Provisioning: `cluster -> addons -> argocd-config`                   |
| Cilium                       | CNI (kube-proxy-free), L2 LB (LB-IPAM 192.168.0.200-219), WireGuard encryption, Hubble |
| Envoy Gateway                | Standalone Gateway API on both clusters (`platform/envoy-gateway/`, `platform/windrunner-envoy-gateway/`): Talos `homelab` 192.168.0.200; windrunner `public` 192.168.0.23 owns public 80/443 (port 80 → HTTPS), qBittorrent 22548 TCP/UDP and WireGuard 51820 UDP; selected Host routes forwarded to the Talos edge via an Envoy `Backend` |
| Network policies             | Phase-1 namespace isolation for chart-value workloads (values + ingress default-deny + Hubble-audited egress) under `platform/<component>/`; see `docs/network-policies.md` |
| ArgoCD                       | GitOps delivery: `platform` app-of-apps, `apps`/`pdeu`/`tenants` ApplicationSets and Terraform-managed `windrunner-apps` for private `bbayrakt/homelab-apps` (`argocd/appsets/`, Terraform bootstrap); UI argocd.icaninto.space |
| Windrunner k3s apps          | Migrated Compose workloads (sonarr, radarr, lidarr, prowlarr, qBittorrent, Plex, Audiobookshelf, Nextcloud, MariaDB, wg-easy; Unpackerr retired) from private `bbayrakt/homelab-apps` (`apps/*`), digest-pinned, ESO/OpenBao secrets, local-path + `nas-media` PVCs |
| cheat.sh                     | Self-hosted cheat sheets (`apps/cheat-sh/`, namespace `cheat-sh`): private `ghcr.io/infrabytes/cheat.sh` image, LAN/tailnet https://cheat.icaninto.space, baked-in sheets, caching disabled |
| Atlantis (k3s)               | Terraform PR automation for `infra/**` in single-node k3s on the `windrunner` VM (`platform/atlantis/`); Authentik-gated UI at atlantis.icaninto.space |
| SeaweedFS (k3s)              | S3 store for Terragrunt state, Velero and Authentik backups, windrunner k3s (`platform/seaweedfs/`, chart `allInOne`, `local-path` PVC); private `s3.`/`seaweedfs.icaninto.space` (static A `192.168.0.23`, CIDR allowlists, Authentik admin); NodePorts 30833/32346/30924 |
| cert-manager                 | Let's Encrypt DNS-01 (Cloudflare): ClusterIssuer `letsencrypt-dns01` on Talos for LAN hostnames; windrunner instance for public hostnames |
| external-dns                 | Cloudflare DNS from Gateways/HTTPRoutes: Talos owner `homelab`, windrunner owner `windrunner` (public → `213.255.219.230`); SeaweedFS and non-Kubernetes names are manual static records (cloudflare-ddns retired) |
| OpenBao                      | Vault-fork secrets manager via kubebao **OpenBao Operator** (raft ×3 on Longhorn, static seal, in-cluster TLS); self-init revokes the root token; inside config is Terraform (`infra/openbao-config`, hashicorp/vault, SOPS AppRole); ESO per-namespace stores; Authentik SSO (`sso-admin`/`sso-user`); UI bao.icaninto.space |
| Authentik                    | Cluster IdP (`platform/authentik/`): local accounts, TOTP, Blueprint config-as-code, CloudNativePG DB, ESO/OpenBao secrets; public issuer authentik.icaninto.space via windrunner Envoy Gateway → Talos edge; OIDC plus embedded-outpost forward auth (Longhorn, CF2CNP, Hubble UI, Atlantis, SeaweedFS admin) |
| Headlamp                     | SIGs dashboard (namespace `headlamp`), **native OIDC login** against Authentik (API server trusts `https://authentik.icaninto.space/application/o/headlamp/`; RBAC in `platform/headlamp/rbac.yaml`, ServiceAccount `cluster-viewer`); LAN headlamp.icaninto.space, tailnet `headlamp.<tailnet>.ts.net` |
| Tailscale Operator           | Tailnet exposure (Headlamp) + in-process API-server proxy for kubectl; `lan-subnet-router` advertises only gateway VIPs `192.168.0.200/32` and `192.168.0.23/32` (never the LAN subnet) |
| External Secrets Operator   | Syncs Secrets from OpenBao via namespaced stores on Talos and `openbao-windrunner` ClusterSecretStore (read-only AppRole `eso-windrunner`, `secret/windrunner-*`); e.g. `arc-runner-auth` |
| Reloader                     | Restarts pods on referenced ConfigMap/Secret changes, opt-in (`reloader.stakater.com/auto`): velero, tailscale operator, external-dns, headlamp, grafana-mcp, Grafana datasource ConfigMap |
| Longhorn                     | Worker-node block storage (dedicated 100 GiB disks, no reserved space, 150% scheduled-size overprovisioning); UI longhorn.icaninto.space behind Authentik forward auth; small state only (Grafana Postgres, ARC tool cache) |
| csi-driver-nfs + `nfs-nas`   | NFS CSI on both clusters (NAS 192.168.0.22:/nas, Retain): Talos VictoriaMetrics/Loki/Tempo PVCs, windrunner `nas-media` RWX PV/PVC |
| Velero                       | kopia fs-backup (no CSI snapshots) of k8s metadata + Longhorn filesets to SeaweedFS bucket `homelab-kubernetes-backups`; daily 03:30, 14d TTL; ServiceMonitor + two `infra-health` alert rules; see [Cluster backups](#cluster-backups-velero) |
| VictoriaMetrics + Loki + Tempo | Self-hosted VictoriaMetrics (single-node, 90-day), Loki (single binary, TSDB v13, 2160h) and Tempo (single binary, OTLP receivers on 4317/4318, 72h) in `observability` on `nfs-nas` PVCs |
| Grafana (OSS, local)         | Single grafana-operator instance (`observability`), GitOps CRs in `platform/observability/`; LAN grafana.icaninto.space (Authentik SSO) and tailnet |
| Grafana MCP server           | Read-only mcp-grafana (`platform/grafana-mcp/`, `observability`): Viewer service account, `--disable-write --disable-api`, bearer token on `/mcp`; LAN grafana-mcp.icaninto.space |
| Grafana Cloud (free tier)    | Out-of-cluster watchdog only: `proxmox-maintenance`, `windrunner-maintenance` + `cluster-heartbeat` rules to Discord; no cluster metrics/logs |
| grafana-operator             | Local Grafana manager; chart-shipped dashboards from `platform/observability/dashboards/` (Cilium ×7, Hubble flows, External Secrets, OpenBao) |
| Hubble Observer + CF2CNP     | Streams Cilium DROPPED flows to Loki; dashboard "Cilium Flows - Hubble Observer" (grafana.com #23862); CF2CNP UI at cf2cnp.icaninto.space behind Authentik forward auth |
| Hubble UI                    | Cilium live service map (`kube-system`); LAN hubble.icaninto.space behind Authentik forward auth, not public |
| Grafana dashboards            | In `platform/observability/dashboards/` unless noted: Network Policies, Node Exporter Full (grafana.com #1860; also all five PVE hosts as `pve-node`, Hardware row only for PVE hosts since Talos guests lack hwmon/powercap sysfs), Proxmox host/guest, Container Logs (#16976 rev 7, LogQL checked in pre-commit), Loki ×9 (7.7.0), Grafana Operator (5.26.0), SeaweedFS (4.58), Longhorn (#16888), Velero (`velero-2-mixin`), cert-manager (#11001), External DNS (#15038), VictoriaMetrics (#10229), Kubernetes Views (dotdc 15757-15760), GitHub Actions runners (Loki + GitHub data source `grafana-github-datasource.yaml`), ArgoCD example (`examples/dashboard.json`) |
| Grafana alerting              | In-repo groups under `platform/observability/alerting/`: upstream kubernetes-mixin/argo-cd-mixin plus proxmox, infra-health, authentik, alert-triage, capacity, critical, resources |
| spegel                       | Peer-to-peer image distribution between nodes                      |
| Agent Sandbox                | Sandboxed agent workloads (`agents.x-k8s.io` CRDs + controller), upstream git-pinned chart; metrics to VictoriaMetrics |
| Alert triage                 | Every Grafana alert starts a pi triage sandbox (`platform/alert-triage/`): Argo Events → `SandboxClaim` → pi + read-only Grafana MCP/kubectl → Discord verdict; flap gate, 6h memory digest, 5-claim quota, 20-min deadline |
| Memory rightsize             | Memory rules (90% of limit, OOMKilled) start a second sandbox: 14d p95 → sizing convention → one `rightsize/*` PR per workload (7d dedupe), declines leaks |
| PR preview                   | Same-repo PRs get an Argo CD render diff comment (`.github/workflows/pr-preview.yaml`, GitHub-hosted, required check) |
| prometheus-operator-crds     | CRDs for the monitoring stack                                        |
| Actions Runner Controller    | Self-hosted GitHub runners (ARC), scale set `homelab-runner` |
| Cluster viewer role          | View-only `viewer@talos-cluster` (`view` aggregation, Secrets excluded); kubeconfig from `viewer-kubeconfig` (CSR API, no CA key extraction) |
| Tenant access framework      | Data-driven tenants (`argocd/tenants/tenants.json` → `tenants` ApplicationSet + `charts/tenant-access`): namespace admin + cluster read-only RBAC, ESO identity, OpenBao store; mounts/roles via `openbao-config` |
| SOPS + age                   | One encrypted secrets file (`infra/secrets.sops.yaml`); age key not in git |
| Renovate                     | Dependency bumps (`infra/env.hcl` versions, chart `targetRevision`s, workflows) via self-hosted `.github/workflows/renovate.yaml` (GitHub App token) |

## Repository layout

```
infra/              Terragrunt/OpenTofu units: cluster -> viewer-kubeconfig, addons -> argocd-config
  env.hcl           ALL unit inputs (versions, nodes, secrets)
  root.hcl          shared remote_state (S3 on SeaweedFS, pbkdf2-encrypted) + artifact-sync hooks
                    (kubeconfig/talosconfig <-> bucket `artifacts/` prefix)
  secrets.sops.yaml the single SOPS-encrypted secrets file (never plaintext)
  scripts/          sync-artifacts.sh (Terragrunt hook script)
  cluster/          Talos + Cilium; writes artifacts/kubeconfig + talosconfig; converges rendered
                    inline manifests every apply
  viewer-kubeconfig/ view-only client cert + kubeconfig (CSR API, no CA key extraction)
  addons/           ArgoCD, cert-manager, external-dns, OpenBao namespace + OIDC Secret (self-init
                    dataFrom), headlamp namespace + OIDC Secret, ARC namespaces (runner PAT via ESO)
  openbao-config/   everything inside OpenBao (hashicorp/vault provider, SOPS AppRole; tenants,
                    windrunner ESO role, secret data)
  argocd-config/    ArgoCD bootstrap ApplicationSet + `windrunner-apps` project, private-repo
                    credential and ApplicationSet
argocd/appsets/     ApplicationSets (apps, pdeu, tenants) + the `platform` app-of-apps, applied by
                    the Terraform bootstrap ApplicationSet
argocd/tenants/     tenant list (source of truth for tenants ApplicationSet + openbao-config)
charts/             in-repo Helm charts rendered by ApplicationSets (tenant-access)
platform/           per component: application.yaml applying the Helm chart plus manifests beside
                    it (namespace, ESO store/secret, routes, network policies); e.g. velero/,
                    openbao/, tailscale-operator/, arc/, observability/, atlantis/, seaweedfs/,
                    envoy-gateway/, windrunner-envoy-gateway/, windrunner-network/,
                    windrunner-cert-manager/, windrunner-external-dns/,
                    windrunner-external-secrets/, windrunner-csi-driver-nfs/, windrunner-storage/.
                    Atlantis, SeaweedFS and migrated apps run in windrunner k3s (second ArgoCD
                    destination)
apps/               one Application per immediate folder (`argocd/`, `cheat-sh/`,
                    `external-secrets-demo/`) + private `bbayrakt/homelab-apps` `apps/*` via the
                    `windrunner-apps` AppSet
docs/               cross-cutting ops docs (network-policies.md)
hack/               laptop-side tooling; grafana-dev/ runs a disposable Grafana and exports
                    authored dashboards into ConfigMap-backed CRs
ansible/            PVE host maintenance (proxmox01-04), node_exporter rollout for all five PVE
                    hosts (`.21` own group), windrunner + NAS maintenance playbooks/systemd units
                    (Saturday 04:00 timer, post-boot resume), windrunner-k3s.yml (k3s cluster +
                    Atlantis/SeaweedFS/ESO bootstrap, kubelet sysctls); see ansible/README.md
.github/            CI workflows + scripts (pre-commit, PR preview diff)
.pre-commit-config.yaml  the single lint/format gate
renovate.json       dependency automation
```

## External apps (pdeu)

`argocd/appsets/pdeu/` onboards `github.com/dhaustein/pdeu-discord-bot` fully GitOps:
the `pdeu` AppProject (namespace `pdeu` only, that repo as source, no cluster-scoped
resources), the `pdeu` Namespace, and an ApplicationSet whose git directory generator
watches `deploy/` on `main` and auto-syncs it into namespace `pdeu`. It yields
nothing until a `deploy/` folder exists on `main`.

## PR preview

Every same-repo PR runs `.github/workflows/pr-preview.yaml` on a **GitHub-hosted**
runner (`ubuntu-latest`; needs no cluster access). A required check, so it runs on
every PR (paths-filtering a required check leaves PRs pending forever); an in-job
changed-files gate sends PRs touching no `platform/`, `apps/`, `argocd/` or
`charts/` manifest straight to passing.

1. **Diff:** `argocd-diff-preview` builds a kind cluster on the runner's dockerd,
   installs Argo CD `10.10.5` (the `infra/addons` chart), renders base vs. target
   for applications the diff touches (`--auto-detect-files-changed`).
2. **Comment:** one PR comment with the diff. Render errors (bad values, missing
   chart, template errors) fail the check; rendering is Argo CD's own (no
   helm-vs-kubectl divergence).

No preview deployment or health checks follow. Coverage: render errors here, raw
manifests via kubeconform in pre-commit, human diff review (resource declarations
included); runtime issues (crashloops, bad images, webhook rejections) surface
post-merge via ArgoCD sync + Grafana; rollback is a git revert.

No credentials or host-cluster access: repo and charts are public, the ephemeral
cluster clones anonymously (`arc-runner` has no RBAC), and everything dies with the
runner VM. Cost is the never-warm cluster build (~2.5 GB of kind-node + Argo CD
pulls per run), hence the GitHub-hosted VM, whose dockerd/network do it in 21s + 36s
(job 1m22s). `.github/argocd-config/values.yaml` pulls redis from Docker Hub instead
of ECR Public (rate-limits anonymous pulls per IP).

Runner caches are pod-local, hydrated from a shared Longhorn RWX seed volume
(`gha-runner-tool-cache` PVC in `arc-runners`, `platform/arc/`):

- `local/` (emptyDir, `sizeLimit: 10Gi`; overflow evicts the pod, not node disk):
  `runner/` (`RUNNER_TOOL_CACHE` for `Azure/setup-kubectl`, `Azure/setup-helm`,
  `actions/setup-python`, `terraform-linters/setup-tflint`; kubectl must match
  `kubernetes_version`), `mise/` (`MISE_DATA_DIR` for `jdx/mise-action`
  terragrunt/tofu) and `pre-commit/` (`PRE_COMMIT_HOME`).
- `seed/` (RWX): tarballs of the warmed trees, written only by
  `.github/workflows/warm-tool-cache.yaml` (atomic `tar` + `mv`), which wipes
  pod-local trees first so the seed is a pure function of current pins (setup
  actions/pre-commit never prune; otherwise Renovate bumps accumulate forever).
  `mise` uses `cache: false` (pod-local cache replaces it; a GitHub-cache restore
  could resurrect pre-wipe versions). Pod start extracts best-effort (torn/missing
  archive = cold start).

Per-pod caches keep jobs concurrent without races; `minRunners: 1` keeps one warm
pod alive, extra pods hydrate in seconds. Warming runs nightly, on
`workflow_dispatch`, and on pushes to its own file, `pre-commit.yaml` or
`.pre-commit-config.yaml`. The cache dirs must be job-user writable and cache hits
are trusted unverified: job code could plant a fake kubectl/helm/tflint for later
runs — accepted for trusted PR authors, since a PR's own job already has same-run
exposure (runner SA token).

`pre-commit.yaml` runs on this runner. Fork PRs skip both gates (trusted authors;
`pre-commit` runs the PR's hook config; fork tokens cannot write the comment). PR
runs are diff-scoped (`pre-commit run --from-ref <base> --to-ref HEAD`: changed
files only, so docs-only skips chart renders and tflint/kubeconform); pushes to
`main` and PRs touching hook config (`.pre-commit-config.yaml`, `.yamllint.yaml`,
`.secrets.baseline`, `infra/cluster/.tflint.hcl`, local hook scripts) run
`--all-files`. Kubeconform is the exception — `bmuschko/setup-kubeconform` always
downloads and we do not hand-fetch binaries, so its binary is per-run (~5 MB, same
as `ubuntu-latest`); only CRD schemas are cached (`kubeconform.sh` `-cache` into
`RUNNER_TOOL_CACHE/kubeconform`, refreshed by the nightly wipe).

Seed volume StorageClass `longhorn-rwx-cache` (`platform/arc/storage-class.yaml`):
`async` (no server-commit wait; disposable cache, small crash-loss risk accepted),
`noatime`, 1 MiB `rsize`/`wsize`. CLIs without setup actions (argocd-diff-preview,
gh, kind) install per-run from the workflow's `*_VERSION` env pins
(Renovate-tracked) — one value per bump, no warm-up.

## Dependency automerge

Renovate automerges routine bump PRs (`renovate.json`): patch/digest updates
squash-merge at ≥3 days old; the `renovate` group (engine + pre-commit validator)
automerges too, majors included, without `needs-review` or analysis. Other
minor/major bumps are held (`automerge: false` + `needs-review`) for one merge click.
Infra PRs merge only via Atlantis (plan → apply → squash-merge, apply-before-merge
preserved); the apply automation skips held PRs. Required checks on `main`:
`pre-commit` and `preview` (the Argo CD diff).

Held PRs also get sandboxed bump analysis
(`platform/alert-triage/breaking-change-agent-config.yaml`) on `needs-review` and
head-SHA changes (`.github/workflows/breaking-change-analysis.yaml`): the agent
reads release notes (following link-only bodies to the changelog), greps the repo
for the touched setting/value/API, and updates one marked PR comment with
`VERDICT: IMPACT | NO_IMPACT | UNKNOWN`, what changed, repo exposure and the
concrete action. A new push cancels only that PR's prior run, deleting its
superseded claim first; the comment records the analyzed head and stale runs never
update it. Renovate self-updates skip analysis. The agent never writes; humans still
merge.

Infra apply comments are automatic: `.github/workflows/renovate-atlantis-apply.yaml`
runs `.github/scripts/renovate-atlantis-apply.py` on completion of `pre-commit`,
`preview` or `breaking-change-analysis` and on every commit-status change — the
status trigger catches `atlantis/plan`, usually the last gate. It comments
`atlantis apply` on the head SHA once, only when every status and check run on that
SHA is green and Atlantis posted a successful `atlantis/plan` for that SHA. A
failed `atlantis/apply` earns one retry (allowed past the red combined status while
that failure is the only non-green context and the bot has commented once); two
comments per SHA max, so a permanently failing apply cannot loop. `needs-review`
PRs never auto-apply: one human `atlantis apply` applies and merges. The comment
comes from `github-actions[bot]` with the workflow's `GITHUB_TOKEN` (no secret);
rebases and new pushes re-evaluate.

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

`pre-commit` runs on the self-hosted runner (the preview job is GitHub-hosted), so a
stalled self-hosted runner stalls all merges; Renovate retries later and nothing is lost.

### Self-hosted Renovate

`.github/workflows/renovate.yaml` runs on `ubuntu-latest`:
`actions/create-github-app-token` mints a one-hour installation token for the
`infrabytes-renovate` GitHub App; `renovatebot/github-action` runs the engine pinned
in `RENOVATE_VERSION` — same release stream as the `renovatebot/pre-commit-hooks`
rev, moved together by one `renovate` group bump. Global config is env-only
(`RENOVATE_PLATFORM`, `RENOVATE_REPOSITORIES`), keeping `renovate.json` repo-only.

Triggers: `0 5 * * *` UTC baseline, `workflow_dispatch`, `pre-commit`/`PR Preview`
completions on `renovate/*`, and `issues`/`pull_request` `edited` events so ticking
a Dependency Dashboard box (title match) or a PR rebase box starts a run in seconds.
The job `if` limits edits to the dashboard and `renovate/*` and ignores the bot's own
edits (Renovate rewrites both bodies every run; App-token writes fire workflow
events). Renovate only manages dashboards it authored (author-filtered query), so
the self-hosted bot creates its own rather than adopting the Mend one.

The `workflow_run` edge is what merges: Renovate merges only inside a run, and a
new/rebased branch waits on CI for a later pass. The cron cannot do it — GitHub's
scheduler runs hours late here (`warm-tool-cache`'s `03:23` landed 08:16-08:46 UTC
five days running) — so the daily run only discovers releases.

`prHourlyLimit: 0` compensates the daily schedule (default 2 caps at ~2 PRs/day);
`prConcurrentLimit` is 20, not 10, because most minor/major PRs wait for a human and
ten parked bumps would block the self-merging patch PRs. The `renovate` group
disables `minimumReleaseAge`: only the pre-commit hook reports a timestamp, so the
3-day gate would hold the validator back while the timestamp-less image ran ahead;
that rule also automerges the pair.

One-time setup (App creation web-UI only; repo permissions `Contents`, `Issues`,
`Pull requests`, `Commit statuses`, `Checks` read+write, `Metadata: read`,
`Workflows: read+write` — the last lets Renovate bump action pins in
`.github/workflows/**`; no admin, merge-queue, Dependabot-alert or org-members
access):

```sh
gh variable set RENOVATE_CLIENT_ID --body <app-client-id>
gh secret set RENOVATE_APP_PRIVATE_KEY < renovate-app.private-key.pem
gh workflow run renovate.yaml && gh run list -w renovate.yaml
```

No `GITHUB_TOKEN` permission needed: the App token writes, and its
installation-token PRs trigger `pre-commit`/`preview` (a `GITHUB_TOKEN` PR would
not). Uninstall the Mend Renovate app once the self-hosted run is verified so one
engine manages branches — until then it keeps reading `renovate.json` and can open
branches under the same names. Renovate queries PRs by author, so the new bot cannot
see the old app's PRs: tick their rebase boxes on the new dashboard **and close
them**, or branch-name reuse fails ("Errored"). The legacy `renovate[bot]` login
stays accepted by the apply script until those PRs close.

## Getting started

### Prerequisites

- [Terragrunt](https://terragrunt.com/), [OpenTofu](https://opentofu.org/),
  [talosctl](https://www.talos.dev/) (debugging/manual node work; upgrades are
  provider-driven)
- [sops](https://getsops.io/) + [age](https://github.com/FiloSottile/age), age key
  at `~/.config/sops/age/keys.txt` or `SOPS_AGE_KEY_FILE`
- Proxmox API token (bpg provider; permissions in `infra/cluster/README.md`) and
  Cloudflare API token (DNS-01 + external-dns) in `infra/secrets.sops.yaml`
- GitHub PAT (private `bbayrakt/homelab-apps` access for ArgoCD), Authentik OIDC
  client for ArgoCD SSO (`authentik_argocd_client_secret`; local admin/password
  disabled), `argocd_tf_token` for the Terraform provider — all in
  `infra/secrets.sops.yaml`

### Bootstrap

```sh
cd infra
terragrunt apply --all    # cluster -> viewer-kubeconfig, addons (ArgoCD, cert-manager, external-dns) -> argocd-config (bootstrap ApplicationSet)
```

`argocd-config` creates a bootstrap ApplicationSet applying the committed `platform`
Application and `apps` ApplicationSet from `argocd/appsets/`. ArgoCD syncs
`platform/` and creates one Application per immediate `apps/<folder>/`, each
recursively synced with prune + selfHeal.

### Day-2 workflows

Infra changes go through PRs: a PR touching `infra/` (or an `env.hcl` bump) gets an
[Atlantis](https://www.runatlantis.io) `terragrunt plan` per affected unit; when all
pass, Atlantis applies and squash-merges (`automerge`). (`atlantis plan`,
`atlantis apply -d <unit>` comments still work.) Projects run by
`execution_order_group` in `atlantis.yaml` (cluster, then
viewer-kubeconfig/addons, then argocd-config), so the terragrunt DAG,
`errors.retry` and `-parallelism=1` hold; a failed group aborts later ones.

Manual runs still work from a host with the age key:

```sh
cd infra
terragrunt plan --all     # infra changes: nodes, versions, Talos/Cilium config
terragrunt apply --all    # apply them
```

App changes: edit `platform/` or `apps/`, push to `main`; ArgoCD deploys. PRs
touching `platform/` or `apps/` get a diff comment ([PR preview](#pr-preview)).
Migrated windrunner apps live in private `bbayrakt/homelab-apps`
(`apps/<namespace>.yaml`); ArgoCD watches its CI-validated `deploy` branch via the
`windrunner-apps` ApplicationSet (`validate` advances `deploy` only after YAML and
manifests pass on `main`).

Version bumps (`env.hcl` pins via Renovate) apply the same way: `terragrunt apply
--all` upgrades Talos nodes in place (drain → reboot, controlplane first, workers
one at a time) and rolls Kubernetes via Talos `upgrade-k8s` (see
[`infra/cluster/README.md`](infra/cluster/README.md#upgrades-talos--kubernetes)).

Pushes also trigger an instant ArgoCD app refresh via a GitHub webhook (shared
secret + payload cap;
[`infra/addons/README.md`](infra/addons/README.md#argocd-github-webhook)), and a
second drives Atlantis (`atlantis.icaninto.space`, a Helm release in windrunner k3s,
public via its Envoy Gateway; see [Atlantis management
cluster](#atlantis-management-cluster-k3s)).

Secrets: edit `infra/secrets.sops.yaml` with `sops` (re-encrypts on save); the age
key is not in the repo, all units decrypt via `env.hcl`. Runtime secrets come from
OpenBao via ESO ([`platform/openbao/README.md`](platform/openbao/README.md)).

Validation: `pre-commit run --all-files` (terragrunt fmt/validate/tflint, yamllint,
kubeconform, ansible-lint, detect-secrets, sops-encrypted, ruff,
renovate-config-validator); CI runs it on push/PR.

### Atlantis management cluster (k3s)

Atlantis applies `infra/cluster` (Talos/k8s upgrades, Cilium, Proxmox VMs), so it
does not live in the cluster it repairs. It runs in single-node k3s on the
`windrunner` VM (192.168.0.23), registered in ArgoCD as cluster `windrunner` and
deployed from `platform/atlantis/` (chart `runatlantis/atlantis`, namespace
`atlantis`). That cluster also hosts SeaweedFS and the migrated Compose apps; SWAG
and cloudflare-ddns are retired. Windrunner's Envoy Gateway
(`platform/windrunner-network/`) owns public 80/443 plus qBittorrent and WireGuard
listeners.

What lives where:

- Chart `initConfig` fetches terragrunt, sops, kubectl and tofu into `/plugins`
  (first on PATH) at pod start; tofu must exist by name (terragrunt resolves `tofu`
  from PATH, chart 7 images ship none), and its pin also feeds
  `defaultTFVersion`/`atlantis.yaml` `terraform_version`. Repo settings (formerly
  `repos.yaml`) are the chart's `repoConfig`.
- `kubeconfig`/`talosconfig` and the two rendered inline manifests reach each
  checkout from the state bucket (`infra/scripts/sync-artifacts.sh`, Terragrunt
  hooks), replacing `pre_workflow_hooks`, on the `atlantis-credentials` `local-path`
  PVC at `/var/tmp/homelab-artifacts` (surviving pod rolls).
- Credentials stay out of git: the `atlantis-env` Secret (namespace `atlantis`) holds
  `ATLANTIS_GH_USER`, `ATLANTIS_GH_TOKEN`, `ATLANTIS_GH_WEBHOOK_SECRET`,
  `ATLANTIS_API_SECRET`, `SOPS_AGE_KEY`, staged by the playbook from
  `~/appdata/atlantis/atlantis.env`.
- Envoy Gateway terminates TLS for `atlantis.icaninto.space` → Atlantis Service; a
  `SecurityPolicy` puts Authentik forward auth on the UI while exact `POST /events`
  stays open for signed GitHub webhooks (outpost check via `talos-edge` Backend,
  192.168.0.200:8080). NodePort 30414 stays for the SWAG rollback path.

Bootstrap (host with Talos kubeconfig and `ansible-galaxy collection install -r
ansible/requirements.yml`):

```sh
sops exec-env infra/secrets.sops.yaml \
  'ansible-playbook -i ansible/inventory.json ansible/windrunner-k3s.yml --check --diff'
sops exec-env infra/secrets.sops.yaml \
  'ansible-playbook -i ansible/inventory.json ansible/windrunner-k3s.yml'
kubectl --kubeconfig infra/cluster/artifacts/kubeconfig \
  apply -f ~/appdata/atlantis/cluster-windrunner.yaml  # written on windrunner
```

Re-runs are safe: refresh `atlantis-env` after token/age-key rotation and install k3s
bumps. Merge PRs touching `platform/atlantis/` and `platform/windrunner-*`; ArgoCD
creates the `atlantis` app. Webhook URL unchanged
(`https://atlantis.icaninto.space/events`, signature-verified through windrunner's
Envoy Gateway). Rollback to the Compose stack is below; the k3s side keeps nothing
worth preserving, so open PRs need a fresh `atlantis plan`.

#### SeaweedFS

Same k3s cluster, the S3 store (`platform/seaweedfs/`, chart `seaweedfs`).
`allInOne` runs the same `weed server -dir=/data -s3` process as before, on a 100 Gi
`local-path` PVC (`seaweedfs-all-in-one-data`) beside the `seaweedfs-admin` UI.
NodePorts stay for rollback — S3 30833, admin 32346, metrics 30924 (scraped by Talos
Alloy); normal traffic enters via windrunner's Envoy Gateway over ClusterIP
Services. Envoy `SecurityPolicy` allowlists restrict `s3.icaninto.space` and
`seaweedfs.icaninto.space` to LAN, WireGuard and tailnet CIDRs; admin UI also behind
Authentik forward auth, S3 stays sigv4 authenticated. Both names are manual static
Cloudflare A records to `192.168.0.23` (router resolves LAN/tailnet; the FRITZ!Box
exact-FQDN exception is host-side). `infra/root.hcl`, Velero and Authentik backups
keep `https://s3.icaninto.space/`.

S3 identities stay out of git: the playbook renders the `seaweedfs-s3-config` Secret
(key `seaweedfs_s3_config`, the `-s3.config` file) from `infra/secrets.sops.yaml`,
hence `sops exec-env`. SeaweedFS reads it at start, so rotate via `kubectl rollout
restart deploy/seaweedfs-all-in-one`.

The 2026-10-24 cut-over seeded the claim from `~/appdata/seaweedfs/data` (throwaway
pod mounting the claim while Docker containers were stopped, `rsync -a` into the
bound PV, then deleted). That directory and the containers are gone: the claim is the
only copy of the buckets — rsync it off-host if it must survive a windrunner
reinstall.

### Windrunner k3s migration (2026-12-31)

The accepted Compose workloads run in windrunner k3s from `bbayrakt/homelab-apps`
(pinned digests, unchanged versions): `config`/`data` in local-path PVCs,
media/downloads on the `nas-media` RWX PVC, credentials from OpenBao via the
windrunner ESO store. Plex keeps host networking and `/dev/dri`; wg-easy keeps UDP
51820 and its sysctls (kubelet allowlist in `ansible/windrunner-k3s.yml`);
qBittorrent keeps 22548 TCP/UDP. Servarr apps trust Envoy's pod CIDR for
`X-Forwarded-Proto` (`TrustedNetworks=10.42.0.0/16` in `config.xml`);
`https://s3.icaninto.space` remains the SeaweedFS endpoint for Velero, Authentik
backups and Terragrunt.

Original Compose (`/home/deschain/docker-compose.yml`), SWAG config and source data
remain under `/home/deschain/` with Compose containers stopped; the pre-migration
backup (including the verified MariaDB dump) is at
`/var/backups/windrunner-pre-k3s-20261231/`. Two disk-damaged Nextcloud zips were
accepted as excluded from backup and sync.

### Dashboard authoring (grafana-dev sandbox)

`hack/grafana-dev/run.sh` starts a disposable Grafana on `http://127.0.0.1:33000`
with the production image (from the live Deployment), production datasource
names/UIDs pointed at port-forwarded VictoriaMetrics/Loki, and every
ConfigMap-backed dashboard preloaded. After UI edits (Pi can drive a headless
browser), `./export-dashboard.py <uid> <dashboards-file.yaml>` writes back into the
ConfigMap and flips `resyncPeriod` so grafana-operator re-reads it; `./stop.sh`
removes only what the sandbox started. See
[`hack/grafana-dev/README.md`](hack/grafana-dev/README.md).

Pi can also query production via the read-only MCP server at
`https://grafana-mcp.icaninto.space/mcp` (caller bearer token;
[`platform/grafana-mcp/README.md`](platform/grafana-mcp/README.md)).

### Alert triage

Every notification starts a triage sandbox (`platform/alert-triage/`, namespace
`alert-triage`): alertmanager → Argo Events → `SandboxClaim` → pi agent with
read-only Grafana MCP tools and read-only `kubectl` (`cluster-viewer`), posting a
Discord verdict (`ACTIONABLE`/`NOISE`/`NO_ACTION`, evidence, root cause, fix). Full
report in the pod log (`{namespace="alert-triage"}` in Loki); `triage-failed:`
triggers its own Grafana rule. Guardrails: fingerprint-derived claim names,
`ResourceQuota` of 3 claims across both agents, 20-minute deadline, claim collected
5 minutes after the run. Credentials: OpenBao `secret/alert-triage` via ESO; webhook
token from SOPS. See [`platform/alert-triage/README.md`](platform/alert-triage/README.md).

### Memory rightsize

`Container memory above 90% of limit` and `Container OOMKilled` start a second agent
from the same webhook: it measures 14d of working set via MCP, applies the sizing
convention, edits the owning manifest in a fresh checkout, and the sandbox opens one
`rightsize/*` PR per workload (deduped 7d). Climbing series without a plateau get a
Discord decline (a bigger limit does not fix a leak). Only `platform/`, `apps/`,
`charts/` are committed, so no Atlantis trigger; CI gates merge. Token: fine-grained
PAT at `secret/memory-rightsize`.

### Cluster backups (Velero)

Velero (namespace `velero`, `platform/velero/`) keeps one combined copy: all
resources plus kopia filesystem backups of Longhorn PVC filesets. Schedule
`velero-daily-all` (chart release-name prefix) runs daily 03:30 into SeaweedFS
bucket `homelab-kubernetes-backups`, 14-day TTL; no CSI path (no
snapshots/VolumeSnapshotClasses); aws credentials from the ESO-owned
`cloud-credentials` Secret (bucket-scoped key from `secret/velero`, never the
state-bucket admin key).

Cluster-internal; run the `velero` CLI locally against the same kubeconfig:

```sh
velero backup get                                   # list scheduled + manual backups
velero backup describe daily-all-<date> --details   # filesets: grafana-pg present, nfs-nas absent
velero backup logs daily-all-<date>                 # kopia upload log
velero backup create manual-<name> --from-schedule velero-daily-all  # run one now
velero restore create <name> --from-backup <backup> \
  --namespace-mapping <src-ns>:<scratch-ns>         # restore into a scratch namespace only
velero backup delete <backup>                       # prune early if needed
```

Restores always use `--namespace-mapping` into a scratch namespace, never over the
original; there is no point-in-time recovery (restore returns to the last fileset).
A second copy goes to a bucket-scoped S3 key, never the state-bucket admin pair (its
credentials reach `artifacts/kubeconfig` and `artifacts/talosconfig`). Copies are
crash-consistent and `grafana-pg` rests on its fileset alone; `nfs-nas`/`emptyDir`
stay out via the resource policy; see
[`platform/velero/README.md`](platform/velero/README.md) for caveats and one-off
`backup.velero.io/backup-volumes-excludes` annotations.

### PVE host maintenance

The four PVE hosts are patched every Sunday 04:00 (Europe/Vienna) by
[`ansible/`](ansible/README.md) from the windrunner systemd timer: one host at a
time (workers first, cordon + drain; `proxmox01` last with graceful VM shutdown
only — expect ~2-5 min without the Kubernetes API during its reboot); reboot only
when required; wait for the Talos node and all Longhorn volumes healthy before the
next host; report per-host lines to Grafana Cloud Loki
(`job="proxmox-node-updates"`; failed-run + 8-day dead-man alerts in
`infra/grafana-cloud-config/maintenance_alerts.tf`). Dry run and canary commands:
[`ansible/README.md`](ansible/README.md#commands).

### Windrunner + NAS host maintenance

The windrunner k3s host and NAS LXC are patched every Saturday 04:00
(Europe/Vienna) by `ansible/windrunner-node-updates.yml` from the windrunner
systemd timer: NAS first (restarted via `pct` only when required), then windrunner
— quiesced only when required (graceful drain, clean k3s stop), rebooted and
resumed by the boot-time `windrunner-node-updates-postboot.service` with a health
gate before Talos-folder Alertmanager silences lift on both Grafanas. Reports to
Grafana Cloud Loki (`job="windrunner-node-updates"`); failed-run + 8-day dead-man
rules and the Windrunner Host Maintenance dashboard live in
`infra/grafana-cloud-config/`. Dry run, canary and recovery commands:
[`ansible/README.md`](ansible/README.md). k3s stays owned by
`ansible/windrunner-k3s.yml`.

## Further reading

- [`infra/README.md`](infra/README.md): Terragrunt workflow, SOPS/age, unit ordering, view-only cluster access (`viewer@talos-cluster` kubeconfig)
- [`infra/cluster/README.md`](infra/cluster/README.md): Talos provisioning, Cilium inline manifest, networking, upgrades
- [`infra/addons/README.md`](infra/addons/README.md): ArgoCD bootstrap, adding apps
- [`infra/argocd-config/README.md`](infra/argocd-config/README.md): bootstrap ApplicationSet
- [`AGENTS.md`](AGENTS.md): guidance for AI coding agents working in this repo
