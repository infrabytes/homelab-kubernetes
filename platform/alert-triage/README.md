# Alert sandbox

Three sandboxed [pi](https://github.com/earendil-works/pi) agents in namespace
`alert-triage`: two fed by the Grafana webhook, one by the Renovate gate.

**alert-triage** — every firing alert; investigates via read-only Grafana MCP +
read-only `kubectl`; posts a Discord verdict (what fired, actionable?, root cause
+ evidence, fix). Never changes anything.

**memory-rightsize** — the two memory rules; measures 14d of container memory,
decides on a request/limit bump, opens a PR
([Memory rightsize](#memory-rightsize)).

**breaking-change** — on `needs-review` for a minor/major PR and on a new head
of that held PR; Renovate self-updates automerge without analysis. Reads
upstream release notes, checks this repo for usage, updates one marked PR
comment ([Breaking-change review](#breaking-change-review)).

```
Grafana alertmanager ──webhook POST /grafana (Bearer)──► EventSource grafana-alerts
                                                              │ NATS JetStream
                                                              ▼
                                                         Sensor alert-triage
                                                              │ create
                                                              ▼
                                         SandboxClaim triage-<alert-fingerprint>
                                                              │ cold start from
                                                              ▼
                                SandboxTemplate alert-triage ─► Sandbox ─► Pod
                                                                            │
   gate (flap check + memory digest, no model) ──> loki (own records)      │
   pi -p (headless) ──MCP──► grafana-mcp (metrics/logs/alerts/dashboards)    │
                     ──kubectl──► kube-apiserver (cluster-viewer, read-only) │
                     ──curl──► Discord webhook (verdict, ≤1900 chars)        │
                                                                            ▼
                      pod Succeeded → Sandbox Finished → claim TTL → claim + Sandbox GC'd
```

## Files

| File | Role |
| --- | --- |
| `event-bus.yaml` | NATS JetStream bus for webhook events |
| `event-source.yaml` | webhook intake :12000 `/grafana`, bearer-guarded |
| `sensor.yaml` | firing notification → one `SandboxClaim` |
| `resource-quota.yaml` | max 5 claims (sandboxes) at a time, all three agents |
| `sandbox-template.yaml` | sandbox: pi + kubectl, read-only SA, managed egress policy |
| `warm-pool.yaml` | zero-replica pool supplying the template reference |
| `agent-config.yaml` | ConfigMap: `mcp.json`, triage contract (`APPEND_SYSTEM.md`), flap gate (`gate.mjs`), `entrypoint.sh`, `post.mjs` |
| `service-account.yaml`, `rbac.yaml` | sensor write (claims), agent read (`cluster-viewer`), `arc-runner` claim/log scope for the gate workflow |
| `gate.test.mjs`, `rightsize-gate.test.mjs` | node fixtures for both gates; `triage-gate-test` pre-commit hook |
| `secret-store.yaml`, `external-secret.yaml` | triage agent credentials from OpenBao |
| `memory-rightsize-sensor.yaml` | filters the two memory alertnames, one claim per alert |
| `memory-rightsize-sandbox-template.yaml` | rightsize sandbox: pi + git + kubectl, read-only SA |
| `memory-rightsize-warm-pool.yaml` | zero-replica pool for that template |
| `memory-rightsize-agent-config.yaml` | ConfigMap: `mcp.json`, rightsize contract, `gate.mjs`, `entrypoint.sh`, `post.mjs` |
| `memory-rightsize-secret-store.yaml`, `memory-rightsize-external-secret.yaml` | repository token, isolated from the triage store |
| `breaking-change-sandbox-template.yaml` | analysis sandbox: pi + git, no cluster identity, DNS and 443 only |
| `breaking-change-warm-pool.yaml` | zero-replica pool for that template |
| `breaking-change-agent-config.yaml` | ConfigMap: review contract + report-printing entrypoint |

Argo Events controller + CRDs live in
[`platform/argo-events/`](../argo-events/application.yaml): ArgoCD validates a
whole directory before applying, so the chart Application cannot share it with
the `EventBus`/`EventSource`/`Sensor` objects whose CRDs it installs.

## Credentials

OpenBao `secret/alert-triage` → ESO-owned `alert-triage-agent-creds`
ExternalSecret (refreshed hourly):

| Key | Used as |
| --- | --- |
| `llm_api_key` | `OPENCODE_API_KEY` (pi's built-in `opencode-go` provider) |
| `grafana_mcp_token` | `Authorization: Bearer …` for the Grafana MCP server |
| `discord_webhook_url` | the verdict destination |

Breaking-change sandbox reads only `llm_api_key` (no Grafana MCP token, Discord
URL or repo token); the workflow posts its report.

**Dedicated OpenCode Go key, not the host pi's.** Create in the OpenCode Console
(Account › Personal API keys, or a Service account under Settings › Service
accounts for its own usage/budget); `Models: Request` if Restricted. Swapping the
Secret value is the whole rotation (manifests read `OPENCODE_API_KEY`).

Seed all three (MCP token / Discord URL already in `infra/secrets.sops.yaml` as
`grafana_mcp_server_token` / `grafana_discord_webhook_url`); read the model key
from stdin (`read -rs`):

```sh
# after the PR merged and the openbao pod restarted (it creates the policy + role)
read -rs TRIAGE_KEY
bao kv put secret/alert-triage \
  llm_api_key="$TRIAGE_KEY" \
  grafana_mcp_token="$(sops -d --extract '["grafana_mcp_server_token"]' infra/secrets.sops.yaml)" \
  discord_webhook_url="$(sops -d --extract '["grafana_discord_webhook_url"]' infra/secrets.sops.yaml)"
```

Rotate just the model key (KV v2 patch — one key, new version):

```sh
read -rs TRIAGE_KEY
bao kv patch secret/alert-triage llm_api_key="$TRIAGE_KEY"
```

UI: `secret/` → `alert-triage` → Edit. ESO refreshes hourly (`refreshInterval:
1h`); sandboxes read the Secret only at start, so a running triage keeps its key
— no restart.

Policy `eso-alert-triage` (read-only on `secret/data/alert-triage`) and its k8s
auth role are Terraform-managed (`infra/openbao-config`), re-applied on every
OpenBao pod start; seed/rotate via admin session (OIDC SSO or root), never the
ESO identity.

Webhook bearer token (sent by the Grafana contact point) is Terraform-owned:
`alert_triage_webhook_token` in SOPS → Secret `alert-triage-webhook` here and a
key in `grafana-notification-secrets` (`observability`). The Grafana operator
doesn't watch that Secret: after rotating, touch the `GrafanaContactPoint` and
delete the eventsource pod.

Rightsize adds a fine-grained GitHub PAT (repo-only, `Contents: write`,
`Pull requests: write`) at `secret/memory-rightsize` → `GITHUB_TOKEN` via
`memory-rightsize-agent-creds`; triage cannot read it.

```sh
read -rs GH_PAT
bao kv put secret/memory-rightsize github_token="$GH_PAT"
```

Policy `eso-memory-rightsize` + role are in the same `openbao-config` unit, so a
fresh value lands after the next OpenBao pod restart. Rightsize uses the model
key from `secret/alert-triage`; rotating it rotates both agents.

Namespace `alert-triage` is Terraform-owned (`infra/addons`) like `observability`:
the webhook Secret must exist before ArgoCD first syncs this folder.

## Running a triage by hand

```sh
kubectl -n alert-triage create -f - <<'EOF'
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxClaim
metadata:
  name: triage-manual-1
spec:
  warmPoolRef:
    name: alert-triage
  lifecycle:
    ttlSecondsAfterFinished: 600
    shutdownPolicy: Delete
  env:
    - name: ALERT_NAME
      value: Manual smoke test
    - name: ALERT_JSON
      value: '{"status":"firing","alerts":[{"labels":{"alertname":"Manual smoke test"}}]}'
EOF

kubectl -n alert-triage get sandboxclaim,sandbox,pods
kubectl -n alert-triage logs -f sandbox/triage-manual-1   # pi's transcript + report
```

Verdict → Discord; full report in the pod log (Loki:
`{namespace="alert-triage"}`). Failed runs print `triage-failed: <reason>`.

## Memory rightsize

`Container memory above 90% of limit` and `Container OOMKilled` start a second
agent from the same webhook: `Sensor memory-rightsize` filters those alertnames;
the memory route in `grafana-notification-policy.yaml` groups per pod (one
notification = one container). Measures 14d of `container_memory_working_set_bytes`
via Grafana MCP, decides whether the working set justifies a bigger request/limit
or is a leak, and edits the owning manifest in a fresh repo checkout; the
sandbox pushes and opens the PR.

```
memory alert ──► eventsource ──► Sensor memory-rightsize ──► SandboxClaim
                                                                 │
   gate (per-workload dedupe, context digest) ──> loki           │
   pi -p (headless) ──MCP──► grafana-mcp (metrics)               │
                     ──kubectl──► kube-apiserver (read-only)     │
                     ──edit──► /work/repo                        ▼
                              entrypoint: allowlisted diff → commit → push → GitHub PR
                                          │
                                          └─► Discord note (PR link, or why it declined)
```

Model never runs git. Entrypoint commits only `platform/`, `apps/`, `charts/` and
fails on any other path — `infra/` especially, where a PR auto-applies via
Atlantis. Sizing follows house convention (request = p95 up to 64Mi, 32Mi floor;
limit = max(1.5x request, 1.25x peak); no CPU limits). Contract makes the agent
decline when the series climbs without a plateau — a bigger limit only buys time
on a leak.

Dedupe per workload, not per pod: replicas of one Deployment resolve to one
object; the gate suppresses when this namespace logged a `rightsize-record` for
that workload inside `RIGHTSIZE_COOLDOWN` (7d) or a `rightsize/*` PR is open.
Branches `rightsize/<namespace>-<workload>-<YYYYMMDD>`: first proposal of the day
wins, a rerun after merge gets a fresh branch. SKIP still posts to Discord and
records itself (suspected leaks stay visible).

Run manually (same claim, container spelled out):

```sh
kubectl -n alert-triage create -f - <<'EOF'
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxClaim
metadata:
  name: rightsize-manual-1
spec:
  warmPoolRef:
    name: memory-rightsize
  lifecycle:
    ttlSecondsAfterFinished: 600
    shutdownPolicy: Delete
  env:
    - name: ALERT_NAME
      value: Container memory above 90% of limit
    - name: ALERT_NS
      value: observability
    - name: ALERT_POD
      value: <pod>
    - name: ALERT_CONTAINER
      value: <container>
    - name: ALERT_JSON
      value: '{}'
EOF

kubectl -n alert-triage logs -f sandbox/rightsize-manual-1
```

## Breaking-change review

Renovate holds minor/major bumps (except its own stream) for human merge,
labeled `needs-review`. The label is the whole gate: nothing reads release notes,
and many dependencies only link a changelog. The sandbox answers what decides the
merge: does this break *this* repository.

```
PR label/new head ────────► breaking-change-analysis (homelab-runner)
                                          │ kubectl create
                                          ▼
                              SandboxClaim breaking-<pr>-<sha>
                                          │ cold start from
                                          ▼
                    SandboxTemplate breaking-change ─► Sandbox ─► Pod
                                                                     │
   pi -p ──curl──► api.github.com (PR body, changed files)           │
         ──curl──► upstream releases / changelog / compare diff      │
         ──grep──► /work/repo (shallow clone of main)                │
                              │ writes /work/report.md              │
                              ▼                                     ▼
            workflow reads the pod log → PR comment            claim deleted
```

Workflow owns the write: the sandbox has no GitHub token or cluster identity, so
a prompt-injected changelog can at worst produce a wrong report. Runner
(`arc-runner`) is limited to claims + pod logs here — `breaking-change-claim` in
`rbac.yaml`. Report replaces one marked comment:

```
VERDICT: IMPACT | NO_IMPACT | UNKNOWN
WHAT CHANGED: ...
AFFECTS US: file:line, what breaks, the evidence
WHAT TO DO: the key and its new value, or "approve and merge" and why
```

`NO_IMPACT` must name what was searched; an unreadable changelog forces
`UNKNOWN`, never a guess. Failures post a workflow-log link instead — including
an uncreatable claim or a run past its six-minute wait — so a red gate is never
unexplained.

One claim per PR *and* head SHA. Label events queue so near-simultaneous labels
can't cancel the needed run. A new head cancels only that PR's analysis; before
replacing, the workflow deletes the previous claim so a cancelled runner can't
keep calling the model. The marked comment is patched only if the PR head still
matches the report, so a stale run can't overwrite a newer verdict. Claim deleted
when the job ends; new-head cleanup and TTL are backstops for a cancelled job.

Run manually:

```sh
kubectl -n alert-triage create -f - <<'EOF'
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxClaim
metadata:
  name: breaking-manual-1
spec:
  warmPoolRef:
    name: breaking-change
  lifecycle:
    ttlSecondsAfterFinished: 600
    shutdownPolicy: Delete
  env:
    - name: GITHUB_REPO
      value: infrabytes/homelab-kubernetes
    - name: PR_NUMBER
      value: "455"
    - name: REVIEW_REASON
      value: held for review (needs-review label)
EOF

kubectl -n alert-triage logs -f breaking-manual-1
```

## Behaviour and guardrails

- **Flap gate** — before any model call, `gate.mjs` reads this namespace's Loki
  stream for a same-fingerprint `triage-record` inside `TRIAGE_COOLDOWN` (2h).
  After `NOISE`/`NO_ACTION`, one `triage-skip …` line is logged and the pod exits
  0 without installing pi or calling a model (~4s, no tokens). `ACTIONABLE`
  re-arms the agent to re-check the fix, earlier report attached. Fails **open**:
  Loki unreachable still runs analysis (`triage-gate-degraded`).
- **Memory** — each run logs one `triage-record` (fingerprint, alert, verdict,
  confidence, one-line cause, pod). The gate feeds the newest 6h of records (all
  alerts), cluster warning/rollout events and ArgoCD syncs in that window into the
  prompt (recurrence, preceding deploy, related alerts). A recurrence also gets
  the previous report of the same claim (same pod name). Logs are the store: no
  DB, no extra CRs; Loki's 2160h retention is the horizon.
- **Name dedupe** — claim `triage-<first 8 of alert fingerprint>`: a second
  notification while it exists fails `AlreadyExists` and is only logged. Covers
  the minutes a run takes; the flap gate covers the hours after.
- **Concurrency** — `ResourceQuota` caps claims at 5 across all three agents;
  excess is rejected (sensor/workflow log), never queued. Claim TTL (5 min after
  pod finish) frees the slot.
- **Time** — `activeDeadlineSeconds: 1200` kills a stuck run; the pod reports
  Failed and TTL still collects the claim.
- **Knobs** (env on `sandbox-template.yaml`): `TRIAGE_COOLDOWN` (2h),
  `TRIAGE_MEMORY_WINDOW` (6h).
- **Resolved notifications** filtered in the sensor (`body.status == firing`).
- **Read-only** — agent SA binds aggregated `cluster-viewer` plus namespaced read
  on ArgoCD `applications` (`argocd`), uncovered by aggregation and needed by the
  memory digest; Grafana MCP runs `--disable-write --disable-api` with a Viewer
  service account.
- **Cold start** on the analysis path ~40-60s (image pull + pinned pi release
  installed by `entrypoint.sh`); a suppressed flap costs only pod start (~4s). A
  `SandboxWarmPool` `replicas: 1` or prebuilt image would remove the rest.

Which alerts triage: the Grafana notification policy routes every alert to Discord
and the `Triage` contact point. Opt out via a label + matcher on the `Triage`
route, or silence it.

## Sizing

New workload (2026-10-18): initial requests, re-measured two weeks after cutover
per the repo sizing convention; limits memory-only (no CPU limits).
Breaking-change sandbox: same provisional estimate from 2026-10-25.

## Wiring gotchas

- **Notification policy needs `continue: true`.** Alertmanager stops at the first
  matching sibling route, so the Discord catch-all in
  `platform/observability/grafana-notification-policy.yaml` must continue the
  walk; otherwise triage silently never fires (Discord still works).
- **`EventBus.spec.jetstream.streamConfig.replicas` must stay 1.** The controller
  merges chart `configs.jetstream.streamConfig` defaults into the bus on first
  reconcile, so it's pinned on the CR too. A single (non-clustered) NATS node
  rejects a multi-replica stream; EventSource/Sensor crash-loop with
  `nats: replicas > 1 not supported in non-clustered mode`.
- **Webhook events are nested.** EventSource publishes
  `{"header": …, "body": <payload>, "metadata": …}`; the sensor filter uses
  `body.status`, triggers use `.Input.body.alerts`.
- **Chart eventbus config changes need a controller restart.** Adaptor
  deployments come from EventBus status; after stream settings change,
  `kubectl -n alert-triage rollout restart deploy/argo-events-controller-manager`
  regenerates them (pod deletes keep the old env).
- **Grafana contact point needs the eventsource Service.** URL
  `grafana-alerts-eventsource-svc.alert-triage.svc.cluster.local:12000/grafana`,
  created by the EventSource CR — a missing EventBus (`eventBusName`) leaves the
  Service absent and deliveries fail.
- **`pod`/`container` are structured metadata in this Loki**, returned with the
  stream but unusable as selectors: query with a pipeline filter
  `{namespace="alert-triage"} | pod="triage-<fp>"`, not `{namespace=…, pod=…}`
  (the gate's prior-report lookup depends on it).

## Known gaps

- Eventing pods have no network policies yet (phase-2 work in
  `docs/network-policies.md`); sandbox pods have each template's managed policy.
- No "Alert triage" dashboard panel yet; only pod logs and the failed-run rule.
- Prompt injection via alert annotations is theoretically possible
  (labels/annotations reach the model); blast radius is bounded by read-only RBAC
  and, for rightsize, an allowlisted diff — keep annotations factual.
- Two replicas of one workload alerting in the same minute can race the rightsize
  gate: same branch, second push/PR rejected at the cost of a Discord note; the
  7-day record prevents the slow repeat.
