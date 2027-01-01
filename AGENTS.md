# AGENTS.md

Guidance for AI coding agents working in this repository.

## Project overview

GitOps homelab Kubernetes cluster: Talos on Proxmox VE, Terragrunt + OpenTofu (`infra/`), ArgoCD (`platform/` + `apps/`).

Stack: Talos - Kubernetes - Cilium (kube-proxy-free, L2 LB, WireGuard, Hubble) -
Envoy Gateway on Talos and windrunner (public edge; SeaweedFS private to LAN/tailnet) - ArgoCD -
cert-manager (Let's Encrypt DNS-01) - external-dns - OpenBao (kubebao operator,
hashicorp/vault provider) - VictoriaMetrics/Loki/Tempo/Grafana - SOPS/age - Renovate.

## Repository layout

```
infra/              Terragrunt/OpenTofu units: cluster -> viewer-kubeconfig, addons -> argocd-config
                    (grafana-cloud-config is order-independent, runs in parallel)
  env.hcl           ALL unit inputs (versions, nodes, secrets)
  root.hcl          shared remote_state (S3 on SeaweedFS, pbkdf2) + artifact-sync hooks
                    (kubeconfig/talosconfig <-> bucket `artifacts/` prefix)
  secrets.sops.yaml single SOPS-encrypted secrets file (never plaintext)
  openbao-kv.sops.yaml SOPS-encrypted openbao_kv dict (separate: exec-env rejects complex values)
  scripts/          sync-artifacts.sh: bucket <-> /var/tmp/homelab-artifacts (symlinked into cluster/artifacts/)
  cluster/          Talos + Cilium; in-place Talos/Kubernetes upgrades; writes kubeconfig +
                    talosconfig
  viewer-kubeconfig/ view-only client cert + kubeconfig (CSR API, no CA key extraction)
  openbao-config/   everything inside OpenBao (hashicorp/vault provider; roles, policies, tenant
                    mounts, secret values from SOPS)
  addons/           ArgoCD, cert-manager, external-dns, OpenBao namespace + OIDC Secret, ARC namespaces
  grafana-cloud-config/ Grafana Cloud watchdog (grafana/grafana): Talos folder, maintenance
                    dashboards + rules, cluster-heartbeat rule; no cluster dependency
  argocd-config/    ArgoCD bootstrap ApplicationSet (app-of-appsets)
argocd/appsets/     ApplicationSets (apps, pdeu, tenants) + `platform` app-of-apps, applied via
                    the Terraform bootstrap ApplicationSet
argocd/tenants/     tenant list (source of truth for tenants ApplicationSet + openbao-config)
charts/             in-repo Helm charts rendered by ApplicationSets (tenant-access)
platform/           per component: application.yaml applying its Helm chart plus manifests beside
                    it (namespace, ESO store/secret, routes, network policies) — e.g. velero/,
                    openbao/, tailscale-operator/, arc/, observability/, seaweedfs/
  observability/    Grafana CR + datasource ConfigMap (VM-to-Loki correlations), dashboards, LAN
                    HTTPRoute + tailnet Ingress, alert rules, contact point/policy, heartbeat
                    CronJob, plus loki/victoria-metrics/tempo/grafana-operator Applications
apps/               ArgoCD-managed applications (one subdir per app)
docs/               cross-cutting ops docs (network-policies.md)
ansible/            PVE maintenance (proxmox01-04, windrunner timer) + windrunner/NAS maintenance
                    playbooks/systemd units/post-boot resume (Saturday 04:00 timer; k3s owned by
                    windrunner-k3s.yml) + windrunner-k3s.yml (k3s cluster, Atlantis/SeaweedFS
                    bootstrap: k3s install, atlantis-env + seaweedfs-s3-config Secrets, ArgoCD
                    cluster registration)
.github/            CI workflows + scripts (pre-commit, PR preview diff)
.pre-commit-config.yaml  the single lint/format gate
renovate.json       dependency automation
```

## Commands

```sh
pre-commit run --all-files         # run every lint/format gate locally
cd infra && terragrunt validate --all
cd infra && terragrunt plan --all
cd infra && terragrunt apply --all   # CAUTION: mutates the live cluster
cd infra && terragrunt destroy --all # CAUTION: destroys everything
# Infra changes are normally applied by Atlantis from PRs (automerge on):
# atlantis.yaml at the repo root defines the projects/workflow; the server is a
# Helm release in the single-node k3s cluster on the windrunner VM
# (platform/atlantis/, registered in ArgoCD as cluster `windrunner`, public at
# atlantis.icaninto.space through windrunner's Envoy Gateway). Only its credentials (the atlantis-env Secret) and
# the cluster install (ansible/windrunner-k3s.yml) live outside that manifest.
# Apply consumes the plan written by plan (-out $PLANFILE), so a failed or
# stale plan blocks apply: comment `atlantis plan` again before `atlantis apply`.
# Atlantis plans and applies the *branch*, so a branch that predates another
# merge to the same unit re-applies the old values and silently reverts it —
# hence `execution_order_group`, and hence: every project carries `undiverged`,
# which refuses an apply whose plan predates another merge to main (a stale
# apply of #228 reverted #227's argo-cd sizing; branch protection's up-to-date
# rule cannot catch it because Atlantis applies before it merges). A bounced
# apply self-heals: Renovate rebases infra PRs on every merge (push trigger)
# and autoplan re-runs.
# Plans and applies are ordered by each project's `execution_order_group`
# (mirroring the Terragrunt DAG: cluster -> viewer-kubeconfig/addons ->
# argocd-config), with abort_on_execution_order_fail; a new unit needs a group.
# Never add `depends_on`: with groups it blocks the first global apply
# (runatlantis/atlantis#5791).
# Every project pins `terraform_distribution: opentofu` + `terraform_version`:
# without a distribution Atlantis looks for Terraform, re-resolves the newest
# release its `required_version` allows on every plan, and fails when its
# downloader rejects HashiCorp's content type.
# Terragrunt, sops, kubectl and tofu come from the chart's initConfig in
# platform/atlantis/application.yaml, so their pins must match tg_version in the
# CI workflows and the windrunner setup script.
sops infra/secrets.sops.yaml         # edit secrets (re-encrypts on save)
# k3s management cluster + Atlantis/SeaweedFS bootstrap (idempotent; also refreshes the
# atlantis-env and seaweedfs-s3-config Secrets):
sops exec-env infra/secrets.sops.yaml \
  'ansible-playbook -i ansible/inventory.json ansible/windrunner-k3s.yml --check --diff'
# PVE host maintenance (dry run; canary = add --limit proxmox02, needs explicit go-ahead):
sops exec-env infra/secrets.sops.yaml \
  'ansible-playbook -i ansible/inventory.json ansible/proxmox-node-updates.yml --check --diff'
# windrunner + NAS host maintenance (dry run; canary = add --limit nas, needs explicit go-ahead):
sops exec-env infra/secrets.sops.yaml \
  'ansible-playbook -i ansible/inventory.json ansible/windrunner-node-updates.yml --check --diff'
```

Agent environment: OMP sessions run directly on the host (no sandbox). Tools and the
SOPS age key are the host's; if a tool is missing from PATH, ask the user.

## Validation & pre-commit

Every change must pass `.pre-commit-config.yaml`; CI runs it on push/PR on the
self-hosted `homelab-runner` (`.github/workflows/pre-commit.yaml`, pinned tools from
the pod-local cache hydrated from the shared seed volume — see `README.md`). PRs are
diff-scoped (`--from-ref`/`--to-ref`); pushes to `main` and hook-config PRs run
`--all-files`. Jobs run concurrent (per-pod emptyDir caches; only the warm workflow
writes the seed, atomically, wiping pod-local trees first). Notable hooks:

- `terragrunt_fmt` + `terraform_tflint` (`infra/cluster/.tflint.hcl`) for `infra/`;
  local `terragrunt-validate` (`.github/scripts/terragrunt-validate.sh`) runs
  `terragrunt validate --all`, skipping without the SOPS age key (e.g. CI)
- `yamllint` (`.yamllint.yaml`; ignores `secrets.sops.yaml`, 160-char lines);
  `kubeconform` on `platform/`, `apps/`, `argocd/` YAML; `ansible-lint` on `ansible/`
  (`ansible/.ansible-lint`)
- no chart-render hook: the PR preview is the render gate (`preview` required check,
  Argo CD's own renderer). Duplicate mapping keys are `yamllint`'s `key-duplicates`,
  blind to `helm.values` block scalars (the one gap; `valuesObject` would close it).
  No hook checks resource declarations either: review applies the sizing convention,
  and the memory-rightsize sandbox proposes corrections from measured usage.
- local `tenant-config-check` (`.github/scripts/check-tenants.py`): validates `argocd/tenants/tenants.json` (explicit tailnet `identity`, optional GitHub `user`; charset, duplicates, `@github` login match) and renders `charts/tenant-access`, asserting RBAC bindings/ServiceAccount/SecretStore and matching subjects (skips without helm/PyYAML). OpenBao side (mounts, policies, SSO roles) reads the same file via `infra/openbao-config`.
- `detect-secrets` (baseline `.secrets.baseline`); never add plaintext secrets. The
  baseline has **no result entries**: false positives are filtered
  (`infra/secrets.sops.yaml`/`.sops.yaml` by file, encryption via `sops-encrypted`;
  lines with `passwordKey:`/`secretKeyRef`/`argocdServerAdminPassword` by line),
  because result entries get auto-rewritten on partial commits. New false positive →
  extend `--exclude-lines`/`--exclude-files` in `filters_used` (regenerate via
  `detect-secrets scan --exclude-files '<regex>' --exclude-lines '<regex>'`);
  `apiKeySecret:`/`tokenSecret:` are excluded because a `helm.values` block scalar
  reaches the detector as one string.
- `renovate-config-validator` for `renovate.json`; `ruff-check`
  (astral-sh/ruff-pre-commit) for Python; local `sops-encrypted` (`*.sops.yaml` must
  be encrypted)

## Renovate

`renovate.json` is the single source of truth for dependency scanning.

- `infra/env.hcl` version pins → regex custom managers (`talos_version`, `kubernetes_version`, `cilium_chart_version`, `gateway_api_crds_version`). **Every version field in `env.hcl` MUST have a matching `customManagers` entry.**
- Terraform `helm_release` (ArgoCD, `infra/addons/main.tf`) → `terraform` manager (helm datasource); it also auto-discovers the `grafana/grafana` provider in `infra/grafana-cloud-config/versions.tf`, so `.tf` provider pins need no `customManagers`.
- `RENOVATE_VERSION` in `.github/workflows/renovate.yaml` → regex custom manager (`docker` on ghcr.io/renovatebot/renovate), grouped with the `renovatebot/pre-commit-hooks` rev into one `renovate` branch: never bump one alone. The workflow *is* Renovate (`ubuntu-latest`, GitHub App token via var `RENOVATE_CLIENT_ID` / secret `RENOVATE_APP_PRIVATE_KEY`; triggers and merge path in [`README.md`](README.md#self-hosted-renovate)); its edit-trigger `if` must not cover `workflow_run` (merges branches waiting on CI) or `push` (rebases PRs a merge leaves behind). Group rule: `minimumReleaseAge: null`, automerge without `needs-review`/analysis incl. majors, `prHourlyLimit: 0`, `prConcurrentLimit: 20`.
- ArgoCD manifests under `platform/`, `apps/`, `argocd/` → `argocd` manager (helm datasource; OCI charts resolve via `docker` on quay.io/ghcr.io; git-sourced charts resolve `targetRevision` via `git-tags`, then a timestamped override). `tenants` uses an in-repo chart by `path`, and `charts/*` have no upstream version — neither needs a manager.
- Agent Sandbox controller image tag → regex manager on `platform/agent-sandbox/application.yaml` (`docker` on `registry.k8s.io`), grouped with its chart `targetRevision` by `matchFileNames: platform/**` — never bump one. Both pins are overridden to `github-releases` on `kubernetes-sigs/agent-sandbox` by one `matchFileNames: platform/agent-sandbox/application.yaml` rule (`overrideDatasource`/`overridePackageName`; no `overrideDepName` — branch auto-replace re-extracts raw depNames, so an overridden one fails the update). The extracted pins (`git-tags`, non-Docker-Hub `docker`) carry no timestamp, so `timestamp-optional` exempts them from the 3-day gate; `github-releases` supplies `published_at` and tag images are promoted before release — never give either pin a timestamp-less datasource.
- Alert sandboxes: `@earendil-works/pi-coding-agent` in `platform/alert-triage/{agent-config,memory-rightsize-agent-config,breaking-change-agent-config}.yaml` (regex, `npm` — model catalogs/CLI flags follow it) and `KUBECTL_VERSION` in `platform/alert-triage/{sandbox-template,memory-rightsize-sandbox-template}.yaml` (regex, `github-tags`, `value: vX.Y.Z`). All three sandboxes share one pi version (one manager covers the three agent-configs); the kubectl pin must match `kubernetes_version` in `env.hcl`, same as `Azure/setup-kubectl` in the PR-preview/gate workflows.
- Review policy is Renovate's own: `automerge: false` for `minor`+`major` plus `addLabels: [needs-review]` (after the age rule; a later `packageRule` wins over its `automerge: true`); the Renovate self-update group is excluded and automerges without analysis, majors included. Held PRs run `.github/workflows/breaking-change-analysis.yaml` on `labeled` and `synchronize` while `needs-review` is present, skipping `renovate/renovate`; cancellation/claim rules in [`README.md`](README.md#dependency-automerge). The sandbox has no GitHub token or cluster identity (`arc-runner` SA can manage claims and read pod logs in `alert-triage`). `continue-on-error` is deliberate: `renovate.yaml` merges on the `workflow_run` conclusion. `renovate-atlantis-apply.py` refuses `needs-review` PRs — one human `atlantis apply` applies and merges.
- hubble-observer is pinned twice: chart `targetRevision` (OCI, `docker`) and the `oci.reference` of its dashboard CR in `platform/observability/dashboards/flows-dashboard.yaml` (regex, `docker` on ghcr.io; JSON pulled from the chart artifact) — grouped into one branch by the `platform/**` rule, never bump one.
- `platform/observability/grafana-github-datasource.yaml` pins the `grafana-github-datasource` plugin (installed via `GF_INSTALL_PLUGINS`; `github-releases` custom manager tracks `grafana/github-datasource` tags = plugin versions). Per-run runner-dashboard links break if the plugin bumps without the dashboard JSON's `queryType`/`options` shape.
- The Cilium chart is pinned twice (`cilium_chart_version` in `infra/env.hcl`, `hubble-ui`'s `targetRevision`); `matchDatasources: helm` + `matchPackageNames: cilium` groups both into one `cilium chart` branch — never bump one.
- Release notes need a `sourceUrl` (lookup reads `sourceUrl` + versions). Explicit `packageRules.sourceUrl` for `csi-driver-nfs` and the spegel OCI chart (verified against upstream tags); not for `ghcr.io/onzack/helm-charts/hubble-observer` (no releases) or tailscale (release body links tailscale.com/changelog) — unverifiable, analysis agent covers them. SeaweedFS tags are `4.51` vs chart `4.51.0` and notes match by exact tag, so `sourceUrl` yields none: use `github-releases` on `SeaweedFS/seaweedfs`, `versioning: loose` (semver rejects two-segment tags; loose compares `4.49.0 → 4.51`), `registryUrls: [https://github.com]` (argocd inherits the chart-index URL, 405ing the GraphQL POST as a misleading `no-result`). Keep `targetRevision: "4.49.0"` quoted in `platform/seaweedfs/application.yaml`: a bare `4.51` is a YAML float, fails the argocd schema, re-extracts null (`Error updating branch: update failure`). Accept the one-time rewrite to `4.51` (semver-equivalent; published within a day); loose treats `4.51.0`/`4.51` as different. OCI charts (`oci://`) resolve via `docker`, not `helm`: `matchDatasources: [helm]` unmatches them — match the unique package name.
- Raw manifests (`metrics-server`, `kubelet-serving-cert-approver`) → `kubernetes` manager (image + API versions); it regexes raw `image:` lines, so the ARC runner image inside `application-scale-set.yaml`'s `helm.values` block scalar must stay inline (`image: repo:tag`) — an `image:` + nested `tag:` drops silently (hence the agent-sandbox custom manager).
- `ansible/requirements.yml` collection pins → built-in `ansible-galaxy` (`galaxy-collection` on galaxy.ansible.com); the `galaxy` (roles) datasource cannot resolve collections and fails lookup.
- `.github/workflows/pre-commit.yaml` + `warm-tool-cache.yaml` CLI pins (terragrunt `tg_version`, tofu `tofu_version`, tflint `tflint_version`; kubeconform/pyyaml are pre-commit-only) → regex custom managers with `managerFilePatterns` covering both; `.pre-commit-config.yaml` → `pre-commit` manager. `actions/setup-python`'s `python-version` needs NO custom manager — `github-actions` tracks it in every workflow.
- `atlantis.yaml` per-project `terraform_version` and `platform/atlantis/application.yaml`'s `defaultTFVersion` + initConfig `TOFU_VERSION` share the workflows' `tofu_version` manager; the initConfig one is the tofu terragrunt runs on (chart 7 images ship none) — never bump one alone.
- `platform/atlantis/application.yaml`'s `initConfig` download pins (terragrunt, sops, kubectl, tofu) → regex managers (`github-tags` terragrunt/kubectl, `github-releases` sops, the OpenTofu manager for tofu) reading versions from URL or `TOFU_VERSION`; `matchDepNames` rules group each with siblings in CI workflows and `ansible/windrunner-setup.sh`.
- `ansible/windrunner-k3s.yml` `k3s_version` → regex (`github-releases` on `k3s-io/k3s`), grouped with the Kubernetes pins. A `+k3sN` rebuild of the same Kubernetes version needs a manual edit (semver ignores build metadata).
- `platform/openbao/openbaocluster.yaml` `spec.version` → regex (`github-releases` on `openbao/openbao`, v-prefix extracted; carries `published_at`, so age-gated). Operator OCI chart (`platform/openbao-operator`) → `argocd`; `hashicorp/vault` in `infra/openbao-config/versions.tf` → `terraform`.
- `.github/workflows/breaking-change-analysis.yaml` + `warm-tool-cache.yaml`: kubectl pin (`Azure/setup-kubectl`, must match `kubernetes_version` in `env.hcl`) → regex; helm pin (`Azure/setup-helm`) covers `pre-commit.yaml` + `warm-tool-cache.yaml`. Neither runs in `pr-preview.yaml` (`argocd-diff-preview` embeds Helm, needs no kubectl). The ephemeral cluster's Argo CD chart is `ARGOCD_CHART_VERSION` in `pr-preview.yaml` (helm, `argoproj.github.io/argo-helm`) and must match the `argo-cd` chart pin in `infra/addons`.
- Runner CLI pins (argocd-diff-preview, gh, kind — the CLIs without setup actions in `pr-preview.yaml`'s `*_VERSION` job env) → regex custom managers (`github-releases`); installed per-run from those pins (one value per bump), not in `RUNNER_TOOL_CACHE` (`/opt/tool-cache/local/runner`, hydrated from the seed volume; see `README.md`).
- `minimumReleaseAge: 3 days` carries `minimumReleaseAgeBehaviour: timestamp-optional`. Only Docker Hub images and `github-tags`/`github-releases` report timestamps (`git-tags`/non-Docker-Hub `docker` do not): without the behaviour, such upgrades (e.g. the `platform` group with the ARC runner image or ghcr.io OCI charts) sit in "Pending Status Checks" forever (groups wait for the newest member). Every rule setting `minimumReleaseAge` needs it; check `releaseTimestampSupport` when adding a datasource. Flip side: `timestamp-optional` never age-gates timestamp-less releases — a pin that must be gated needs a timestamped datasource (the agent-sandbox override).

**PR preview** (`.github/workflows/pr-preview.yaml`): GitHub-hosted runner, ephemeral kind cluster, one `output/diff.md` comment — full detail in [`README.md`](README.md#pr-preview). Agent-relevant bits: `arc-runner` SA holds no RBAC (`platform/arc/service-account.yaml`; breaking-change claim grant in `platform/alert-triage/rbac.yaml`), `homelab-runner` keeps only cluster-touching jobs; the runner PAT is `arc-runner-auth` (`arc-runners`), ESO-synced from OpenBao `secret/arc-runner-auth` (the addons unit only creates the namespace).

**Runtime validation** — none in the PR gate: the diff render (`preview`, required) and pre-commit (kubeconform) cover manifests. Nothing rejects missing requests/limits at admission: a missed `resources` block lands at BestEffort QoS until review or the memory-rightsize agent fixes it. Runtime issues (crashloops, bad images, webhook rejections) surface post-merge via ArgoCD sync + Grafana; rollback is a git revert.

When adding or removing a component: a new version pin in `env.hcl` (or a new `*.hcl`/workflow) needs the matching custom manager (delete on removal); new manifests under `platform/`, `apps/`, `argocd/` are auto-discovered (no config change); removing an Application/manifest needs only the manifest removed.

Verify with `pre-commit run renovate-config-validator --all-files` (pinned version) and check the next self-hosted run's Dependency Dashboard for extraction errors. `managerFilePatterns` is Renovate 44.x (was `fileMatch`); a stale `npx` cache runs old renovate and reports false errors. Local dry-runs need Node matching renovate's engine (44.x: `^24.11.0`; use the pre-commit `node_env-lts` node if newer) and a token via `RENOVATE_HOST_RULES` (`platform=local` does not inject `RENOVATE_TOKEN`).

## Conventions

- **Terragrunt**: inputs and derived values live in `infra/env.hcl` (`locals.cluster`/`viewer_kubeconfig`/`addons`/`grafana_cloud`/`argocd_config`); a unit's `terragrunt.hcl` only wires `inputs = local.env.locals.<unit>`. `apply --all` runs `cluster`, then `viewer-kubeconfig`/`addons`, then `argocd-config`; `destroy --all` reverses. Providers resolve the cluster connection from `cluster/artifacts/kubeconfig` via `env.hcl` (no `KUBECONFIG` export). Nodes exist once in `ansible/inventory.json` (JSON inventory, `-i`); `env.hcl` derives `locals.nodes` from its `pve` host vars (`talos_role`/`talos_node`/`pve_node`/`pve_vmid` + VM attributes). Credentials (`kubeconfig`, `talosconfig`, `viewer-kubeconfig`) and inline manifests (`cilium-manifest.yaml`, `gateway-api-crds-manifest.yaml`) live in `credentials_dir` (`/var/tmp/homelab-artifacts` — state stores absolute filenames; a checkout path would plan creates in every workspace), symlinked in `cluster/artifacts/`, synced with bucket `artifacts/` via `before_hook`/`after_hook` in `root.hcl` (`scripts/sync-artifacts.sh`: download before plan/apply, upload after; missing object plans create and apply re-uploads; silent hooks keep contents out of Atlantis logs). Atlantis mounts it as the `atlantis-credentials` PVC (`platform/atlantis/application.yaml`, `extraManifests`/`extraVolumes`/`extraVolumeMounts`), preventing pod-roll creates. `grafana-cloud-config` is the exception: grafana/grafana provider (stack service-account token from SOPS), no `dependencies {}`, parallel.
- **Secrets**: scalars in `infra/secrets.sops.yaml`; the nested `openbao_kv` dict in `infra/openbao-kv.sops.yaml` (recipients in `.sops.yaml`; `sops exec-env` rejects complex values, so a nested key in the main file would break every wrapped playbook). Edit only via `sops`; the age key is NOT in the repo.
- **ArgoCD**: `platform/` = cluster-scoped/admin, `apps/` = regular applications. `argocd/appsets/` (the `platform` Application + `apps`/`pdeu`/`tenants` ApplicationSets) is applied by the Terraform bootstrap ApplicationSet (`infra/argocd-config/`, one Application per dir: `appset-{{path.basename}}`), syncing from `main` with `automated` sync (prune + selfHeal) — pushing to `main` deploys. `platform` is an app-of-apps (`directory.include: "*/application*.yaml"`), each component Application owning its chart release plus its folder's manifests. Server-side apply is set where objects exceed the 256KB `last-applied-configuration` cap (`prometheus-operator-crds`, `cloudnative-pg`, the ARC charts and `grafana-operator` CRDs; `observability` for the 468 KB Node Exporter Full ConfigMap). Adding `apps/<name>/` needs no registration. A platform component is one folder with one `application.yaml` carrying both sources — the Helm chart (inline `values`) and `path: platform/<component>` with `directory.exclude: "application*.yaml"` — so release and companion manifests (DB, RBAC, ESO, routes, netpols) sync, heal and roll back as one app. No `resources-finalizer.argocd.argoproj.io`: deleting a folder prunes the Application but leaves resources running — remove them by hand. Every `platform/` Application manifest must be `application*.yaml` (folder sources exclude that glob; a differently named sibling would be applied twice, visible in the PR preview diff). One Application has one destination namespace, so multi-namespace folders split: `arc` (`gha-runner-scale-set-controller`, `gha-runner-scale-set` + runner manifests), `observability` (`grafana-operator`, `loki`, `victoria-metrics`, `tempo` + `observability` for Grafana CRs, dashboards, alerting, PG cluster). A new ApplicationSet = a new dir under `argocd/appsets/` (no Terraform change). `platform/atlantis/` and `platform/seaweedfs/` target k3s by name (`destination.name: windrunner`, `CreateNamespace=true`); neither holds companion manifests (a namespace/Secret there would land in the Talos cluster) — `ansible/windrunner-k3s.yml` registers that cluster and stages `atlantis-env`/`seaweedfs-s3-config`; those Secrets have no GitOps path. Tenants are data-driven: `argocd/tenants/tenants.json` feeds the `tenants` ApplicationSet (one `charts/tenant-access` render per tenant: RBAC, ESO ServiceAccount, namespaced OpenBao store) and `openbao-config` (tenant mount, policies, k8s/OIDC roles); `tenant-config-check` validates both. OpenBao lifecycle is the kubebao operator (`platform/openbao-operator/`, `platform/openbao/` `OpenBaoCluster`, self-init revoking the root token); inside is `infra/openbao-config` (hashicorp/vault, AppRole from SOPS). Local Grafana is GitOps in `platform/observability/` (CRs, CloudNativePG cluster, datasource ConfigMap for VM-to-Loki correlations, `dashboards/`); no Terragrunt unit talks to it — `grafana-cloud-config` keeps only the Cloud watchdog.
- **Storage homes**: NAS (`192.168.0.22:/nas`, `nfs-nas` from `csi-driver-nfs`) backs the observability TSDBs and Tempo traces; Longhorn keeps cluster state (Grafana CloudNativePG, ARC tool cache) on dedicated 100 GiB worker disks with 150% scheduled-size overprovisioning (`platform/longhorn/nodes.yaml`, `application.yaml`) — never grow it for a TSDB. `nfs-nas` uses `reclaimPolicy: Retain` (a PVC prune must not delete 90 days of data) and `mountPermissions: "0777"` (the driver creates the subdir as a squashed user; Loki writes as uid 10001). SeaweedFS volume data sits on a windrunner `local-path` PVC (`seaweedfs-all-in-one-data`, 100 Gi, no expansion) — the S3 store Velero writes to.
- **Observability split**: cluster metrics/logs go only to in-cluster VictoriaMetrics/Loki (`observability`, on `nfs-nas`), traces to Tempo; Alloy writes to both, with only two `metricsTuning` trims (kube-state-metrics NetworkPolicy include, host-metrics allowlist union). Grafana Cloud is the out-of-cluster watchdog: maintenance rules, the `cluster-heartbeat` dead-man rule (fed by `platform/observability/heartbeat-cronjob.yaml` → Cloud Loki) and Discord (`GrafanaBot` contact point + policy); no cluster metrics/logs. Adaptive Metrics was retired with the free tier — no `grafana-adaptive-metrics` provider.
- **Versions**: pins live in `infra/env.hcl` (`talos_version`, `kubernetes_version`, `cilium_chart_version`, `gateway_api_crds_version`), `infra/*/versions.tf`, `.github/workflows/pre-commit.yaml` + `warm-tool-cache.yaml`, `.pre-commit-config.yaml`, `ansible/requirements.yml`, `ansible/windrunner-k3s.yml`, `platform/atlantis/application.yaml`, ArgoCD `Application` chart `targetRevision`s, and `.github/workflows/pr-preview.yaml` job env (Argo CD chart, argocd-diff-preview, gh, kind). Renovate drives bumps — don't bump manually without reason; when adding/removing a pinned dependency, update `renovate.json` per the [Renovate section](#renovate).
- **Resource sizing**: derive requests/limits from the longest retained Grafana window: memory request = p95 rounded up to 64Mi (32Mi floor), memory limit = max(1.5x request, 1.25x observed peak), CPU request = p95 rounded up to 10m, no CPU limits. Record the window in the values comment; re-derive from alerting history rather than hand-tuning. Exceptions are one-shot escalations with a re-measure date: ArgoCD application-controller 3Gi (escalated 2026-10-25 after 2Gi OOMKilled during a 44-app fleet sync) is outstanding until 2026-11-08; application-controller 1Gi/2Gi and applicationset-controller 128Mi/256Mi were retired 2026-10-22; the remaining observability initial estimates (VictoriaMetrics, Loki, csi-driver-nfs) are dated 2026-09-16 and not yet re-derived; Tempo's is dated 2027-01-01.
- **Style**: Conventional Commits (`type(scope): subject`, imperative, lowercase; `conventional-commit` skill); Clean Code (`clean-code` skill) — comments terse, why-not-what.
- **Documentation**: keep root `README.md` (stack overview, bootstrap/day-2 workflows) current — reflect added/removed components, bootstrap-order and exposure changes. Detailed ops docs stay in `infra/*/README.md`.

## Rules & guardrails

- **Never** push to `main`, force-push, or rewrite history. All changes go via branch
  + PR: a dedicated git worktree under `.worktrees/` (or `pr_checkout`), commit, push
  the branch, open a PR to `main` — no direct commits, no asking first. Auth: gh CLI
  credential helper (`gh auth git-credential`, HTTPS, no SSH).
- **Never** run `terragrunt apply` / `destroy` / `import` against the live cluster
  unless explicitly asked; they are destructive. A PR touching `infra/` (or `env.hcl`)
  lets Atlantis auto-apply and auto-merge — a branch + PR is an apply trigger.
- **Never** commit unencrypted secrets, private keys, or Terraform state.
  `.terraform/`, `.terragrunt-cache/`, `*.tfstate*`, `artifacts/` are gitignored —
  don't force-add.
- **Never** edit `infra/secrets.sops.yaml` as plaintext or decrypt it into a
  committed file; re-encrypt with `sops -e -i` (CI rejects unencrypted `*.sops.yaml`).
- **Never** delete or regenerate machine secrets (`talos_machine_secrets`); local
  state and `artifacts/talosconfig` carry cluster identity — losing them breaks
  re-adoption.
- Don't touch `artifacts/` outputs (kubeconfig/talosconfig/viewer-kubeconfig), and
  don't modify local tooling (host-side helpers) unless asked. `.terragrunt-cache/` is
  transient.

## Further reading

- `README.md` (repo root): stack overview, getting started, day-2 workflows; the other operational docs are listed in its Further reading
- `infra/cluster/README.md`: Talos provisioning, Cilium inline manifest, upgrades, pitfalls
- Session continuity: work may span worktrees under `.worktrees/` (gitignored) and
  sessions — check `git status`/`git branch` and ask where a task left off.
