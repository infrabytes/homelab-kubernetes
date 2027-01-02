resource "terraform_data" "argocd_admin_password_bcrypt" {
  input = bcrypt(var.argocd_admin_password)

  lifecycle {
    ignore_changes = [input]
  }
}

resource "helm_release" "argo_cd" {
  name             = "argo-cd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = "10.20.15"
  namespace        = "argocd"
  create_namespace = true
  wait             = true

  values = [
    yamlencode({
      fullnameOverride = "argocd"
      # Cluster DNS does not know the LAN-only issuer; pin it to the VIP.
      global = {
        hostAliases = [
          {
            ip        = "192.168.0.200"
            hostnames = ["authentik.icaninto.space"]
          }
        ]
      }
      server = {
        service = { type = "ClusterIP" }
        ingress = { enabled = false }
        metrics = { enabled = true }
        # 2026-09-16..10-22 (36d retained): p95 124.9Mi → 128Mi; limit max(1.5x, 1.25x peak 203.3Mi) = 256Mi.
        resources = {
          requests = { cpu = "10m", memory = "128Mi" }
          limits   = { memory = "256Mi" }
        }
      }
      applicationSet = {
        enabled = true
        metrics = { enabled = true }
        # 2026-09-16..10-22 (36d retained): p95 132.8Mi → 192Mi; limit 1.25x peak 255.7Mi = 320Mi.
        resources = {
          requests = { cpu = "10m", memory = "192Mi" }
          limits   = { memory = "320Mi" }
        }
      }
      # Metrics Services for the k8s-monitoring ServiceMonitors.
      controller = {
        metrics = { enabled = true }
        # 2026-09-16..10-22 (36d retained): cpu p95 136m, memory p95 704.4Mi, ~840Mi once 44 apps synced → 1Gi request.
        # Limit cannot be derived from history (series censored by it): 1152Mi OOM 2026-10-24, 2Gi OOM 2026-10-25 on the 44-app resync
        # (30s scrape peaked 2047Mi; the real spike falls between scrapes). 3Gi is a dated escalation; re-measure 2026-11-08.
        resources = {
          requests = { cpu = "140m", memory = "1Gi" }
          limits   = { memory = "3Gi" }
        }
      }
      repoServer = {
        metrics = { enabled = true }
        # 2026-09-16..10-22 (36d retained): cpu p95 88m → 90m, memory p95 136.7Mi → 192Mi; limit 1.25x peak 518.6Mi = 704Mi.
        resources = {
          requests = { cpu = "90m", memory = "192Mi" }
          limits   = { memory = "704Mi" }
        }
      }
      # Embedded Dex off: ArgoCD logs in via Authentik directly; dex.config makes its verifier rewrite the JWKS fetch to Dex (upstream bug).
      dex = { enabled = false }
      notifications = {
        # 2026-09-16..10-22 (36d retained): page-cache-heavy p95 58.1Mi, peak 63.7Mi → 128Mi/192Mi.
        resources = {
          requests = { cpu = "10m", memory = "128Mi" }
          limits   = { memory = "192Mi" }
        }
      }
      redis = {
        resources = {
          requests = { cpu = "10m", memory = "64Mi" }
          limits   = { memory = "96Mi" }
        }
      }
      configs = {
        params = {
          "server.insecure" = true
        }
        cm = merge(
          {
            url = "https://argocd.icaninto.space"
            # Local SA for the Terraform argocd provider (apiKey only, no login).
            "accounts.tf-bot" = "apiKey"
            # Cap unauthenticated webhook bodies (default 50MB; GitHub events stay <1MB).
            "webhook.maxPayloadSizeMB" = "1"
          },
          # SSO-only login once the tf-bot token exists.
          var.argocd_tf_token != "" ? {
            "admin.enabled" = "false"
          } : {},
          # Direct Authentik OIDC (no Dex); issuer keeps its trailing slash, secret from argocd-secret.
          {
            "oidc.config" = <<-EOT
              name: Authentik
              issuer: https://authentik.icaninto.space/application/o/argocd/
              clientID: argocd
              clientSecret: $oidc.clientSecret
              requestedScopes: ["openid", "profile", "email"]
              enablePKCEAuthentication: true
            EOT
          },
        )
        secret = {
          createSecret                   = true
          argocdServerAdminPassword      = terraform_data.argocd_admin_password_bcrypt.output
          argocdServerAdminPasswordMtime = "2026-08-08T00:00:00Z"
          # Webhook secret optional until set (enables X-Hub-Signature-256); OIDC secret required.
          extra = merge(
            var.argocd_webhook_secret != "" ? {
              "webhook.github.secret" = var.argocd_webhook_secret
            } : {},
            {
              "oidc.clientSecret" = var.authentik_argocd_client_secret
            }
          )
        }
        # RBAC from env.hcl; the tf-bot policy line is always prepended (provider auth must survive edits).
        rbac = var.argocd_rbac != null ? {
          "policy.default" = var.argocd_rbac.policy_default
          "policy.csv"     = join("\n", compact(concat(["p, tf-bot, *, *, *, allow"], var.argocd_rbac.policy_csv)))
          scopes           = var.argocd_rbac.scopes
        } : {}
        repositories = var.github_pat != "" ? [
          {
            name     = "homelab-kubernetes"
            url      = var.gitops_repo_url
            username = "git"
            password = var.github_pat
          }
        ] : []
      }
    })
  ]
}

resource "kubernetes_namespace_v1" "cert_manager" {
  metadata { name = "cert-manager" }
}

resource "kubernetes_secret_v1" "cert_manager_cloudflare" {
  metadata {
    name      = "cloudflare-api-token"
    namespace = kubernetes_namespace_v1.cert_manager.metadata[0].name
  }
  data = {
    "cloudflare-api-token" = var.cloudflare_api_token
  }
}

resource "kubernetes_namespace_v1" "external_dns" {
  metadata { name = "external-dns" }
}

resource "kubernetes_secret_v1" "external_dns_cloudflare" {
  metadata {
    name      = "cloudflare-api-token"
    namespace = kubernetes_namespace_v1.external_dns.metadata[0].name
  }
  data = {
    "cloudflare-api-token" = var.cloudflare_api_token
  }
}

resource "kubernetes_namespace_v1" "openbao" {
  metadata { name = "openbao" }
}

# OIDC creds for OpenBao's oidc auth; OpenBaoCluster self-init reads it via dataFrom.
resource "kubernetes_secret_v1" "openbao_oidc" {
  metadata {
    name      = "openbao-oidc"
    namespace = kubernetes_namespace_v1.openbao.metadata[0].name
  }
  data = {
    "client-id"     = "openbao"
    "client-secret" = var.openbao_oidc_client_secret
  }
}

resource "kubernetes_namespace_v1" "headlamp" {
  metadata { name = "headlamp" }
}

# Headlamp's envFrom source (config.oidc.externalSecret in platform/headlamp/application.yaml).
resource "kubernetes_secret_v1" "headlamp_oidc" {
  metadata {
    name      = "headlamp-oidc"
    namespace = kubernetes_namespace_v1.headlamp.metadata[0].name
  }
  data = {
    OIDC_CLIENT_ID     = "headlamp"
    OIDC_CLIENT_SECRET = var.headlamp_oidc_client_secret
    OIDC_ISSUER_URL    = "https://authentik.icaninto.space/application/o/headlamp/"
    OIDC_SCOPES        = "openid,profile,email"
  }
}

resource "kubernetes_namespace_v1" "k8s_monitoring" {
  metadata {
    name = "k8s-monitoring"
    labels = {
      "pod-security.kubernetes.io/enforce" = "privileged"
    }
  }
}

# Loki credentials for the cluster-heartbeat CronJob.
resource "kubernetes_secret_v1" "grafana_cloud_credentials" {
  metadata {
    name      = "alloy-secrets"
    namespace = kubernetes_namespace_v1.k8s_monitoring.metadata[0].name
  }
  data = {
    "loki-username" = var.grafana_cloud_loki_username
    "loki-token"    = var.grafana_cloud_loki_token
  }
}

resource "kubernetes_namespace_v1" "arc_systems" {
  metadata { name = "arc-systems" }
}

resource "kubernetes_namespace_v1" "arc_runners" {
  metadata { name = "arc-runners" }
}

# Terraform owns this namespace so the webhook Secret exists before ArgoCD syncs the EventSource.
resource "kubernetes_namespace_v1" "alert_triage" {
  metadata { name = "alert-triage" }
}

# Bearer token for the Argo Events webhook EventSource; observability copy is below.
resource "kubernetes_secret_v1" "alert_triage_webhook" {
  metadata {
    name      = "alert-triage-webhook"
    namespace = kubernetes_namespace_v1.alert_triage.metadata[0].name
  }
  data = {
    "token" = var.alert_triage_webhook_token
  }
}

# Terraform-owned (cold bootstrap runs before ArgoCD); keep the import block.
import {
  to = kubernetes_namespace_v1.observability
  id = "observability"
}

resource "kubernetes_namespace_v1" "observability" {
  metadata { name = "observability" }
}

# Local Grafana secrets (platform/observability/grafana.yaml); keys match the env vars the Grafana CR injects.
import {
  to = kubernetes_secret_v1.grafana_admin_credentials
  id = "observability/grafana-admin-credentials"
}

import {
  to = kubernetes_secret_v1.grafana_oauth_credentials
  id = "observability/grafana-oauth-credentials"
}

import {
  to = kubernetes_secret_v1.grafana_notification_secrets
  id = "observability/grafana-notification-secrets"
}

resource "kubernetes_secret_v1" "grafana_admin_credentials" {
  metadata {
    name      = "grafana-admin-credentials"
    namespace = kubernetes_namespace_v1.observability.metadata[0].name
  }
  data = {
    "GF_SECURITY_ADMIN_USER"     = "admin"
    "GF_SECURITY_ADMIN_PASSWORD" = var.grafana_admin_password
  }
}

resource "kubernetes_secret_v1" "grafana_oauth_credentials" {
  metadata {
    name      = "grafana-oauth-credentials"
    namespace = kubernetes_namespace_v1.observability.metadata[0].name
  }
  data = {
    GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET = var.grafana_oauth_client_secret
  }
}

resource "kubernetes_secret_v1" "grafana_notification_secrets" {
  metadata {
    name      = "grafana-notification-secrets"
    namespace = kubernetes_namespace_v1.observability.metadata[0].name
  }
  data = {
    discord_webhook_url = var.grafana_discord_webhook_url
    alert_triage_token  = var.alert_triage_webhook_token
  }
}

# Grafana MCP creds; Terraform-owned so the Secret exists before the app's first sync.
resource "kubernetes_secret_v1" "grafana_mcp_credentials" {
  metadata {
    name      = "grafana-mcp-credentials"
    namespace = kubernetes_namespace_v1.observability.metadata[0].name
  }
  data = {
    "grafana-token" = var.grafana_mcp_service_account_token
    "server-token"  = var.grafana_mcp_server_token
  }
}

# Read-only GitHub PAT for the Grafana GitHub data source.
resource "kubernetes_secret_v1" "grafana_github_token" {
  metadata {
    name      = "grafana-github-token"
    namespace = kubernetes_namespace_v1.observability.metadata[0].name
  }
  data = {
    token = var.github_grafana_token
  }
}

# Terraform-owned so the exporter starts only after its config Secret exists.
resource "kubernetes_secret_v1" "pve_exporter_config" {
  metadata {
    name      = "pve-exporter-config"
    namespace = kubernetes_namespace_v1.observability.metadata[0].name
  }
  data = {
    "pve.yml" = yamlencode({
      default = {
        user        = "pve-exporter@pve"
        token_name  = "exporter"
        token_value = var.proxmox_pve_exporter_token_cluster
        verify_ssl  = false
      }
      standalone = {
        user        = "pve-exporter@pve"
        token_name  = "exporter"
        token_value = var.proxmox_pve_exporter_token_standalone
        verify_ssl  = false
      }
    })
  }
}
