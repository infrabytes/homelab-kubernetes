# Shared Terragrunt unit inputs; terragrunt.hcl files carry only wiring/logic.

locals {
  infra_dir = get_terragrunt_dir()

  gitops_repo_url = "https://github.com/infrabytes/homelab-kubernetes"

  kubeconfig_path = abspath("${local.infra_dir}/cluster/artifacts/kubeconfig")

  # State stores absolute local_sensitive_file paths; keep identical across machines/workspaces.
  credentials_dir = "/var/tmp/homelab-artifacts"

  secrets = yamldecode(sops_decrypt_file(abspath("${local.infra_dir}/secrets.sops.yaml")))

  # Own file: sops exec-env rejects nested values in secrets.sops.yaml.
  openbao_kv = yamldecode(sops_decrypt_file(abspath("${local.infra_dir}/openbao-kv.sops.yaml")))["openbao_kv"]

  # Single node list: also Ansible's inventory (`-i ansible/inventory.json`).
  inventory = jsondecode(file(abspath("${local.infra_dir}/../ansible/inventory.json")))

  nodes = {
    for _host, hv in local.inventory.all.children.pve.hosts : hv.ipv4_address => {
      role               = hv.talos_role
      hostname           = hv.talos_node
      proxmox_node       = hv.pve_node
      vm_id              = hv.pve_vmid
      ipv4_address       = hv.ipv4_address
      ipv4_prefix        = hv.ipv4_prefix
      ipv4_gateway       = hv.ipv4_gateway
      dns_servers        = hv.dns_servers
      mac_address        = hv.mac_address
      cores              = hv.cores
      memory             = hv.memory
      disk_size          = hv.disk_size
      longhorn_disk_size = try(hv.longhorn_disk_size, 0)
      swap_disk_size     = hv.swap_disk_size
      node_labels        = try(hv.node_labels, {})
      drain_on_upgrade   = try(hv.drain_on_upgrade, true)
    }
  }

  cluster = {
    # Machine-invariant credential home; sync-artifacts.sh symlinks into artifacts/.
    credentials_dir = local.credentials_dir

    proxmox_endpoint  = "https://192.168.0.11:8006/"
    proxmox_api_token = local.secrets.proxmox_api_token
    proxmox_username  = ""
    proxmox_password  = ""
    proxmox_insecure  = true

    cluster_name     = "talos-cluster"
    cluster_endpoint = "https://192.168.0.67:6443"

    # kubernetes_version must match ansible/windrunner-k3s.yml.
    talos_version            = "v1.15.0"
    kubernetes_version       = "1.38.0"
    cilium_chart_version     = "1.20.6"
    gateway_api_crds_version = "v1.7.1"

    # Image Factory (standard, non-secureboot metal ISO)
    talos_arch     = "amd64"
    talos_iso_name = "metal-amd64"

    enable_qemu_guest_agent = true

    talos_log_enabled = true
    talos_log_port    = 5140

    # qemu-guest-agent auto-appended; iscsi-tools + util-linux-tools required by Longhorn.
    talos_system_extensions = ["siderolabs/intel-ucode", "siderolabs/iscsi-tools", "siderolabs/util-linux-tools"]

    proxmox_iso_datastore  = "local"
    proxmox_disk_datastore = "local-lvm"
    proxmox_network_bridge = "vmbr0"
    secure_boot            = false

    nodes = local.nodes
  }

  addons = {
    kubeconfig_path       = local.kubeconfig_path
    gitops_repo_url       = local.gitops_repo_url
    github_pat            = local.secrets.github_pat
    cloudflare_api_token  = local.secrets.cloudflare_api_token
    argocd_admin_password = local.secrets.argocd_admin_password
    # argocd-rbac-cm; bindings match Authentik usernames (sub_mode: user_username).
    # The addons unit always prepends the tf-bot policy line (argocd-config provider auth).
    argocd_rbac = {
      policy_default = ""
      scopes         = "[groups, preferred_username]"
      policy_csv = [
        "g, bbayrakt, role:admin",
        # dhaustein (pdeu-discord-bot repo owner): read-only everywhere + admin of pdeu.
        "g, dhaustein, role:readonly",
        "p, dhaustein, applications, *, pdeu/*, allow",
        "p, dhaustein, applicationsets, *, pdeu/*, allow",
        "p, dhaustein, logs, get, pdeu/*, allow",
        "p, dhaustein, exec, create, pdeu/*, allow",
        "p, dhaustein, projects, update, pdeu, allow",
        "p, dhaustein, repositories, create, pdeu/*, allow",
        "p, dhaustein, repositories, update, pdeu/*, allow",
        "p, dhaustein, repositories, delete, pdeu/*, allow",
      ]
    }
    # When set, local admin login is disabled (SSO-only) and the provider uses this token.
    argocd_tf_token = try(local.secrets.argocd_tf_token, "")
    # Must match the GitHub repo webhook (X-Hub-Signature-256); openssl rand -hex 32.
    argocd_webhook_secret = try(local.secrets.argocd_webhook_secret, "")
    # Authentik OIDC client "argocd" secret (mirrored in secret/authentik); sole ArgoCD login path.
    authentik_argocd_client_secret = local.secrets.authentik_argocd_client_secret

    # Grafana Cloud Loki credentials, only for the cluster-heartbeat CronJob.
    grafana_cloud_loki_username = local.secrets.grafana_cloud_loki_username
    grafana_cloud_loki_token    = local.secrets.grafana_cloud_loki_token

    # Authentik OIDC client "openbao" secret for the openbao-oidc Secret.
    openbao_oidc_client_secret = local.secrets.openbao_oidc_client_secret

    # Headlamp OIDC client "headlamp" (headlamp-oidc Secret, consumed via envFrom).
    headlamp_oidc_client_secret = local.secrets.headlamp_oidc_client_secret

    # Local Grafana admin password, generic_oauth secret, Discord webhook (try until in SOPS).
    grafana_admin_password      = local.secrets.grafana_admin_password
    grafana_oauth_client_secret = local.secrets.grafana_oauth_client_secret
    grafana_discord_webhook_url = try(local.secrets.grafana_discord_webhook_url, "")

    # Grafana MCP: Grafana service-account token + LAN route bearer token.
    grafana_mcp_service_account_token = local.secrets.grafana_mcp_service_account_token
    grafana_mcp_server_token          = local.secrets.grafana_mcp_server_token

    # Read-only PAT for the Grafana GitHub data source.
    github_grafana_token = local.secrets.github_grafana_token

    # Bearer token the Grafana contact point sends to the alert-triage EventSource.
    alert_triage_webhook_token = try(local.secrets.alert_triage_webhook_token, "")

    # Read-only Proxmox API tokens for prometheus-pve-exporter.
    proxmox_pve_exporter_token_cluster    = local.secrets.proxmox_pve_exporter_token_cluster
    proxmox_pve_exporter_token_standalone = local.secrets.proxmox_pve_exporter_token_standalone
  }

  # Grafana Cloud watchdog (order-independent; API-only). See infra/grafana-cloud-config/README.md.
  grafana_cloud = {
    grafana_cloud_stack_url      = local.secrets.grafana_cloud_stack_url
    grafana_cloud_stack_sa_token = local.secrets.grafana_cloud_stack_sa_token
  }

  argocd_config = {
    kubeconfig_path       = local.kubeconfig_path
    gitops_repo_url       = local.gitops_repo_url
    argocd_admin_password = local.secrets.argocd_admin_password
    # Used when local admin login is disabled; empty falls back to admin password.
    argocd_tf_token = try(local.secrets.argocd_tf_token, "")
    # Private foodie repo URL + PAT from SOPS (see infra/argocd-config/README.md).
    foodie_repo_url = try(local.secrets.foodie_repo_url, "")
    foodie_pat      = try(local.secrets.foodie_pat, "")
    # Private windrunner repo URL + PAT from SOPS (see infra/argocd-config/README.md).
    windrunner_apps_repo_url = try(local.secrets.windrunner_apps_repo_url, "")
    windrunner_apps_pat      = try(local.secrets.windrunner_apps_pat, "")
  }

  viewer_kubeconfig = {
    kubeconfig_path = local.kubeconfig_path
    # Machine-invariant credential home.
    artifacts_dir = local.credentials_dir
    cluster_name  = "talos-cluster"
    user_name     = "viewer@talos-cluster"
  }

  # OpenBao config via hashicorp/vault; AppRole is created once by OIDC login after self-init.
  openbao_config = {
    bao_address           = "https://bao.icaninto.space"
    bao_approle_role_id   = try(local.secrets.openbao_approle_role_id, "")
    bao_approle_secret_id = try(local.secrets.openbao_approle_secret_id, "")

    # argocd/tenants/tenants.json is the single tenant source of truth.
    tenants = jsondecode(file(abspath("${local.infra_dir}/../argocd/tenants/tenants.json")))

    # Consumer secrets from openbao-kv.sops.yaml; mount defaults to the shared `secret` mount.
    kv_secrets = {
      for name, entry in local.openbao_kv : name => {
        mount = try(entry.mount, "secret")
        data  = entry.data
      }
    }
  }
}
