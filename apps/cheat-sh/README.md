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

The `ghcr-pull` Secret is staged in the `cheat-sh` namespace outside Git.
