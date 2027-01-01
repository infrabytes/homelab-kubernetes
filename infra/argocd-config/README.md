# argocd-config: ArgoCD bootstrap (ApplicationSets)

Separate Terragrunt unit that configures ArgoCD after `addons` installs it, so the argocd provider connects only once the ArgoCD server exists. `terragrunt apply --all` runs `cluster → addons → argocd-config`.

## What it manages

- A single bootstrap `ApplicationSet` (`bootstrap`) via the **ArgoCD Terraform provider** (`argoproj-labs/argocd`, `argocd_application_set`): its git directory generator matches `argocd/appsets/*` and generates one Application per subdir (`appset-{{path.basename}}`) applying the committed ApplicationSet YAML (app-of-appsets).
- The `platform` Application (cluster admin-level resources) and `apps` ApplicationSet (one Application per folder under `apps/`) are plain GitOps manifests under `argocd/appsets/`, reviewable/diffable (e.g. Argo CD diff preview) instead of Terraform-defined; changing one is a normal PR.
- ArgoCD reads GitOps content only from `gitops_repo_url` in `env.hcl`.

`argocd/appsets/pdeu/` also carries the `pdeu` AppProject and `pdeu` Namespace, applied by the generated `appset-pdeu` Application.

The `apps` ApplicationSet matches `apps/*`: one Application per folder, recursively synced; new `apps/<name>/` folders need no registration.

The `platform` Application is an app-of-apps: `directory.include: "*/application*.yaml"` limits it to per-component Application manifests. Each has the Helm chart as first source and the component folder as second (`path: platform/<name>`, `directory.exclude: "application*.yaml"`), so release and companion manifests (namespace, ESO resources, routes, network policies) form one app named after the component (`platform/cert-manager/application.yaml` → `cert-manager`); new `platform/<name>/application.yaml` needs no registration.

The argocd provider reaches the in-cluster server (ClusterIP) via port-forwarding with the kubeconfig the `cluster` unit writes (`../cluster/artifacts/kubeconfig` via `env.hcl`), authenticating with the `tf-bot` token (`argocd_tf_token`, generated via `argocd account generate-token --account tf-bot`). Unset (fresh bootstrap, before it lands in SOPS): falls back to the plaintext `admin` password (`argocd_admin_password`), whose bcrypt `addons` sets on the chart; once set, `addons` disables the local admin account (SSO-only). ArgoCD serves plain HTTP (`server.insecure`), so the provider uses `plain_text = true`.

## Usage

```sh
cd infra
terragrunt apply --all     # cluster -> addons -> this unit
# or this unit alone:  cd infra/argocd-config && terragrunt apply
```

Inputs come from `../env.hcl`; no `KUBECONFIG` export needed.

## Verify

```sh
kubectl -n argocd get applicationset,application
```

## First-party app repo (foodie)

The foodie recipe agent deploys from its **private** repo: URL + PAT in SOPS (`foodie_repo_url`, `foodie_pat`), `foodie` AppProject (namespace `foodie`, namespaced resources only, Role/RoleBinding blacklisted), repo credential, `foodie` ApplicationSet (one Application per `deploy/*` chart, automated sync into `foodie`). The chart renders no Namespace (`namespace.create=false`; `CreateNamespace` owns it) and materializes secrets via ESO from the `openbao-foodie` ClusterSecretStore (`platform/external-secrets`; role `eso-foodie` and `secret/foodie` record from `infra/openbao-config`, values `openbao_kv.foodie` in `infra/openbao-kv.sops.yaml`). `foodie_pat` is a fine-grained bbayrakt token limited to the foodie repo (Contents:read); the GHCR pull credential (Packages:read) is separate in `openbao_kv.foodie.ghcr_dockerconfigjson`.

## Windrunner application repo

Migrated Compose workloads deploy from private `bbayrakt/homelab-apps`: URL + PAT in SOPS (`windrunner_apps_repo_url`, `windrunner_apps_pat`), a `windrunner-apps` AppProject (destination server `https://192.168.0.23:6443`, any namespace, namespaced resources only, Role/RoleBinding blacklisted, Namespace allowed for `CreateNamespace`), repo credential, and `windrunner-apps` ApplicationSet (git directory generator over `apps/*`, one Application per namespace directory, destination namespace from the directory name, automated sync into the registered `windrunner` k3s cluster). The private repo holds only migrated application manifests; PVs, controllers, ClusterSecretStores and cluster-scoped resources stay here. `windrunner_apps_pat` is a fine-grained bbayrakt token with Contents:read there. ArgoCD tracks the repo's `deploy` branch, not `main`: its `validate` workflow checks YAML/kubeconform on push to `main` and only on success advances `deploy`, so invalid main commits never reach ArgoCD without branch protection (unavailable on GitHub Free private repos).
