# argocd-config: ArgoCD bootstrap (ApplicationSets)

A separate Terragrunt unit that configures ArgoCD after it is installed
(`addons`). Runs `cluster → addons → argocd-config` via `terragrunt apply
--all`. Keeping it separate from `addons` avoids the from-scratch chicken-and-egg:
the argocd provider can only connect once the ArgoCD server exists.

## What it manages

- A single bootstrap `ApplicationSet` (`bootstrap`) via the **ArgoCD Terraform
  provider** (`argoproj-labs/argocd`, `argocd_application_set`). Its git
  directory generator matches `argocd/appsets/*` in the repo and generates one
  Application per subdir (`appset-{{path.basename}}`) that applies the
  ApplicationSet YAML committed there (app-of-appsets pattern).
- The real `platform` Application (cluster admin-level resources) and the
  `apps` ApplicationSet (one Argo CD Application per folder under `apps/`) are
  therefore plain GitOps manifests under `argocd/appsets/`, reviewable and
  diffable (e.g. by the Argo CD diff preview workflow) instead of being defined
  in Terraform. Adding or changing one is a normal repo PR that needs no
  Terraform change.
- ArgoCD reads GitOps content only from the git repo (`gitops_repo_url` from
  `env.hcl`).

ApplicationSet dirs may carry more than ApplicationSets: `argocd/appsets/pdeu/`
(the first to do so) also contains the `pdeu` AppProject and `pdeu` Namespace,
they are plain objects applied in the same operation by the generated
`appset-pdeu` Application.

The `apps` ApplicationSet matches `apps/*`, creating an Application named after
each folder and recursively syncing that folder's manifests. Adding an
`apps/<name>/` folder needs no registration.

The `platform` Application is an app-of-apps: `directory.include:
"*/application*.yaml"` restricts it to the per-component Application manifests.
Each of those carries the Helm chart as its first source and the component
folder as its second (`path: platform/<name>`, `directory.exclude:
"application*.yaml"`), so the release and its companion manifests (namespace,
ESO resources, routes, network policies) are one app; the Application carries
the component's name (`platform/cert-manager/application.yaml` → Application
`cert-manager`). One component therefore shows up as one app, and a new
`platform/<name>/application.yaml` needs no registration anywhere.

The argocd provider connects to the in-cluster server (ClusterIP) via
port-forwarding, deriving the cluster connection from the kubeconfig the
`cluster` unit writes (`../cluster/artifacts/kubeconfig` via `env.hcl`), and
authenticates with the `tf-bot` service-account API token (`argocd_tf_token`,
generated via `argocd account generate-token --account tf-bot`). While the
token is unset (fresh bootstrap, before it lands in SOPS) it falls back to the
plaintext `admin` password (`argocd_admin_password`), whose bcrypt the `addons`
unit sets on the chart (so it matches on fresh installs); once the token is
set, the addons unit disables the local admin account (SSO-only login).
ArgoCD serves plain HTTP (`server.insecure`), so the provider uses
`plain_text = true`.

## Usage

```sh
cd infra
terragrunt apply --all     # cluster -> addons -> this unit
# or this unit alone:  cd infra/argocd-config && terragrunt apply
```

Inputs come from `../env.hcl` (all unit inputs centralized there); no
`KUBECONFIG` export needed.

## Verify

```sh
kubectl -n argocd get applicationset,application
```

## First-party app repo (foodie)

The foodie recipe agent deploys from its **private** repo: URL + PAT in SOPS
(`foodie_repo_url`, `foodie_pat`), a `foodie` AppProject (destination
namespace `foodie`, namespaced resources only, Role/RoleBinding blacklisted),
the repo credential, and the `foodie` ApplicationSet (one Application per
`deploy/*` chart, automated sync into namespace `foodie`). The chart renders no Namespace (`namespace.create=false`;
`CreateNamespace` owns it) and materializes its secrets via ESO from the
`openbao-foodie` ClusterSecretStore (platform/external-secrets; role
`eso-foodie` and the `secret/foodie` KV record from infra/openbao-config,
values in `openbao_kv.foodie` in infra/openbao-kv.sops.yaml). `foodie_pat`
is a fine-grained bbayrakt token with repository access limited to the
foodie repo (Contents:read); the GHCR pull credential (Packages:read) lives
separately in `openbao_kv.foodie.ghcr_dockerconfigjson`.

## Windrunner application repo

The Compose workloads migrated from windrunner deploy from the private
`bbayrakt/homelab-apps` repository: URL + PAT in SOPS
(`windrunner_apps_repo_url`, `windrunner_apps_pat`), a `windrunner-apps`
AppProject (destination server `https://192.168.0.23:6443`, any namespace,
namespaced resources only, Role/RoleBinding blacklisted, Namespace allowed for
`CreateNamespace`), the repo credential, and the `windrunner-apps`
ApplicationSet (Git directory generator over `apps/*`, one Application per
namespace directory, destination namespace taken from the directory name,
automated sync into the registered `windrunner` k3s cluster). The private repo
holds only migrated application manifests; PVs, controllers,
ClusterSecretStores and other cluster-scoped resources stay in this repository.
`windrunner_apps_pat` is a fine-grained bbayrakt token with Contents:read on
that repository. ArgoCD tracks the repository's `deploy` branch rather than
`main`: the repository's `validate` workflow verifies YAML/kubeconform on a
push to `main` and only on success advances `deploy` to that commit, so
invalid main commits never reach ArgoCD without needing branch protection
(not available on GitHub Free private repositories).
