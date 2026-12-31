# authentik: identity provider for the cluster

Local-account IdP (no external OAuth source): users, groups, TOTP enforcement and the
password-reset flow are Blueprints committed in this folder. It serves every SSO consumer in the
cluster — see the consumer table at the end.

- Chart app: `application.yaml` (`oci://ghcr.io/goauthentik/helm-charts/authentik`, version pinned
  there, Renovate-tracked through the `argocd` manager). 2 `server` replicas behind the gateway plus
  1 `worker`; no Redis (authentik dropped it in 2025.10).
- Database: the `authentik-pg` CloudNativePG cluster in `postgres.yaml` (Longhorn, daily barman
  backup to the SeaweedFS bucket). The chart's bundled Postgres stays disabled.
- Secrets: OpenBao path `secret/authentik`, synced by ESO through the namespaced store
  `openbao-authentik` (`service-account.yaml`, `secret-store.yaml`, `external-secrets.yaml`).
  The OpenBao policy/role `eso-authentik` is Terraform-managed (`infra/openbao-config`).
  The Postgres app-user password is not in OpenBao — CNPG generates it in `authentik-pg-app`.
- Exposure: one issuer, https://authentik.icaninto.space, for LAN, tailnet and internet. `route.yaml`
  serves it on the `authentik-https` gateway listener with the `authentik-tls` cert-manager DNS-01
  certificate, and `redirect.yaml` sends plain HTTP there. Both routes carry the external-dns opt-out,
  so the record is made by hand; see [Exposure](#exposure) for both paths and the host-side steps.
- Network policies: `authentik-allow-gateway-ingress.yaml` (gateway → 9000),
  `authentik-allow-metrics.yaml` (Alloy → 9300) and `authentik-allow-egress.yaml` (DNS, the
  in-namespace Postgres, the SMTP relay on the submission ports, the API server for the outpost
  controller). The chart
  ships none, so these are hand-written; they select the authentik pods, not the namespace, so the
  CNPG instance keeps its own traffic.
- Observability: ServiceMonitors for server and worker; dashboard in
  `platform/observability/dashboards/authentik.yaml` (folder Authentik); rules
  `authentik-target-down` and `authentik-task-backlog` in `platform/observability/alerting/authentik.yaml`.

## Exposure

Public path: Cloudflare A record (owned by windrunner external-dns, target `213.255.219.230`)
→ WAN:443 → windrunner Envoy Gateway TLS termination → plain HTTP to the Talos edge Backend
`192.168.0.200:8080` with the original Host header → Talos Gateway `edge-http` listener → the
`authentik` HTTPRoute → `authentik-server:9000`. Talos terminates TLS only on the direct
`authentik-https` listener on 192.168.0.200:443.

LAN path: the Talos edge `authentik-https` listener serves `https://authentik.icaninto.space`
directly on `192.168.0.200`, and LAN/tailnet clients may reach it through a router override or
host entry when not using the public hairpin. Consumer pods that call the issuer pin the VIP with
`hostAliases`, as `observability` and `headlamp` do, so their discovery and token requests stay on
the LAN instead of going out through WAN and back.

Both Talos routes carry `external-dns.kubernetes.io/controller: "manual-dns"` (external-dns v0.22+
ignores the legacy `external-dns.alpha.kubernetes.io` prefix), because the annotation is per object
and external-dns unions hostnames across routes: one unannotated route would let Talos
external-dns publish the RFC1918 gateway VIP and fight the public record. The public record is
created and owned by windrunner external-dns from the windrunner route; the Talos direct routes
opt out so the two controllers cannot overwrite each other. cert-manager is not affected: DNS-01
issues `authentik-tls` from a TXT challenge, not from the A record; both cert-managers issue their
own `authentik-tls` Secret in their cluster's gateway namespace.

Hardening for the public leg: TOTP is mandatory at login (`mfa.yaml`) and no signup or enrolment
flow is bound, so an anonymous visitor has only credentials to attack, and the recovery flow still
issues a session without TOTP (see Accounts). The former SWAG nginx host-side steps are retired;
windrunner's Envoy Gateway implements the public edge now.

## Seeding (one-time, after OpenBao is up)

ESO's OpenBao provider is read-only, so the values are written into OpenBao by hand first. The block
below asks for the values only you have, generates the rest, and copies the SeaweedFS key pair
straight out of SOPS. Addresses and the mail relay stay in OpenBao, so this repo carries neither.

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

On an existing install only the four OIDC keys are missing: patch them, because `kv put` would
replace the whole version and drop every other key (the pods then fail to start):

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

Those four are not new credentials: Grafana, Headlamp and OpenBao log in with the same client
secrets their providers always had, and the ArgoCD one is written into `argocd-secret` as
`oidc.clientSecret` by `infra/addons`. Nothing rotates at cutover. A later rotation is two writes — the SOPS value and
`bao kv patch` — because Terraform renders the consumer's copy from that same SOPS key, and a
half-write is a login failure.

The `eso-authentik` role the store logs in with is Terraform-managed (`infra/openbao-config`), so it
only exists once this change is applied and the OpenBao StatefulSet has rolled. Seeding earlier is
harmless. `external-secrets.yaml` then templates the values into `authentik-secret` (the
`AUTHENTIK_*` keys, the two `BLUEPRINT_EMAIL_*` ones and the four `BLUEPRINT_OIDC_*_SECRET` ones)
and `authentik-pg-backup-s3`; until both sync the pods sit in `CreateContainerConfigError`, and ESO
keeps retrying.

## Base URL

`base_url` in `secret/authentik` becomes `AUTHENTIK_WEB__BASE_URL`, which sets the Base URL system
setting on first start. It is required: authentik refuses to start after the initial setup without
it, and every reset link and future OIDC issuer is built from it.

## Mail (password reset)

The relay is not named here, on purpose: host, port, username, From address and password all come
from `secret/authentik`, templated into `AUTHENTIK_EMAIL__*`. Only `AUTHENTIK_EMAIL__USE_TLS` (STARTTLS)
is in `application.yaml`, because the protocol carries no identity. Use a submission credential for
the sending address, and make sure the relay will send as that address.

Test it from the worker, which already carries the address as an env var:

```sh
kubectl -n authentik exec deploy/authentik-worker -- sh -c 'ak test_email "$BLUEPRINT_EMAIL_BBAYRAKT"'
```

## Blueprints (config-as-code)

`blueprints/blueprints.yaml` holds five files, mounted into the worker by the chart:

- `users.yaml` — the two local accounts. Usernames match the GitHub logins the cluster's RBAC
  already names (`bbayrakt`, `dhaustein`), so ArgoCD rules, Headlamp identities and OpenBao claims
  keep matching after cutover. `bbayrakt` is in the built-in `authentik Admins` group.
- `mfa.yaml` — retargets the shipped `default-authentication-mfa-validation` stage to
  `device_classes: [totp]` with `not_configured_action: configure`, so every account without a TOTP
  device is walked into the shipped setup flow at login.
- `recovery.yaml` — the recovery flow (identification → email token → set password → login) and the
  `recovery_flow` link on the login screen's identification stage, which is what makes
  "Forgot password?" appear.
- `applications.yaml` — the four OIDC clients, one per consumer: ArgoCD, Grafana, Headlamp and
  OpenBao. Each provider's client id is also its application slug, which is what puts it at
  `https://authentik.icaninto.space/application/o/<slug>/`. The secrets come from `!Env`
  (`BLUEPRINT_OIDC_*`), so they are filled by ESO from `secret/authentik` and the blueprint file
  never holds one. The authorization/invalidation flows, the `authentik Self-signed Certificate`
  signing key and the shipped `openid`/`email`/`profile` mappings are looked up by slug/name, so
  the shipped blueprints own them; the shipped `profile` mapping carries `groups`, which is how
  ArgoCD's RBAC and OpenBao's bound claims see group membership, and `sub_mode: user_username`
  keeps the subject (and so Grafana's `auth_id`) equal to the username the consumers already use.
  No policy bindings: both local accounts may use all four clients.
- `forward-auth.yaml` — the proxy providers for the UIs that cannot speak OIDC, all in forward-auth
  (single application) mode: `longhorn`, `cf2cnp`, `hubble`, `atlantis` and `seaweedfs`. The reverse
  proxy still forwards the app traffic itself and only asks the outpost whether the browser session
  may pass, so `internal_host` stays empty (forward auth is exclusive with it) and `external_host`
  is the URL the app is served on. The file also owns the **embedded outpost's** `providers` list
  (`authentik Embedded Outpost`) — a provider attached in the admin UI is dropped on the next apply,
  like user group membership. See [Forward auth](#forward-auth).

Blueprints are re-read by the worker (mounted volume) and re-applied on change; deleting a file here
does not delete the objects it created. The files own the fields they list — `name`, `email` and
`groups` on a user are reset on every apply, so add group membership here, not in the admin UI.
Reloader rolls the worker when the ConfigMap changes, so a committed edit to an **existing** file
applies on the next sync without a manual restart. A **new** file is different: it only becomes a
Blueprint instance at the next `blueprints_discovery` run (roughly hourly, checked at
Admin → Blueprints), because the worker's file watcher only re-applies files that already have an
instance. So land a blueprint change first and let it apply before merging the manifests that depend
on the objects it creates — otherwise whatever needs them is broken in the meantime, and a route
whose provider does not exist yet fails closed.

## Forward auth

Apps that cannot speak OIDC get a proxy provider in forward-auth (single application) mode: the
reverse proxy keeps forwarding the app traffic and only asks the outpost for a yes/no, so the app
never sees authentik. `forward-auth.yaml` creates the providers and assigns them to the embedded
outpost, which runs in-process in the `server` pods — no managed outpost, so `serviceAccount.create:`
stays `false`.

Standalone Envoy Gateway gates the app routes with an Envoy `SecurityPolicy` `extAuth` block
(`/outpost.goauthentik.io/auth/envoy`):

| Host | Cluster / Route | Gate |
|---|---|---|
| `longhorn.icaninto.space` | Talos, chart-rendered HTTPRoute | Talos `SecurityPolicy` → `authentik-server:80` |
| `cf2cnp.icaninto.space` | Talos, `platform/hubble-observer/cf2cnp-httproute.yaml` | Talos `SecurityPolicy` → `authentik-server:80` |
| `hubble.icaninto.space` | Talos, `platform/hubble-ui/httproute.yaml` | Talos `SecurityPolicy` → `authentik-server:80` |
| `atlantis.icaninto.space` | windrunner, `platform/windrunner-network/route-atlantis.yaml` | `SecurityPolicy atlantis-auth` → `Backend talos-edge:8080` |
| `seaweedfs.icaninto.space` | windrunner, `security-policy-seaweedfs.yaml` | `SecurityPolicy seaweedfs-admin-auth` → `Backend talos-edge:8080` |

How it fits together:

- The Talos `SecurityPolicy` targets the route and points `extAuth.http.backendRefs` at
  `authentik-server` port 80; the app's `/outpost.goauthentik.io` flow path reaches the outpost
  unauthenticated through `outpost-httproute.yaml` (one route per hostname).
- For the windrunner-gated hosts, the windrunner `SecurityPolicy` calls the outpost through the
  `talos-edge` Backend (`192.168.0.200:8080`, Talos `edge-http` listener). The matching
  `authentik-outpost-atlantis` and `authentik-outpost-seaweedfs` routes on Talos serve the login flow,
  while the windrunner `atlantis-outpost` / `seaweedfs-admin-outpost` routes forward
  `/outpost.goauthentik.io` to the same Backend.
- Cross-namespace Service references need a `ReferenceGrant` in the backend namespace: Talos
  `reference-grant.yaml` plus windrunner `reference-grant-atlantis.yaml` and
  `reference-grant-seaweedfs.yaml`.
- The windrunner `EnvoyProxy` filter order puts `envoy.filters.http.rbac` before
  `envoy.filters.http.ext_authz`, so SeaweedFS CIDR denials return `403 RBAC: access denied` instead
  of redirecting disallowed clients to the login page; `ClientTrafficPolicy public` sets
  `X-Forwarded-Proto: https` early for the Servarr-family redirects.
- `s3.icaninto.space` is deliberately not gated by extAuth: it is an S3 API with sigv4 keys, and
  Velero, Authentik backups and Terragrunt cannot log in through a browser. Its SecurityPolicy
  enforces only the LAN/WireGuard/tailnet CIDR allowlist.
- `Atlantis` `/events` is exempt: GitHub posts webhook deliveries there unauthenticated and Atlantis
  verifies its own `X-Hub-Signature`; the `atlantis-webhook` route matches `POST /events` and has no
  extAuth policy, so signed deliveries reach Atlantis while the UI still requires Authentik.

## Accounts

- `akadmin` stays as the break-glass superuser (password and API token from
  `AUTHENTIK_BOOTSTRAP_*`; those are read only on first start against an empty database). Change its
  password on first login — the bootstrap password is long-lived otherwise.
- Everyone else sets a password through the recovery flow, then enrols TOTP at the next login.
- Emails are not in git: `users.yaml` reads them with `!Env BLUEPRINT_EMAIL_*`, filled from
  `secret/authentik` (`bbayrakt_email`, `dhaustein_email`) by ESO. Change an address there and roll
  the worker.
- **A password reset signs the user in without TOTP.** The recovery flow ends in a login, so mailbox
  access alone is enough to get a session; TOTP is checked on the next normal login. That is
  deliberate: it is also the way back in when the MFA stage edit breaks the login flow (which would
  lock out `akadmin` too). Closing it means adding an authenticator-validate stage to the recovery
  flow and losing that fallback.

## Operations

- **The recovery form asks for the password once.** A repeat field would need a validation policy to
  mean anything (`user_write` only reads `password`), and a broken policy here would block the only
  way back into a locked-out flow.
- **`secret_key` is permanent.** Changing it invalidates every session and encrypted value;
  rotate it only with the plan to re-run the recovery flow for everyone.
- **Rotating the SMTP token** is a `bao kv patch secret/authentik smtp_password=<new>`; ESO picks it
  up within the hour and reloader then rolls the pods. `kv put` would replace the whole version and
  drop the other keys, which takes the pods down.
- **Sizing** is a first estimate (2026-10-25, no history) for server, worker and the database;
  re-derive from the alerting history after two weeks.
- **Outposts:** the embedded outpost runs inside the `server` pod (on its ports 9000/9443), so
  forward auth works with no extra workload; only *managed* outposts would be Deployments created by
  the server, which needs the chart's ServiceAccount and remote-cluster ClusterRole — both stay off
  while `serviceAccount.create:` is `false`.

## Verify

```sh
kubectl -n authentik get externalsecret,secretstore     # SecretSynced / Valid
kubectl -n authentik get pods                          # 2/2 server, 1/1 worker, cluster Healthy
curl -v --resolve authentik.icaninto.space:443:192.168.0.200 \
  https://authentik.icaninto.space/-/health/ready/     # gateway listener, DNS bypassed
```

`--resolve` needs no DNS, so a 200 there proves the Talos listener and certificate before either
public edge or router override is in place. Check both paths:

```sh
dig +short authentik.icaninto.space                      # public windrunner edge target
dig +short seaweedfs.icaninto.space s3.icaninto.space   # private 192.168.0.23
curl -I https://authentik.icaninto.space/-/health/ready/ # through the public edge
curl --resolve authentik.icaninto.space:443:192.168.0.200 \
  -I https://authentik.icaninto.space/-/health/ready/    # direct Talos edge
```

Then sign in at https://authentik.icaninto.space as `akadmin`, check Admin → Blueprints shows the
five files applied, reset `bbayrakt`'s password through "Forgot password?", and confirm the login
demands a TOTP device.

## Consumers

| Consumer | authentik mechanism |
|---|---|
| ArgoCD | OIDC (`oidc.config`), groups claim for RBAC; the chart's embedded Dex stays disabled (upstream JWKS-rewrite bug, see `infra/addons/README.md`) |
| Grafana | `auth.generic_oauth` → authentik; tailnet path keeps `auth.proxy` |
| Headlamp | OIDC + Talos `KubeAuthenticationConfig` JWT authenticator on this issuer, `rbac.yaml` identities |
| OpenBao | `auth/oidc` config in the OpenBaoCluster self-init + the tenant `sso-<tenant>` roles |
| Longhorn, Hubble UI, CF2CNP, Atlantis, SeaweedFS admin | proxy provider + Envoy Gateway `SecurityPolicy` `extAuth` → embedded outpost |
