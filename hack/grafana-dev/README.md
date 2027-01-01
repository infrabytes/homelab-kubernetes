# Grafana dev sandbox

Disposable Grafana on `http://127.0.0.1:33000` for authoring dashboards against
real data before exporting into the repo's ConfigMap-backed `GrafanaDashboard`
CRs. Prod parity: image tag from live `grafana-deployment`; datasources mirror
prod names/UIDs (`victoriametrics` default, `loki`) pointed at port-forwarded
VictoriaMetrics/Loki; all ConfigMap-backed dashboards preloaded.

Needs: docker daemon, admin kubeconfig (`KUBECONFIG`, else
`infra/cluster/artifacts/kubeconfig`), PyYAML, kubectl, curl.

## Commands

| Command | What it does |
|---|---|
| `./run.sh` | Starts the sandbox: resolves the image, forwards VictoriaMetrics/Loki, regenerates provisioning + dashboards, runs the container, waits for health. |
| `./sync-dashboards.py` | Refreshes `generated/dashboards/` from the cluster's ConfigMap-backed CRs (run.sh does this on start). |
| `./export-dashboard.py <uid> <yaml>` | Fetches the dashboard's JSON from the sandbox and writes it back into its ConfigMap, flipping `resyncPeriod` (`1h`↔`59m`) so grafana-operator re-reads it. |
| `./stop.sh` | Removes the container and only the port-forwards it started. |

Env overrides: `GRAFANA_DEV_HTTP_PORT` (33000), `GRAFANA_DEV_VM_PORT` (18428),
`GRAFANA_DEV_LOKI_PORT` (13100), `GRAFANA_DEV_IMAGE`, `GRAFANA_DEV_CONTAINER`,
`GRAFANA_DEV_URL`, `KUBECONFIG`.

`run.sh` refuses a taken port — other sessions' forwards live on the defaults
(18428, 13000) and are never co-opted; pick other ports or stop the owner.
`stop.sh` never touches forwards it did not start.

## Authoring loop

1. `./run.sh`, browse `http://127.0.0.1:33000` (anonymous admin; Pi can drive it
   with `pi-browser-use`).
2. Edit/create a dashboard in the UI; provisioned ones stay editable while the
   file on disk is unchanged.
3. `./export-dashboard.py <uid> <dashboards-file.yaml>` writes the sandbox
   version back: diff = ConfigMap block + `resyncPeriod` flip. First export of an
   older dashboard rewrites the JSON in current Grafana key order (stored files
   came from an older schema) — review that block once; later exports carry only
   real changes.
4. Branch, PR, merge; grafana-operator reconciles it into prod.

Only ConfigMap-backed dashboards export: `url`/`grafanaCom`/`oci` CRs are skipped
by `sync-dashboards.py` and rejected by `export-dashboard.py`.

## Generated state

`generated/` is disposable (gitignored): `provisioning/` (datasources + provider),
`dashboards/` (`generated/dashboards/<folder>/<name>.json`), `forwards/`
(pidfiles/logs of owned forwards). Delete for a clean slate; `run.sh` rebuilds.

Read-path only against the cluster: never writes to VictoriaMetrics, Loki or any
Kubernetes object.
