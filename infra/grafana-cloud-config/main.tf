# Grafana Cloud watchdog: maintenance + heartbeat rules only, out of the cluster.
# Order-independent (Grafana Cloud API); Discord contact point/policy are hand-configured, see README.

locals {
  stack_slug = regex("^https://([a-z0-9-]+)\\.grafana\\.net/?$", var.grafana_cloud_stack_url)[0]
}

# Auto-provisioned managed Loki datasource (cannot be managed in TF).
data "grafana_data_source" "loki" {
  name = "grafanacloud-${local.stack_slug}-logs"
}

# Rule groups need a folder; dashboards are adopted into it.
resource "grafana_folder" "talos" {
  title = "Talos"
  uid   = "talos"
}

# PVE maintenance results pushed by ansible/proxmox-node-updates.yml; $${DS_LOKI} filled at apply time.
resource "grafana_dashboard" "proxmox_maintenance" {
  folder = grafana_folder.talos.id
  config_json = replace(
    file("${path.module}/dashboards/proxmox-maintenance.json"),
    "$${DS_LOKI}",
    data.grafana_data_source.loki.uid,
  )
}

# windrunner + NAS maintenance results pushed by ansible/windrunner-node-updates.yml.
resource "grafana_dashboard" "windrunner_maintenance" {
  folder = grafana_folder.talos.id
  config_json = replace(
    file("${path.module}/dashboards/windrunner-maintenance.json"),
    "$${DS_LOKI}",
    data.grafana_data_source.loki.uid,
  )
}

# Dead-man switch: heartbeat CronJob pushes every 5m; 15m silence means the cluster is gone.
resource "grafana_rule_group" "watchdog" {
  name             = "watchdog"
  folder_uid       = grafana_folder.talos.uid
  interval_seconds = 60

  rule {
    name           = "Cluster heartbeat missing"
    for            = "0s"
    condition      = "threshold"
    no_data_state  = "Alerting"
    exec_err_state = "Error"

    annotations = {
      summary = "No cluster heartbeat in 15 minutes — the cluster is down or its heartbeat CronJob stopped pushing"
    }
    labels = {
      severity = "critical"
    }

    data {
      ref_id         = "query"
      datasource_uid = data.grafana_data_source.loki.uid
      query_type     = "range"
      relative_time_range {
        from = 900
        to   = 0
      }
      model = jsonencode({
        datasource = {
          type = "loki"
          uid  = data.grafana_data_source.loki.uid
        }
        expr          = "sum(count_over_time({job=\"cluster-heartbeat\"} |= \"alive\" [15m]))"
        queryType     = "range"
        refId         = "query"
      })
    }
    data {
      ref_id         = "reduce"
      datasource_uid = "__expr__"
      query_type     = ""
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        conditions = []
        datasource = {
          type = "__expr__"
          uid  = "__expr__"
        }
        expression    = "query"
        intervalMs    = 1000
        maxDataPoints = 43200
        reducer       = "last"
        refId         = "reduce"
        type          = "reduce"
      })
    }
    data {
      ref_id         = "threshold"
      datasource_uid = "__expr__"
      query_type     = "threshold"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        conditions = [{
          evaluator = {
            params = [1]
            type   = "lt"
          }
        }]
        datasource = {
          type = "__expr__"
          uid  = "__expr__"
        }
        expression    = "reduce"
        intervalMs    = 1000
        maxDataPoints = 43200
        refId         = "threshold"
        type          = "threshold"
      })
    }
  }
}
