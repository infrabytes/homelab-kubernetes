# grafana-cloud-config (Grafana Cloud watchdog)

Manages the **out-of-cluster watchdog** on Grafana Cloud Free with the [grafana/grafana](https://registry.terraform.io/providers/grafana/grafana/latest) provider. Cluster metrics/logs live in the local stack (`platform/observability`); this unit keeps only what must survive the cluster dying:

- the **Talos folder** and **PVE-maintenance** / **Windrunner Host Maintenance** dashboards;
- the **`proxmox-maintenance` rules** (fed by `ansible/proxmox-node-updates.yml` → Cloud Loki), **`windrunner-maintenance` rules** (fed by `ansible/windrunner-node-updates.yml` → Cloud Loki) and **`watchdog` rule** ("Cluster heartbeat missing", fed by `platform/observability/heartbeat-cronjob.yaml`).

A dead-man switch, not a monitoring stack: keep it small and every rule's data source something the cluster cannot deliver itself. Heartbeat catches a dead cluster; maintenance rules catch dead automation.

The **Discord contact point (`GrafanaBot`) and its notification policy are hand-configured** in the stack; watchdog rules notify through them unchanged. Adopt them via the import workflow to manage them (a `grafana_contact_point` + `grafana_notification_policy` pair; the webhook URL isn't readable back and must come from SOPS).

Order-independent unit: the provider talks to the Grafana Cloud API, not the cluster, so `apply --all` runs it in parallel.

## Requirements

- Entries in `infra/secrets.sops.yaml` (edit with `sops`):
  - `grafana_cloud_stack_url`: stack base URL, e.g. `https://<stack-slug>.grafana.net/`
  - `grafana_cloud_stack_sa_token`: stack **service-account token with Admin role** (Grafana Cloud → stack → Administration → Service accounts). Admin covers dashboards/folders/alerting; a tighter token scoped `grafana-dashboards-read-write`, `alerting:read/write`, `datasources:read` also works.
  - `grafana_cloud_loki_username` / `grafana_cloud_loki_token` are **not** used here: they belong to the heartbeat CronJob and Ansible playbook (addons materializes them into the `alloy-secrets` Secret).
- `infra/env.hcl` maps the two stack values into `locals.grafana_cloud`, wired by `terragrunt.hcl` (`inputs = local.env.locals.grafana_cloud`).

## Adopting existing (hand-configured) resources

1. Export any existing dashboard from the UI (Share → Export → Download JSON) into `dashboards/<name>.json`, keeping the original `uid`; note the folder UIDs, alert-rule group names and contact point names.
2. Write matching resources in `main.tf` (same uids, rule-group names, contact point names).
3. Import into state (config must exist first):

   ```sh
   cd infra/grafana-cloud-config
   terragrunt import 'grafana_folder.<name>' "<uid>"
   terragrunt import 'grafana_dashboard.<name>' "<uid>"
   terragrunt import 'grafana_contact_point.<name>' "<name>"
   terragrunt import 'grafana_rule_group.<name>' "<folderUID>:<groupName>"
   terragrunt import 'grafana_notification_policy.root' "policy"
   terragrunt import 'grafana_organization_preferences.main' "<orgID>"
   ```

4. Gate: `terragrunt plan` must show **zero changes** before the first apply; any diff is a decision: keep live state (adopt config to match) or accept config (apply overwrites UI state).

## Adding a rule

Add a `grafana_rule_group` (see `main.tf`). Loki rules read the auto-provisioned managed Loki datasource (`grafanacloud-<stack-slug>-logs`, read-only via `data.grafana_data_source.loki.uid`) with `query_type = "range"`, 900s window, a `reduce` expression (`reducer = "last"`) and a threshold; `no_data_state = "Alerting"` makes a dead-man rule fire when data disappears (any other state turns silence into no alert). Prometheus rules would resolve `grafanacloud-<stack-slug>-prom` similarly and must use `bool` comparisons (`up == bool 0`); a plain comparison keeps the sample value instead of yielding 1, so the threshold never fires.

## Caveats

- Resources created here are **provisioned** in the Grafana UI: stop hand-editing or `terragrunt plan` reports drift.
- `grafana_notification_policy` **replaces the entire policy tree** on apply and must contain the full routing (root + nested policies); deliberately not managed here yet.
- Free tier: one stack only; SLOs and stack-level settings are out of scope (need a cloud access-policy token and `grafana.cloud` provider block).
- Chart-shipped dashboards render into the local instance (`platform/observability/dashboards/`), not Cloud.
