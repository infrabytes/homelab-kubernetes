# OpenBao

Cluster secrets manager (CNCF sandbox, Vault fork), run by the **kubebao OpenBao
Operator** ([platform/openbao-operator](../openbao-operator/)), not the Helm chart.

- `openbaocluster.yaml`: `OpenBaoCluster` CR — HA raft (3 voters), Longhorn PVCs,
  operator-generated static seal key, operator-managed in-cluster TLS, Gateway
  exposure, NetworkPolicy, metrics. Renovate bumps `spec.version`.
- [migration-0.7.md](migration-0.7.md): 0.6.3 → 0.7.0 API-group
  (`openbao.org` → `kubebao.org`) live migration runbook.
- Everything in-Bao (auth methods, policies, k8s-auth/OIDC roles, mounts, secret
  data, tenants) is Terraform: [`infra/openbao-config`](../../../infra/openbao-config/README.md),
  applied by Atlantis; nothing here reconciles in-Bao state (self-init is
  one-time bootstrap).
- Companion manifests: `openbao-allow-gateway-ingress.yaml` (CiliumNetworkPolicy
  for standalone Envoy proxies → 8200), `openbao-dashboard.yaml`, `redirect.yaml`.

## Operator behavior

- Self-init runs `selfInit.requests` (admin policy, oidc auth + config via
  `dataFrom` of Secret `openbao-oidc`, `sso-admin`/`sso-user` roles, kubernetes
  auth) and **revokes the bootstrap root token** — human login path only. The
  `secret/` kv-v2 mount and the rest belong to `infra/openbao-config` (self-init
  there would collide with the TF create at cutover). No root token exists.
- RollingUpdate is Ready-gated and keeps raft quorum; cert rotation, upgrade
  orchestration, immutable seal key.

## Post-cutover trust model

- Secret **values** in `infra/secrets.sops.yaml`, written by Terraform
  (`vault_kv_secret_v2`); held in repo (encrypted) and Terraform state
  (pbkdf2-encrypted S3 backend on SeaweedFS).
- Terraform uses AppRole (`openbao-tf`, policy `terraform`), `role_id`/`secret_id`
  in SOPS. **One manual step** after bootstrap: OIDC login as bbayrakt
  (`sso-admin`) → create the AppRole → `sops` the credentials.
- ESO uses kubernetes auth (`eso-*` roles, one per consumer namespace); each
  SecretStore's `caProvider` points at a copy of Secret `openbao-tls-ca`
  (rotation 10y; re-copy if the CA rotates — command below).
- Humans log in via Authentik OIDC (`sso-admin` for bbayrakt, `sso-user` default,
  `sso-<tenant>` per tenant).

## Access

- LAN: https://bao.icaninto.space/ui → oidc (Gateway `openbao-https` listener;
  operator renders the HTTPRoute; TLS at the Gateway with cert-manager DNS-01
  cert, BackendTLSPolicy verifies the in-cluster backend).
- Tailnet: no dedicated hostname — devices reach https://bao.icaninto.space via
  the subnet router (Connector advertises the gateway VIP). No ts.net Ingress:
  the operator reserves the `openbao` Ingress name for its own edge resources.
- ESO: `https://openbao-public.openbao.svc:8200` (operator names client Service
  `<cluster>-public`; headless Service keeps `openbao`).
- Terraform/Atlantis: `https://bao.icaninto.space`.

## In-cluster TLS Secret copies (one-time, per namespace)

Operator CA: `openbao/openbao-tls-ca` (Secret, key `ca.crt`). Each consumer
namespace's SecretStore references a same-namespace copy:

```sh
for ns in arc-runners tailscale authentik velero alert-triage external-secrets-demo external-secrets pdeu cheat-sh; do
  kubectl -n openbao get secret openbao-tls-ca -o json \
    | jq '{apiVersion:"v1",kind:"Secret",metadata:{name:"openbao-tls-ca",namespace:"'"$ns"'"},type,type_:."type",data:.data}' \
    > /tmp/ca-copy.json
  kubectl apply -f /tmp/ca-copy.json
done
```

Cert is public; refresh only if the operator CA rotates
(`spec.tls.rotationPeriod`, currently 10y).

## Migration from Helm chart (done once, 2026-11)

Values lifted into `infra/secrets.sops.yaml` (pod login with old `openbao-admin`
k8s-auth role); old chart objects deleted (StatefulSet, Services, PVCs,
`openbao-seal` Secret); operator + `OpenBaoCluster` installed, self-init ran,
root token revoked; AppRole `openbao-tf` created and SOPS'd;
`atlantis apply infra/openbao-config` recreated mounts, policies, roles, secret
data; ESO re-synced consumers.

## Recovery / break-glass

No root token. Break-glass: OpenBao generate-root with the operator unseal key
(`openbao/openbao-unseal-key`). Practical path: recreate the cluster (CR
`deletionPolicy: Retain` keeps PVCs; raft snapshot restore via `OpenBaoRestore`),
then `terragrunt apply` the openbao-config unit. Losing the seal key loses cluster
data; it lives only in etcd — chain: seal key → raft data, SOPS → values.
