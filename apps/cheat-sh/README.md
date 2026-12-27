# cheat.sh

LAN/tailnet-only at `https://cheat.icaninto.space`. The image contains the
cheat sheets; Redis and persistent storage are not used.

## Image updates

The Deployment uses an immutable, manually selected tag. For every upstream or
Dockerfile change:

1. Check out the desired `chubin/cheat.sh` commit and copy this directory's
   `Dockerfile` into its root.
2. Build and push a **new** tag, for example
   `ghcr.io/infrabytes/cheat.sh:<upstream-sha>-r2`.
3. Update `deployment.yaml` to that tag in the same PR. Never reuse a tag for
   different content.

## Registry credential

ESO reconciles `ghcr-pull` from `secret/cheat-sh:ghcr_dockerconfigjson` through
the namespaced `openbao-cheat-sh` store and the `eso-cheat-sh` role, which can
read only that record. The value lives only in `infra/openbao-kv.sops.yaml`.
The public OpenBao operator CA is copied into the namespace using the
`platform/openbao` runbook.
