# OpenBao operator 0.7 API-group migration (0.6.3 → 0.7.0)

Operator 0.7.0 serves `OpenBaoCluster`/`OpenBaoTenant`/`OpenBaoRestore` as
`kubebao.org/v1alpha1` and no longer reconciles `openbao.org`; an in-place chart
upgrade leaves OpenBao running without an operator. This live migration uses the
0.7.0 `api-migration` binary. Runbook for the Argo CD route, how the chart
installs here ([platform/openbao-operator](../openbao-operator/)).

Source: <https://docs.kubebao.org/docs/operate/api-group-migration/argocd/>
(0.7.0 guide; keep in sync when touching the migration — 0.8.0 removes the tool).

State (2026-11-24): **executed against the live cluster**. `plan` → `migrate`
(stopped/held checkpoints rendered with helm, applied with
`kubectl apply --server-side --force-conflicts`; CRD dir also missing from
`helm template`) → `commit` → `convert --write` on this CR; PRs #707 (converted
CR) and #703 (chart 0.7.0, OpenBao 2.7.3) merged while children suspended, then
Argo CD healed the 2.7.3 upgrade and the GitOps freeze was reverted. Old CRDs
deleted; `.kubeconform/openbao.org` removed in the same commit. Rehearsed in kind
first; all gotchas below fired live too.

Kind-rehearsal gotchas:

- `helm upgrade` does **not** install chart `crds/`; run
  `kubectl apply --server-side -f <chart>/crds/` explicitly at the `stopped`
  checkpoint, whatever the install route.
- The tool sets operator Deployment `.spec.replicas` as field manager
  `kubebao-api-migration`; later checkpoint applies (helm, Argo CD, kubectl)
  conflict. Apply the rendered Deployment with
  `kubectl apply --server-side --force-conflicts` so the destination manager
  reclaims ownership.
- Checkpoint values: `migration-state/checkpoints/<state>-values.yaml`
  (e.g. `held` = `controller.apiMigrationHold: true, replicas: 1`).

## What moves where

| Piece | Before | After |
| --- | --- | --- |
| Chart pin, `platform/openbao-operator/application.yaml` | 0.6.3 | 0.7.0 (Renovate PR) |
| CR apiVersion, `platform/openbao/openbaocluster.yaml` | `openbao.org/v1alpha1` | `kubebao.org/v1alpha1` (`api-migration convert --write`) |
| kubeconform schemas | `.kubeconform/openbao.org/` | `.kubeconform/kubebao.org/` (vendored in this branch) |
| OpenBao server | 2.7.2 | stays 2.7.2 through the migration, rolls to 2.7.3 after (the CR `spec.version` bump in the Renovate PR) |

Labels/annotations/finalizers keep `openbao.org/` prefixes after conversion.
Terraform (`infra/openbao-config`) talks HTTP, not CRD API: untouched.

## Preflight

- Operator 0.6.3 (`kubectl -n openbao-operator-system get deploy -o
  jsonpath='{.items[*].spec.template.spec.containers[0].image}'`), one controller
  replica (chart default), admission policies on.
- No in-flight operation: no `openbao.org/trigger-backup` annotation, no pending
  `OpenBaoRestore`, CR `Available` at current generation:
  `kubectl -n openbao get openbaoclusters.openbao.org openbao -o yaml`.
- Argo CD `openbao` and `openbao-operator` Synced/Healthy; nothing else touching
  `platform/openbao*` mid-flight (check Renovate PRs).
- Optional rollback insurance: log in as `sso-admin`, mint a token for `plan`'s
  Raft snapshot (`bao login -method=oidc && bao token create -policy=openbao-admin
  -ttl=2h`), save to a `0600` file; without it the migration works, without a
  snapshot.
- Admin kubeconfig + `kubectl`, verify context:

  ```sh
  export KUBECONFIG=infra/cluster/artifacts/kubeconfig
  kubectl config current-context
  ```

## Prepare Git before touching the cluster

Branch off `main` (e.g. `feat/openbao-operator-0.7-migration`). Prepared commits,
**none merged before commit**:

1. Runbook + `.kubeconform/kubebao.org/` schemas (already on the branch).
2. Renovate PR #703 (chart 0.6.3→0.7.0, OpenBao 2.7.2→2.7.3, pi 1.5.2→1.6.0)
   stays open, merged only after `commit`. Safe parts (pi, 2.7.3) could merge
   earlier, but keeping the PR whole avoids recreating mid-migration.
3. CR conversion (`api-migration convert --write platform/openbao/openbaocluster.yaml`)
   after `commit`, as its own commit.

## Suspend GitOps sync

Outermost inward. The `bootstrap` ApplicationSet template re-renders
`spec.syncPolicy` onto `appset-platform` each reconcile; stop it owning that
field first (Terraform-owned; revert after migration):

```sh
kubectl -n argocd patch applicationset bootstrap --type=merge \
  -p '{"spec":{"ignoreApplicationDifferences":[{"jqExpressions":["/spec/syncPolicy"]}]}}'
argocd app set appset-platform --sync-policy none || argocd app set platform --sync-policy none
argocd app set openbao --sync-policy none
argocd app set openbao-operator --sync-policy none
```

Confirm no controller re-enables automation while the migration runs
(`argocd app list` whenever you return to the shell).

## Run the migration

Same binary and state directory for `plan`, `migrate`, `commit`, `rollback` and
retries. `--timeout` is not saved in the plan: export it once and keep it in every
shell.

```sh
gh release download 0.7.0 --repo kubebao/openbao-operator --pattern api-migration-linux-amd64
gh attestation verify api-migration-linux-amd64 --repo kubebao/openbao-operator \
  --signer-workflow kubebao/openbao-operator/.github/workflows/release.yml \
  --source-ref refs/tags/0.7.0
chmod +x api-migration-linux-amd64 && mv api-migration-linux-amd64 api-migration
./api-migration version   # must print 0.7.0

cat > config.json <<EOF
{
  "kubeconfig": "$KUBECONFIG",
  "operatorNamespace": "openbao-operator-system",
  "sourceVersion": "0.6.3"
}
EOF
export MIGRATION_TIMEOUT=90m
./api-migration plan --config config.json --state migration-state
```

Review plan output (context, releases, affected objects, snapshot coverage), then:

```sh
./api-migration migrate --state migration-state --timeout "$MIGRATION_TIMEOUT"
```

Exit status 4 = checkpoint waiting. Read the printed
`migration-state/checkpoints/<state>.md`; apply **only the named operator
resources, never pruning**:

- `stopped` (during `migrate`): staged commit bumps the operator chart to 0.7.0
  with `controller.replicas: 0` over the checkpoint values. Chart CRDs don't come
  through a `--resource`-filtered sync — apply first:

  ```sh
  helm pull oci://ghcr.io/kubebao/charts/openbao-operator --version 0.7.0
  tar -xzf openbao-operator-0.7.0.tgz
  kubectl apply --server-side -f openbao-operator/crds/
  argocd app sync openbao-operator --resource <selectors from the checkpoint file>
  ```

  Do NOT sync the `openbao` Application: Git still describes the source API group
  and a full sync would recreate retired resources.
- `held` (still during `migrate`): staged commit sets `controller.replicas: 1`
  plus migration-hold values from `checkpoints/held-values.yaml`; same
  `--resource` sync.

Rerun after each checkpoint. When `migrate` finishes:

```sh
./api-migration status --state migration-state
kubectl get openbaoclusters.kubebao.org -A
```

Require `Phase: Verified`, operations hold `true`. OpenBao pods roll once to the
0.7.0 template (3 voters, quorum kept; clients may see errors a few seconds per
pod). Then commit — the first accepted source deletion permanently closes
rollback:

```sh
./api-migration commit --state migration-state --timeout "$MIGRATION_TIMEOUT"
```

`normal` checkpoint: staged commit removes the hold and replicas overrides (exact
0.7.0 chart values), `--resource` sync of named Deployments, rerun `commit`.
Require `Phase: Complete`, hold `false`.

## Convert Git and hand back to Argo CD

```sh
./api-migration convert --write platform/openbao/openbaocluster.yaml
git diff platform/openbao/   # apiVersion + kubebao.org-only changes; openbao.org/ labels stay
```

Merge order, children still suspended:

1. This branch (CR conversion + `kubebao.org` schemas).
2. Renovate PR #703 (chart 0.7.0, OpenBao 2.7.3, pi 1.6.0); rebase onto the
   converted CR if it conflicts.
3. Revert the `bootstrap` ApplicationSet patch (Terraform owns it; changes go
   through Atlantis).

Then parent inward without pruning: imported CRs lack source tracking metadata,
so Argo CD shows OutOfSync until first sync adds it.

```sh
argocd app sync appset-platform || argocd app sync platform   # parent
argocd app sync openbao-operator
argocd app sync openbao
```

After the CR bump merges, the operator rolls OpenBao pods again (2.7.2 → 2.7.3).
Wait until
`kubectl -n openbao get openbaoclusters.kubebao.org openbao -o jsonpath='{.status.phase}'`
returns `Available` on 2.7.3 before restoring automation:

```sh
argocd app set openbao --sync-policy automated
argocd app set openbao-operator --sync-policy automated
argocd app set appset-platform --sync-policy automated || argocd app set platform --sync-policy automated
```

## Cleanup

Only after every `openbao.org` resource is gone:

```sh
kubectl get openbaoclusters.openbao.org,openbaotenants.openbao.org,openbaorestores.openbao.org -A   # must be empty
kubectl delete crd openbaoclusters.openbao.org openbaotenants.openbao.org openbaorestores.openbao.org
```

Follow-up commit removes `.kubeconform/openbao.org/`. Keep `migration-state/`
private (plan, values, Raft snapshots); revoke the token minted for `plan`.

## Rollback

While the rollback window is open (`status` shows it, before any source
deletion): keep everything suspended, push a git revert of any staged checkpoint
commits, then

```sh
./api-migration rollback --state migration-state --timeout "$MIGRATION_TIMEOUT"
```

`source` checkpoint: sync only named resources at original 0.6.3 values, rerun.
Require `Phase: RolledBack`, follow `migration-state/after-rollback.md`, restore
`openbao.org/v1alpha1` in Git (plain revert), hand back staged as with commit.
`kubebao.org` CRDs stay installed.
