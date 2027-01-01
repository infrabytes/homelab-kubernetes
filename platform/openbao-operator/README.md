# OpenBao Operator (kubebao)

Third-party ([kubebao/openbao-operator](https://github.com/kubebao/openbao-operator),
not official OpenBao) operator owning the `OpenBaoCluster` CR lifecycle in
[`platform/openbao`](../openbao): provisioning, TLS, unseal wiring, backups,
upgrades, pod orchestration.

- Pre-GA `v1alpha1` CRDs: minor releases may break the API; best-effort support
  for the latest line.
- OCI chart `ghcr.io/kubebao/charts/openbao-operator`, Renovate-tracked (`argocd`
  manager, docker datasource).
- `tenancy.mode: single`: controller-only, watches `openbao`, no provisioner.
  Fallback if a lifecycle feature (backup/upgrade Jobs) needs multi-tenancy:
  `tenancy.mode: multi` + an `OpenBaoTenant` CR for `openbao`.
- Controller auth to OpenBao via ServiceAccount JWTs (`controllerJWTMode: Target`
  on the cluster CR); no static tokens.

Upgrades via Renovate PR: read release notes before merging — pre-GA API changes
may require updating the `OpenBaoCluster` CR.
