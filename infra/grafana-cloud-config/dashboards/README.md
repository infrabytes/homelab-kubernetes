# Dashboard JSON exports

Raw JSON for the hand-authored dashboards this unit owns. Chart-shipped dashboards are rendered into the local stack by grafana-operator (`platform/observability/dashboards`), not from here.

Keep the dashboard's existing `uid`: the matching `grafana_dashboard` resource in `../main.tf` must reference it, or Terraform creates a duplicate. Keep the `id`/`version` fields as exported (the provider accepts them) and edit the JSON directly; `terragrunt apply` pushes the change.

## Moved out

The hand-authored **Network Policies** dashboard lives in `platform/observability/dashboards/network-policies.yaml` (a ConfigMap + a `GrafanaDashboard` CR); its `${DS_PROM}` placeholder is substituted with the `victoriametrics` uid there. The Cloud copy is deleted.
