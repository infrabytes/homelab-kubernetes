# headlamp: in-cluster dashboard with per-user OIDC login

[Headlamp](https://headlamp.dev) (Kubernetes SIGs dashboard) with **native OIDC
login** against Authentik: each API request carries the user's identity (no shared
credential); RBAC decides access.

## Wiring

- Chart `kubernetes-sigs/headlamp`, version pinned in `application.yaml`
  (Renovate via `argocd`).
- Namespace + OIDC Secret: [addons unit](../../../infra/addons/README.md) owns
  namespace `headlamp` and `headlamp-oidc`
  (`OIDC_CLIENT_ID`/`_CLIENT_SECRET`/`_ISSUER_URL`/`_SCOPES`, secret from SOPS);
  `config.oidc.externalSecret` points the chart at it.
- Authentik: `headlamp` OAuth2 provider in
  [`platform/authentik/blueprint-manifests`](../authentik/README.md); client id
  `headlamp`, `sub_mode: user_username` (`preferred_username` = login = subject),
  redirect URIs for both hostnames (callback from request host). Issuer
  `https://authentik.icaninto.space/application/o/headlamp/`; secret is the SOPS
  value Authentik reads as `BLUEPRINT_OIDC_HEADLAMP_SECRET`.
- API server: `KubeAuthenticationConfig` in `infra/cluster` trusts that issuer
  (audience `headlamp`, username claim `preferred_username`, prefix `oidc:`); URL
  must match discovery exactly, trailing slash included.
- Exposure: `route.yaml` + `redirect.yaml` on LAN
  (https://headlamp.icaninto.space, `headlamp-https` listener),
  `tailnet-ingress.yaml` for https://headlamp.<tailnet>.ts.net.

## Login flow

1. Headlamp redirects to
   `https://authentik.icaninto.space/application/o/headlamp/`; the pod pins the
   Talos gateway VIP via `hostAliases`, keeping discovery/token requests on LAN.
2. Authentik authenticates local account + TOTP; `sub_mode: user_username` makes
   `preferred_username` the login.
3. The API server validates the token against Authentik; caller = `oidc:<login>`.
4. RBAC applies: `rbac.yaml` binds per-user identities; an unbound member signs
   in but is denied everything.

The ServiceAccount is deliberately bound to read-only `cluster-viewer` (chart's
`headlamp-admin` retargeted via values); health checks only, never user requests.

## Users

One `ClusterRoleBinding` per member in `rbac.yaml`:

```yaml
subjects:
  - apiGroup: rbac.authorization.k8s.io
    kind: User
    name: oidc:<login>
```

Bindings: `oidc:bbayrakt` → `cluster-admin`, `oidc:dhaustein` → `cluster-viewer`.
Per user; the Authentik `profile` mapping emits `groups`, so a group binding can
replace them later. Push (ArgoCD applies); verify without a login:
`kubectl auth can-i get pods --as=oidc:<login>`.

## Remote (tailnet)

`tailnet-ingress.yaml` serves the same pod at
`https://headlamp.<tailnet>.ts.net`. Login uses the public Authentik issuer, so a
tailnet device needs internet access; the
[subnet-router Connector](../tailscale-operator/connector.yaml) advertises only
the gateway VIP (`192.168.0.200/32`), not this login. Approve that route in the
Tailscale admin console (and grant the tag ACL) once — see
[tailscale-operator README](../tailscale-operator/README.md).

## Operations

- **Provider changes live in the Authentik blueprint.** The `headlamp` client
  (id, secret, redirect URIs, `sub_mode`) is owned by
  [`platform/authentik/blueprint-manifests`](../authentik/README.md); edits roll
  the Authentik worker via ConfigMap checksum and re-apply on the next blueprint
  run. Manual admin UI edits are reverted.
- **Authentik down** blocks only new logins; the API server retries OIDC discovery
  in the background, kubectl/ArgoCD/workloads unaffected.
- **Sizing** first estimate (2026-10-18, no history); re-measure after 2026-11-01
  per the repo sizing convention.
- **NetworkPolicies**: default-deny ingress + allows for gateway
  (`fromEntities: ingress`) and tailnet proxy (namespace `tailscale`); egress to
  DNS, kube-apiserver, and the Authentik issuer (gateway VIP 443 + `authentik`
  pods 9000; otherwise the gateway denies the issuer with 403). See
  [docs/network-policies.md](../../../docs/network-policies.md).
- **Observability**: no metrics endpoint or dashboard, deliberately not scraped —
  revisit if upstream adds metrics (or use the kube-apiserver audit log).
