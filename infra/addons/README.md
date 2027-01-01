# addons: ArgoCD GitOps bootstrap

Installs ArgoCD and GitOps scaffolding after the Talos cluster exists.

## What it manages

### ArgoCD

ClusterIP only, no LB; standalone Envoy Gateway fronts it (`server.insecure`, plain HTTP behind Gateway TLS). Installs the ApplicationSet CRD + controller.

### ArgoCD authentication (SSO-only)

Login is exclusively **Authentik OIDC** (client id `argocd`, PKCE); no username/password. `argocd-cm` holds `oidc.config`, `argocd-secret` the matching `oidc.clientSecret` (`authentik_argocd_client_secret` from SOPS). The issuer is LAN-only, so `global.hostAliases` pins `authentik.icaninto.space` to the VIP for discovery, JWKS and token calls. `admin` is disabled (`configs.cm."admin.enabled" = "false"`); the only local account, `tf-bot`, has `apiKey` but not `login`, so ArgoCD hides the password form.

Embedded Dex is disabled (`dex.enabled = false`). ArgoCD v3.5 attaches `DexRewriteURLRoundTripper` to the OIDC verifier whenever `dex.config` is set, without the `OIDCConfigRAW == ""` guard the login client has (`util/session/sessionmanager.go:170` vs `util/oidc/oidc.go:264`): the verifier fetches Dex's JWKS instead of Authentik's and rejects every Authentik ID token on the signature check. Re-enable only after an upstream fix. No GitHub OAuth app is needed; the webhook below is unrelated to login.

- RBAC is in `../env.hcl` (`addons.argocd_rbac`): `policy.default`, OIDC `scopes`, `policy.csv` lines (any ArgoCD RBAC syntax). The unit prepends `p, tf-bot, *, *, *, allow` (the argocd-config provider authenticates as `tf-bot`; a role binding would also match any SSO scope named `tf-bot`, per the RBAC docs).
- The chart sets a deterministic admin password (`configs.secret.argocdServerAdminPassword`, bcrypt of the SOPS plaintext) so the argocd provider in `../argocd-config` can bootstrap before SSO variables exist; the account disables once `argocd_tf_token` is set.
- **`argocd_tf_token`**: long-lived `tf-bot` API token, generated with `argocd account generate-token --account tf-bot` (while admin login still works, before it is in SOPS), stored in `../secrets.sops.yaml`. Set: `admin.enabled=false` applies and the provider uses token auth; empty: the provider falls back to the admin password.

### ArgoCD GitHub webhook

The API server accepts GitHub webhooks at `https://argocd.icaninto.space/api/webhook`, so a push (to the gitops repo or any repo pointing a webhook there) refreshes matching Applications within seconds instead of the 3-minute poll.

- **Shared secret** (required; endpoint is public): `argocd_webhook_secret` (SOPS) is written into `argocd-secret` as `webhook.github.secret`. GitHub signs deliveries with `X-Hub-Signature-256`; ArgoCD rejects invalid signatures (HTTP 401). Without a secret ArgoCD accepts unauthenticated events (refresh only, but an open refresh-flood surface).
- **Payload cap**: `webhook.maxPayloadSizeMB = "1"` in `argocd-cm` — `/api/webhook` has no rate limiting, so bodies are capped well below the 50MB default (DDoS hardening; GitHub push payloads stay far below 1MB).

GitHub side (repo → Settings → Webhooks → Add webhook):

1. Payload URL: `https://argocd.icaninto.space/api/webhook`
2. Content type: `application/json` (`x-www-form-urlencoded` is unsupported by the webhook library)
3. Secret: the `argocd_webhook_secret` value from SOPS
4. Events: *Pushes* (or "Let me select individual events")

Rotate: set the new SOPS value (`argocd_webhook_secret`), apply this unit, paste the same value into the GitHub webhook; the API server picks it up automatically (no pod restart).

The committed `platform` Application and `apps`/`pdeu` ApplicationSets also refresh instantly on pushes (the API-server webhook matches `repoURL`), so a new `platform/<name>/` folder is picked up right away. Only new `apps/` directories (ApplicationSet git generator) wait for the 3-minute poll; the ApplicationSet controller's separate webhook server would need its own hostname + HTTPRoute, not set up.

### Component namespaces and bootstrap Secrets

Terraform owns namespaces/Secrets needed before ArgoCD (or a chart reading them) runs; a from-scratch bootstrap applies this unit before ArgoCD exists, so an ArgoCD-owned namespace would fail.

- `openbao` — namespace + `openbao-oidc` Secret (OpenBaoCluster self-init reads credentials via dataFrom).
- `headlamp` — namespace + `headlamp-oidc` Secret (`OIDC_CLIENT_ID`/`_CLIENT_SECRET`/`_ISSUER_URL`/`_SCOPES`, client secret from SOPS) read via `config.oidc.externalSecret`; see [`platform/headlamp`](../../platform/headlamp/README.md).
- `k8s-monitoring`, `arc-systems`, `arc-runners`, `observability` (+ Grafana Secrets and `pve-exporter-config` Proxmox API tokens).

### cert-manager + external-dns secrets

SOPS-encrypted values in `../secrets.sops.yaml`.

The `platform` Application and `apps`/`pdeu`/`tenants` **ApplicationSets** live in [`../argocd-config`](../argocd-config/README.md), after ArgoCD is up. Everything else (`network/gateway.yaml`, LB-IPAM pool, L2 policy, cert-manager/external-dns Helm `Application`s, ArgoCD's HTTPRoute) is in Git (`platform/`, `apps/`) and synced by ArgoCD.

## Usage

Managed by **Terragrunt** (see [`../README.md`](../README.md)). Inputs resolve in `../env.hcl`; raw secrets live in `../secrets.sops.yaml` (decode: `sops --decrypt ../secrets.sops.yaml`). The kubernetes/helm providers read `../cluster/artifacts/kubeconfig` via `env.hcl`; **no `KUBECONFIG` export is needed**.

The admin password is defined once, **plaintext** in SOPS (`argocd_admin_password`); its bcrypt on `configs.secret.argocdServerAdminPassword` matches, and the argocd provider in `../argocd-config` uses the same plaintext.

One-time prerequisites:

1. Push the repo (with `platform/` + `apps/`) to the git remote ArgoCD clones. Public repo → no creds; private → set `github_pat`.
2. Create a Cloudflare API token (Zone.Zone read + Zone.DNS edit) and set `cloudflare_api_token` in `infra/secrets.sops.yaml`.
3. Confirm `192.168.0.200-219` is free on the LAN (outside the router DHCP pool).

Apply order (cluster first):

```sh
cd infra
terragrunt apply --all     # cluster -> viewer-kubeconfig, addons (this unit) -> argocd-config
# or this unit alone:  cd infra/addons && terragrunt apply
```

Once ArgoCD is up, `cd ../argocd-config && terragrunt apply` (or `--all`) creates the `platform` Application and ApplicationSets; ArgoCD syncs `platform/` (one app per component: chart + companion manifests) and `apps/`. Cert-manager issues the Talos cert (DNS-01, ~1 min); external-dns creates direct-access LAN records (public hostnames: windrunner's external-dns → `213.255.219.230`, its Envoy Gateway edge).

## Add a new app

1. Create `apps/<app>/` with manifests (or an ArgoCD `Application` pointing at a Helm chart, like `platform/external-dns/application.yaml`).
2. Push; the `apps` ApplicationSet picks it up automatically.
3. Public hostname: add an `HTTPRoute` (external-dns creates the DNS record) and a cert-manager annotation for TLS.

## Verify

```sh
kubectl -n argocd get applicationset,application
kubectl get gateway,ippool,l2announcement
dig +short argocd.icaninto.space          # -> 213.255.219.230 (windrunner edge)
curl -I https://argocd.icaninto.space     # -> 200/302 with valid LE cert
```
