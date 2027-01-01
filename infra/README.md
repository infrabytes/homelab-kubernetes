# Infra (Terragrunt)

Terragrunt drives the Terraform/OpenTofu units here. `apply --all` order: `cluster`, then `viewer-kubeconfig` + `addons` in parallel, then `argocd-config`; `grafana-cloud-config` runs in parallel (no cluster dependency). `destroy --all` reverses.

| Unit                   | Purpose                                                                  |
|------------------------|--------------------------------------------------------------------------|
| `cluster`              | Talos cluster + Cilium (kube-proxy-free, L2 LB, Gateway API CRDs)        |
| `viewer-kubeconfig`    | View-only `viewer@talos-cluster` client cert (CSR API) + kubeconfig      |
| `addons`               | Installs ArgoCD, Cert Manager and ExternalDNS to bootstrap ArgoCD        |
| `grafana-cloud-config` | Grafana Cloud **watchdog** (Talos folder, PVE-maintenance dashboard + rules, cluster-heartbeat rule) via grafana/grafana; no cluster dependency |
| `argocd-config`        | ArgoCD ApplicationSets + private windrunner-apps repo/project; runs after ArgoCD exists |

`argocd-config` holds the ApplicationSets (not `addons`) so a from-scratch apply never uses the argocd provider before ArgoCD exists.

```sh
terragrunt apply --all --provider-cache  # or: plan, validate, destroy
```

## Tooling

[Terragrunt](https://terragrunt.com/), [OpenTofu](https://opentofu.org/) (or [Terraform](https://developer.hashicorp.com/terraform)), [SOPS](https://getsops.io/) + [age](https://github.com/FiloSottile/age) for secrets.

## Layout

```
infra/
  root.hcl            # shared remote_state (S3 via SeaweedFS, pbkdf2-encrypted) + artifact-sync hooks
  env.hcl             # ALL unit inputs + shared values (secrets decrypt, kubeconfig)
  secrets.sops.yaml   # SOPS-encrypted secrets (all units, scalars only — see openbao-kv.sops.yaml)
  openbao-kv.sops.yaml # SOPS-encrypted openbao_kv dict (excluded from exec-env wrapping)
  scripts/            # sync-artifacts.sh: bucket <-> /var/tmp/homelab-artifacts (symlinked from artifacts/)
  cluster/            # unit: cluster terraform root (main.tf, ... modules/)
    terragrunt.hcl    # logic only: inputs = local.env.locals.cluster
  viewer-kubeconfig/  # unit: viewer client cert + kubeconfig (CSR API)
    terragrunt.hcl    # logic only: inputs = local.env.locals.viewer_kubeconfig
  addons/             # unit: ArgoCD install + prerequisite namespaces/secrets
    terragrunt.hcl    # logic only: inputs = local.env.locals.addons
  argocd-config/      # unit: ArgoCD ApplicationSets (argocd provider)
    terragrunt.hcl    # logic only: inputs = local.env.locals.argocd_config
  grafana-cloud-config/ # unit: Grafana Cloud watchdog (grafana/grafana provider)
    terragrunt.hcl    # logic only: inputs = local.env.locals.grafana_cloud
  openbao-config/     # unit: everything inside OpenBao (hashicorp/vault provider)
    terragrunt.hcl    # logic only: inputs = local.env.locals.openbao_config
```

## Secrets (SOPS + AGE)

Scalars live in `infra/secrets.sops.yaml`; `.sops.yaml` at the repo root holds recipients/creation rules. The nested `openbao_kv` dict lives in `infra/openbao-kv.sops.yaml` because `sops exec-env` (used by ansible playbooks) rejects complex values, so one nested key breaks every wrapped playbook. The private AGE key is not in git; it lives at `~/.config/sops/age/keys.txt` (override `SOPS_AGE_KEY_FILE`).

```sh
cd infra
sops secrets.sops.yaml           # open in $EDITOR, re-encrypts on save
sops --decrypt secrets.sops.yaml
```

`infra/env.hcl` resolves all inputs and decrypts secrets; each unit's `terragrunt.hcl` reads it via `read_terragrunt_config(...)`.

## Artifact sync

`artifacts/` is gitignored (fresh checkouts lack the files), and state records each `local_sensitive_file`'s absolute `filename`, so per-machine/per-workspace paths plan creates elsewhere. `root.hcl` hooks run `scripts/sync-artifacts.sh`:

- **Canonical home**: `kubeconfig`, `talosconfig`, `viewer-kubeconfig`, `cilium-manifest.yaml`, `gateway-api-crds-manifest.yaml` live in `credentials_dir` (`/var/tmp/homelab-artifacts`, defined in `env.hcl`, mirrored in the script, asserted equal by the test), identical everywhere. Files are `0600` in a `0700` dir owned by the Terragrunt user. `artifacts/` holds script-managed symlinks, keeping `kubectl`/`kubeconfig_path` paths unchanged.
- **Bucket sync**: `before_hook` (plan + apply) runs `download` (GETs the five objects from bucket `artifacts/` into the home, recreates symlinks); `after_hook` (apply) runs `upload` (PUTs them back on success). Legacy real files in `artifacts/` are adopted next run.

Atlantis mounts a `1Gi` `local-path` PVC (`atlantis-credentials`) at `/var/tmp/homelab-artifacts` (`platform/atlantis/application.yaml`), so pod rolls don't empty it; the bucket leg heals a fresh PVC or pruned `/var/tmp`.

A missing bucket object is a cache miss: download exits 0, plan shows create, apply regenerates and after_hook re-uploads. Credentials come from `secrets.sops.yaml` via `sops` to `curl` through a stdin config (never argv); success is silent so contents can't surface in Atlantis output. Files sit plaintext in the bucket (same trust boundary as remote state). The cilium/gateway-api manifests sync too, or fresh checkouts plan creates every run. `artifacts/` stays gitignored; no secrets committed.

`.github/scripts/test-artifact-sync.sh` asserts hook wiring, that the script key set matches `local_sensitive_file` filenames and `CREDENTIALS_DIR` matches `env.hcl`, then runs a live PUT/GET + adoption/symlink round-trip under a disposable prefix when the age key is available.

## Typical workflows

```sh
cd infra
terragrunt validate --all   # dry config check
terragrunt plan --all       # plan all units
terragrunt apply --all      # apply all
terragrunt destroy --all    # tear down all
```

No `KUBECONFIG` export needed: the `addons`/`viewer-kubeconfig`/`argocd-config` providers read `cluster/artifacts/kubeconfig` via `env.hcl`'s `kubeconfig_path`.

Single unit:

```sh
cd infra/cluster        && terragrunt apply
cd infra/viewer-kubeconfig && terragrunt apply
cd infra/addons         && terragrunt apply
cd infra/argocd-config  && terragrunt apply
cd infra/grafana-cloud-config && terragrunt apply
```

## View-only cluster access (viewer-kubeconfig)

`viewer@talos-cluster` has read-only access:

- **Grants** (`../platform/cluster-viewer/rbac.yaml`, ArgoCD-managed): built-in `view` ClusterRole rules (`get`/`list`/`watch` on standard workload resources, including chart view rules like cert-manager's) via the `rbac.authorization.k8s.io/aggregate-to-view` label; aggregation is live, so future labeled ClusterRoles extend the viewer automatically.
- **Excluded**: Secrets (`get`/`list`/`watch` forbidden; `list` returns full Secret objects with `data` and service-account tokens, and names stay hidden), RBAC resources (roles, role bindings, cluster roles), Nodes, and custom resources without view rules (e.g. Longhorn CRs). ConfigMaps, ServiceAccounts, pod logs and Events are readable via `view`; treat them as non-secret.

The unit mints a CSR-API client cert for CN `viewer@talos-cluster` (signed by kube-controller-manager; the CA key never leaves the control plane) and writes the gitignored kubeconfig to `cluster/artifacts/viewer-kubeconfig` next to the admin kubeconfig:

```sh
cd infra
terragrunt apply --all   # cluster first; the viewer unit needs the cluster unit's new outputs
kubectl --kubeconfig=cluster/artifacts/viewer-kubeconfig get pods -A
kubectl --kubeconfig=cluster/artifacts/viewer-kubeconfig get secrets -A  # Forbidden
kubectl --kubeconfig=cluster/artifacts/viewer-kubeconfig get roles -A    # Forbidden
```

Standalone `terragrunt apply --terragrunt-working-dir viewer-kubeconfig` works only after the cluster unit has been applied once with the new outputs (state must carry `kubernetes_ca_certificate`/`kubernetes_host`, else a precondition error).

The cert is valid ~1 year (kube-controller-manager default); renewal is not automatic and re-apply is a no-op (no CSR expiry rotation). Force a fresh CSR with `terragrunt apply -replace=kubernetes_certificate_signing_request_v1.viewer` (same key, new cert), or destroy and re-apply to rotate the key. On an `AlreadyExists` CSR apply failure, delete it first (`kubectl delete csr cluster-viewer-tls`). It grants nothing until `cluster-viewer` RBAC lands via ArgoCD after merge to main.
