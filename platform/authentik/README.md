# authentik: identity provider for the cluster

Local-account IdP (no external OAuth source): users, groups, TOTP enforcement
and password reset are Blueprints in this folder. Serves every SSO consumer
(table at end).

- Chart app `application.yaml` (`oci://ghcr.io/goauthentik/helm-charts/authentik`,
  pinned there, Renovate via `argocd`): 2 `server` replicas behind the gateway +
  1 `worker`; no Redis.
- Database: `authentik-pg` CNPG cluster in `postgres.yaml` (Longhorn, daily barman
  backup to the SeaweedFS bucket); chart-bundled Postgres disabled.
- Secrets: OpenBao `secret/authentik` → ESO → namespaced store `openbao-authentik`
  (`service-account.yaml`, `secret-store.yaml`, `external-secrets.yaml`);
  policy/role `eso-authentik` in `infra/openbao-config`. Postgres app-user
  password is CNPG-generated in `authentik-pg-app`, not in OpenBao.
- Exposure: issuer https://authentik.icaninto.space for LAN/tailnet/internet;
  `route.yaml` on `authentik-https` listener with `authentik-tls` cert-manager
  DNS-01 cert, `redirect.yaml` for plain HTTP. Both routes carry the external-dns
  opt-out (manual record); see [Exposure](#exposure).
- Network policies (hand-written; chart ships none):
  `authentik-allow-gateway-ingress.yaml` (gateway → 9000),
  `authentik-allow-metrics.yaml` (Alloy → 9300),
  `authentik-allow-egress.yaml` (DNS, in-namespace Postgres, SMTP submission, API
  server for outpost controller). They select pods, not the namespace, so CNPG
  keeps its own traffic.
- Observability: ServiceMonitors server + worker; dashboard
  `platform/observability/dashboards/authentik.yaml` (folder Authentik); rules
  `authentik-target-down`, `authentik-task-backlog` in
  `platform/observability/alerting/authentik.yaml`.

## Exposure

Public: Cloudflare A record (windrunner external-dns, target `213.255.219.230`)
→ WAN:443 → windrunner Envoy Gateway TLS termination → plain HTTP to Talos edge
Backend `192.168.0.200:8080` (original Host) → Talos Gateway `edge-http` listener
→ `authentik` HTTPRoute → `authentik-server:9000`. Talos terminates TLS only on
the direct `authentik-https` listener (192.168.0.200:443).

LAN: Talos `authentik-https` serves `https://authentik.icaninto.space` directly
on `192.168.0.200`; LAN/tailnet clients use a router override or host entry when
not using the public hairpin. Consumer pods calling the issuer pin the VIP via
`hostAliases` (e.g. `observability`, `headlamp`), keeping discovery/token
requests on LAN.

Both Talos routes carry `external-dns.kubernetes.io/controller: "manual-dns"`
(external-dns v0.22+ ignores legacy `external-dns.alpha.kubernetes.io`): the
annotation is per object and external-dns unions hostnames across routes, so one
unannotated route would let Talos external-dns publish the RFC1918 gateway VIP
and fight the public record. Windrunner external-dns owns the public record from
the windrunner route; Talos direct routes opt out. cert-manager is unaffected:
DNS-01 issues `authentik-tls` from a TXT challenge, not the A record; each
cert-manager issues its own `authentik-tls` Secret in its cluster's gateway
namespace.

Public-leg hardening: TOTP mandatory at login (`mfa.yaml`), no signup or
enrolment flow bound, so anonymous visitors have only credentials to attack;
recovery still issues a session without TOTP (see Accounts). Windrunner's Envoy
Gateway is the public edge.

## Seeding (one-time, after OpenBao is up)

ESO's OpenBao provider is read-only: write values into OpenBao by hand first.
This block prompts for values only you have, generates the rest, and copies the
SeaweedFS key pair from SOPS. Addresses and mail relay stay in OpenBao, so this
repo carries neither.

```sh
printf 'base URL (the public https URL of this instance): '; read -r BASE_URL
printf 'akadmin email: '; read -r BOOTSTRAP_EMAIL
printf 'SMTP host: '; read -r SMTP_HOST
printf 'SMTP port [587]: '; read -r SMTP_PORT; SMTP_PORT=${SMTP_PORT:-587}
printf 'SMTP username (sending address): '; read -r SMTP_USERNAME
printf 'SMTP From address: '; read -r SMTP_FROM
printf 'SMTP password: '; read -rs SMTP_PASSWORD; printf '\n'
printf 'bbayrakt email: '; read -r BBAYRAKT_EMAIL
printf 'dhaustein email: '; read -r DHAUSTEIN_EMAIL

SECRET_KEY=$(openssl rand -base64 48)   # never change it after the first start
BOOTSTRAP_TOKEN=$(openssl rand -hex 24)
BOOTSTRAP_PASSWORD=$(openssl rand -base64 24)
S3_ACCESS_KEY=$(sops -d --extract '["seaweedfs_access_key"]' infra/secrets.sops.yaml)
S3_SECRET_KEY=$(sops -d --extract '["seaweedfs_secret_key"]' infra/secrets.sops.yaml)
# The four OIDC client secrets the consumers already use; Authentik must hold the same values,
# so they are copied from SOPS rather than generated.
OIDC_ARGOCD_SECRET=$(sops -d --extract '["authentik_argocd_client_secret"]' infra/secrets.sops.yaml)
OIDC_GRAFANA_SECRET=$(sops -d --extract '["grafana_oauth_client_secret"]' infra/secrets.sops.yaml)
OIDC_HEADLAMP_SECRET=$(sops -d --extract '["headlamp_oidc_client_secret"]' infra/secrets.sops.yaml)
OIDC_OPENBAO_SECRET=$(sops -d --extract '["openbao_oidc_client_secret"]' infra/secrets.sops.yaml)

kubectl exec -n openbao openbao-0 -- sh -c "
  export BAO_ADDR=http://127.0.0.1:8200
  bao login -method=kubernetes role=openbao-admin \
    jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token >/dev/null
  bao kv put secret/authentik \
    secret_key=$SECRET_KEY \
    base_url=$BASE_URL \
    bootstrap_password=$BOOTSTRAP_PASSWORD \
    bootstrap_token=$BOOTSTRAP_TOKEN \
    bootstrap_email=$BOOTSTRAP_EMAIL \
    smtp_password=$SMTP_PASSWORD \
    smtp_host=$SMTP_HOST \
    smtp_port=$SMTP_PORT \
    smtp_username=$SMTP_USERNAME \
    smtp_from=$SMTP_FROM \
    s3_access_key=$S3_ACCESS_KEY \
    s3_secret_key=$S3_SECRET_KEY \
    bbayrakt_email=$BBAYRAKT_EMAIL \
    dhaustein_email=$DHAUSTEIN_EMAIL \
    oidc_argocd_client_secret=$OIDC_ARGOCD_SECRET \
    oidc_grafana_client_secret=$OIDC_GRAFANA_SECRET \
    oidc_headlamp_client_secret=$OIDC_HEADLAMP_SECRET \
    oidc_openbao_client_secret=$OIDC_OPENBAO_SECRET
  bao kv metadata get secret/authentik
"

# akadmin break-glass: put both of these in your password manager
printf 'akadmin (%s)\n  password: %s\n  token:    %s\n' \
  "$BOOTSTRAP_EMAIL" "$BOOTSTRAP_PASSWORD" "$BOOTSTRAP_TOKEN"
```

Existing install: only the four OIDC keys are missing — patch them, since
`kv put` replaces the whole version and drops every other key (pods then fail
to start):

```sh
kubectl exec -n openbao openbao-0 -- sh -c "
  export BAO_ADDR=http://127.0.0.1:8200
  bao login -method=kubernetes role=openbao-admin \
    jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token >/dev/null
  bao kv patch secret/authentik \
    oidc_argocd_client_secret=$OIDC_ARGOCD_SECRET \
    oidc_grafana_client_secret=$OIDC_GRAFANA_SECRET \
    oidc_headlamp_client_secret=$OIDC_HEADLAMP_SECRET \
    oidc_openbao_client_secret=$OIDC_OPENBAO_SECRET
"
```

Those four are not new credentials: Grafana, Headlamp and OpenBao keep their
existing client secrets, and ArgoCD's is written to `argocd-secret` as
`oidc.clientSecret` by `infra/addons`. Nothing rotates at cutover. Later rotation
= two writes (SOPS value + `bao kv patch`), since Terraform renders the consumer
copy from that key; a half-write is a login failure.

`eso-authentik` is Terraform-managed (`infra/openbao-config`), existing only
after this change is applied and the OpenBao StatefulSet rolled; seeding earlier
is harmless. `external-secrets.yaml` templates `authentik-secret` (`AUTHENTIK_*`,
both `BLUEPRINT_EMAIL_*`, four `BLUEPRINT_OIDC_*_SECRET`) and
`authentik-pg-backup-s3`; until both sync pods sit in
`CreateContainerConfigError` while ESO retries.

## Base URL

`base_url` in `secret/authentik` → `AUTHENTIK_WEB__BASE_URL`, setting Base URL on
first start. Required: authentik refuses to start after initial setup without
it; reset links and future OIDC issuers build from it.

## Mail (password reset)

Relay host/port/username/From/password live in `secret/authentik` →
`AUTHENTIK_EMAIL__*`, deliberately not named here. Only
`AUTHENTIK_EMAIL__USE_TLS` (STARTTLS) is in `application.yaml` (protocol carries
no identity). Use a submission credential for the sending address; ensure the
relay sends as that address.

Test from the worker (already carries the address):

```sh
kubectl -n authentik exec deploy/authentik-worker -- sh -c 'ak test_email "$BLUEPRINT_EMAIL_BBAYRAKT"'
```

## Blueprints (config-as-code)

`blueprints/blueprints.yaml` holds five files, mounted into the worker:

- `users.yaml` — two local accounts; usernames match cluster RBAC GitHub logins
  (`bbayrakt`, `dhaustein`) so ArgoCD rules, Headlamp identities and OpenBao
  claims match. `bbayrakt` is in `authentik Admins`.
- `mfa.yaml` — retargets shipped `default-authentication-mfa-validation` to
  `device_classes: [totp]`, `not_configured_action: configure`, walking accounts
  without TOTP into the shipped setup flow at login.
- `recovery.yaml` — recovery flow (identification → email token → set password →
  login) and the login identification stage's `recovery_flow` link (shows
  "Forgot password?").
- `applications.yaml` — four OIDC clients (ArgoCD, Grafana, Headlamp, OpenBao);
  client id = slug → `https://authentik.icaninto.space/application/o/<slug>/`.
  Secrets from `!Env` (`BLUEPRINT_OIDC_*`), filled by ESO; the file never holds
  one. Flows, signing key `authentik Self-signed Certificate` and shipped
  `openid`/`email`/`profile` mappings resolve by slug/name (shipped blueprints
  own them); `profile` carries `groups` for ArgoCD RBAC + OpenBao bound claims;
  `sub_mode: user_username` keeps subject (Grafana `auth_id`) = existing
  usernames. No policy bindings: both accounts use all four.
- `forward-auth.yaml` — forward-auth (single application) proxy providers
  `longhorn`, `cf2cnp`, `hubble`, `atlantis`, `seaweedfs`: `internal_host` empty
  (exclusive with forward auth), `external_host` = served URL. Also owns the
  **embedded outpost's** `providers` list (`authentik Embedded Outpost`); admin UI
  attachments drop on next apply, like user group membership. See
  [Forward auth](#forward-auth).

Worker re-reads blueprints (mounted volume) and re-applies on change; deleting a
file doesn't delete objects. User `name`/`email`/`groups` reset every apply — edit
membership here, not the admin UI. Reloader rolls the worker on ConfigMap change,
so edits to an **existing** file apply next sync without restart. A **new** file
becomes a Blueprint only at the next `blueprints_discovery` run (~hourly, Admin →
Blueprints), since the watcher re-applies only files with an instance. Land a
blueprint change before merging dependent manifests: otherwise they break
meanwhile and a route with a missing provider fails closed.

## Forward auth

Forward-auth (single application) proxy providers: the reverse proxy forwards app
traffic and asks the outpost yes/no, so the app never sees authentik;
`forward-auth.yaml` assigns them to the embedded outpost in the `server` pods —
no managed outpost, so `serviceAccount.create:` stays `false`.

Standalone Envoy Gateway gates routes with `SecurityPolicy` `extAuth`
(`/outpost.goauthentik.io/auth/envoy`):

| Host | Cluster / Route | Gate |
|---|---|---|
| `longhorn.icaninto.space` | Talos, chart-rendered HTTPRoute | Talos `SecurityPolicy` → `authentik-server:80` |
| `cf2cnp.icaninto.space` | Talos, `platform/hubble-observer/cf2cnp-httproute.yaml` | Talos `SecurityPolicy` → `authentik-server:80` |
| `hubble.icaninto.space` | Talos, `platform/hubble-ui/httproute.yaml` | Talos `SecurityPolicy` → `authentik-server:80` |
| `atlantis.icaninto.space` | windrunner, `platform/windrunner-network/route-atlantis.yaml` | `SecurityPolicy atlantis-auth` → `Backend talos-edge:8080` |
| `seaweedfs.icaninto.space` | windrunner, `security-policy-seaweedfs.yaml` | `SecurityPolicy seaweedfs-admin-auth` → `Backend talos-edge:8080` |

- Talos `SecurityPolicy` targets the route, `extAuth.http.backendRefs` →
  `authentik-server:80`; the app's `/outpost.goauthentik.io` flow path reaches the
  outpost unauthenticated via `outpost-httproute.yaml` (one route per hostname).
- Windrunner-gated hosts: windrunner `SecurityPolicy` calls the outpost through
  Backend `talos-edge` (`192.168.0.200:8080`, Talos `edge-http` listener). Talos
  `authentik-outpost-atlantis` / `authentik-outpost-seaweedfs` serve the login
  flow; windrunner `atlantis-outpost` / `seaweedfs-admin-outpost` forward
  `/outpost.goauthentik.io` to the same Backend.
- Cross-namespace Service refs need a `ReferenceGrant` in the backend namespace:
  Talos `reference-grant.yaml` + windrunner `reference-grant-atlantis.yaml`,
  `reference-grant-seaweedfs.yaml`.
- Windrunner `EnvoyProxy` filter order: `envoy.filters.http.rbac` before
  `envoy.filters.http.ext_authz`, so SeaweedFS CIDR denials return
  `403 RBAC: access denied` rather than a login redirect;
  `ClientTrafficPolicy public` sets `X-Forwarded-Proto: https` early for
  Servarr-family redirects.
- `s3.icaninto.space` not extAuth-gated (S3 API, sigv4 keys; Velero, Authentik
  backups, Terragrunt cannot browser-login): SecurityPolicy only enforces the
  LAN/WireGuard/tailnet CIDR allowlist.
- Atlantis `/events` exempt: GitHub posts unauthenticated, Atlantis verifies
  `X-Hub-Signature`; `atlantis-webhook` matches `POST /events` without extAuth,
  so signed deliveries pass while the UI still requires Authentik.

## Accounts

- `akadmin` break-glass superuser (password/API token from
  `AUTHENTIK_BOOTSTRAP_*`, read only on first start against an empty DB); change
  its password on first login — the bootstrap password is long-lived otherwise.
- Others: recovery flow for a password, TOTP enrolment at next login.
- Emails not in git: `users.yaml` reads `!Env BLUEPRINT_EMAIL_*` from
  `secret/authentik` (`bbayrakt_email`, `dhaustein_email`) via ESO; change there
  and roll the worker.
- **Password reset signs the user in without TOTP.** Recovery ends in a login, so
  mailbox access alone yields a session; TOTP applies on the next normal login.
  Deliberate: also the way back in if the MFA stage edit breaks login (locking
  out `akadmin`). Closing it adds an authenticator-validate stage to recovery,
  losing that fallback.

## Operations

- **Recovery form asks for the password once.** A repeat field needs a validation
  policy to matter (`user_write` reads only `password`); a broken policy blocks
  the only way back into a locked-out flow.
- **`secret_key` is permanent.** Changing it invalidates all sessions and
  encrypted values; rotate only if re-running recovery for everyone.
- **SMTP token rotation:** `bao kv patch secret/authentik smtp_password=<new>`;
  ESO picks it up within the hour, reloader rolls pods. `kv put` replaces the
  whole version, drops other keys, takes pods down.
- **Sizing** first estimate (2026-10-25, no history) for server, worker, DB;
  re-derive from alerting history after two weeks.
- **Outposts:** embedded outpost runs in the `server` pod (ports 9000/9443);
  managed outposts would be server-created Deployments needing the chart
  ServiceAccount + remote-cluster ClusterRole — both off while
  `serviceAccount.create:` is `false`.

## Verify

```sh
kubectl -n authentik get externalsecret,secretstore     # SecretSynced / Valid
kubectl -n authentik get pods                          # 2/2 server, 1/1 worker, cluster Healthy
curl -v --resolve authentik.icaninto.space:443:192.168.0.200 \
  https://authentik.icaninto.space/-/health/ready/     # gateway listener, DNS bypassed
```

`--resolve` skips DNS, so a 200 proves Talos listener + cert before public edge or
router override exists. Check both paths:

```sh
dig +short authentik.icaninto.space                      # public windrunner edge target
dig +short seaweedfs.icaninto.space s3.icaninto.space   # private 192.168.0.23
curl -I https://authentik.icaninto.space/-/health/ready/ # through the public edge
curl --resolve authentik.icaninto.space:443:192.168.0.200 \
  -I https://authentik.icaninto.space/-/health/ready/    # direct Talos edge
```

Then sign in as `akadmin`; Admin → Blueprints shows five applied files, `bbayrakt`
"Forgot password?" works, login demands TOTP.

## Consumers

| Consumer | authentik mechanism |
|---|---|
| ArgoCD | OIDC (`oidc.config`), groups claim for RBAC; the chart's embedded Dex stays disabled (upstream JWKS-rewrite bug, see `infra/addons/README.md`) |
| Grafana | `auth.generic_oauth` → authentik; tailnet path keeps `auth.proxy` |
| Headlamp | OIDC + Talos `KubeAuthenticationConfig` JWT authenticator on this issuer, `rbac.yaml` identities |
| OpenBao | `auth/oidc` config in the OpenBaoCluster self-init + the tenant `sso-<tenant>` roles |
| Longhorn, Hubble UI, CF2CNP, Atlantis, SeaweedFS admin | proxy provider + Envoy Gateway `SecurityPolicy` `extAuth` → embedded outpost |
