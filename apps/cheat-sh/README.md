# cheat.sh

LAN/tailnet-only at `https://cheat.icaninto.space`. Image holds the cheat sheets;
no Redis, no persistent storage.

## Image updates

Deployment pins an immutable, manually chosen tag. On any upstream or Dockerfile
change:

1. Check out the target `chubin/cheat.sh` commit; copy this directory's
   `Dockerfile` into its root.
2. Build and push a **new** tag, e.g. `ghcr.io/infrabytes/cheat.sh:<upstream-sha>-r2`.
3. Bump `deployment.yaml` in the same PR; never reuse a tag for different content.

## Registry credential

ESO reconciles `ghcr-pull` from `secret/cheat-sh:ghcr_dockerconfigjson` via
namespaced store `openbao-cheat-sh` and role `eso-cheat-sh` (read-only on that
record). Value lives only in `infra/openbao-kv.sops.yaml`. Copy the operator CA
into the namespace per the `platform/openbao` runbook.
