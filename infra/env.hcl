# Shared environment configuration: ALL Terragrunt unit inputs are centralized
# here (one local map per unit). Each unit's terragrunt.hcl reads its inputs from
# this single file via read_terragrunt_config(...) and assigns them to `inputs`,
# terragrunt.hcl carries only logic (includes, deps, retries), not values.

locals {
  infra_dir = get_terragrunt_dir()

  gitops_repo_url = "https://github.com/infrabytes/homelab-kubernetes"

  kubeconfig_path = abspath("${local.infra_dir}/cluster/artifacts/kubeconfig")

  # State stores each local_sensitive_file filename, so it must be identical on every machine/Atlantis workspace — checkout paths are not.
  credentials_dir = "/var/tmp/homelab-artifacts"

  secrets = yamldecode(sops_decrypt_file(abspath("${local.infra_dir}/secrets.sops.yaml")))

  # openbao_kv sits in its own file: sops exec-env rejects complex values, so a
  # nested key in secrets.sops.yaml would break every playbook wrapped in it.
  openbao_kv = yamldecode(sops_decrypt_file(abspath("${local.infra_dir}/openbao-kv.sops.yaml")))["openbao_kv"]

  # Single node list: Ansible reads ansible/inventory.json as its inventory (-i) and
  # `nodes` below is derived from the same host vars, so the two can no longer drift.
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
    # Credential files and the inline manifests live in the machine-invariant
    # credentials_dir (state stores their absolute filenames), symlinked back into
    # the checkout's artifacts/ by sync-artifacts.sh.
    credentials_dir = local.credentials_dir

    proxmox_endpoint  = "https://192.168.0.11:8006/"
    proxmox_api_token = local.secrets.proxmox_api_token
    proxmox_username  = ""
    proxmox_password  = ""
    proxmox_insecure  = true

    cluster_name     = "talos-cluster"
    cluster_endpoint = "https://192.168.0.67:6443"

    # kubernetes_version also pins the windrunner k3s management cluster (ansible/windrunner-k3s.yml).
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

    # System extensions baked into every node image (qemu-guest-agent is
    # appended automatically). iscsi-tools + util-linux-tools are required by
    # Longhorn on every node.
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
    # ArgoCD RBAC (argocd-rbac-cm): policy.default, OIDC scopes, raw policy.csv
    # lines. Bindings use the SSO *username*, which is the Authentik username
    # (Authentik's argocd provider sets sub_mode: user_username); the groups
    # claim its profile mapping emits is available for group bindings. The
    # tf-bot service-account line is NOT listed here: the addons unit always
    # prepends `p, tf-bot, *, *, *, allow` (the argocd-config provider needs it;
    # keeping it enforced prevents a mis-edit from locking out Terraform bootstrap).
    argocd_rbac = {
      policy_default = ""
      scopes         = "[groups, preferred_username]"
      policy_csv = [
        "g, bbayrakt, role:admin",
        # dhaustein (pdeu-discord-bot repo owner): read-only everywhere,
        # plus full admin of the pdeu project.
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
    # ArgoCD SSO-only login: once the tf-bot API token is added below, the
    # local admin account is disabled and the argocd-config provider
    # authenticates with the token instead of the admin password.
    argocd_tf_token = try(local.secrets.argocd_tf_token, "")
    # ArgoCD GitHub webhook shared secret (argocd-secret: webhook.github.secret).
    # The same value goes into the GitHub repo webhook (Settings -> Webhooks);
    # ArgoCD rejects events whose X-Hub-Signature-256 does not match.
    # Generate with: openssl rand -hex 32
    argocd_webhook_secret = try(local.secrets.argocd_webhook_secret, "")
    # Authentik OIDC client secret for ArgoCD (client id "argocd"), one of the four
    # mirrored into secret/authentik as oidc_argocd_client_secret. argocd-secret
    # takes it as oidc.clientSecret; argocd-cm's oidc.config names it, the only
    # ArgoCD login path (no embedded Dex).
    authentik_argocd_client_secret = local.secrets.authentik_argocd_client_secret

    # Grafana Cloud Loki credentials, kept for the cluster-heartbeat CronJob
    # (platform/observability/heartbeat-cronjob.yaml) — the only consumer left in
    # the k8s-monitoring namespace. The prometheus-* keys were dropped with the
    # Alloy repoint; the SOPS values stay for a full revert of the cutover.
    grafana_cloud_loki_username = local.secrets.grafana_cloud_loki_username
    grafana_cloud_loki_token    = local.secrets.grafana_cloud_loki_token

    # OpenBao oidc auth method (Authentik provider "openbao"): the client secret
    # rendered into the openbao-oidc Secret (the OpenBaoCluster self-init reads
    # its dataFrom). The old openbao_seal_key/openbao_root_token wiring is gone
    # with the Helm chart; the SOPS values stay for a full revert.
    openbao_oidc_client_secret = local.secrets.openbao_oidc_client_secret

    # Headlamp OIDC client (platform/headlamp): Authentik provider "headlamp"
    # and the headlamp-oidc Secret the chart consumes via envFrom.
    headlamp_oidc_client_secret = local.secrets.headlamp_oidc_client_secret

    # Local Grafana (observability namespace): break-glass admin password, the
    # Authentik generic_oauth client secret, and the Discord webhook the notification
    # policy posts to. try() keeps the units valid until the webhook lands in SOPS.
    grafana_admin_password      = local.secrets.grafana_admin_password
    grafana_oauth_client_secret = local.secrets.grafana_oauth_client_secret
    grafana_discord_webhook_url = try(local.secrets.grafana_discord_webhook_url, "")

    # Grafana MCP server (platform/grafana-mcp): the Viewer service-account
    # token it uses to reach Grafana, and the caller bearer token that guards
    # its LAN route.
    grafana_mcp_service_account_token = local.secrets.grafana_mcp_service_account_token
    grafana_mcp_server_token          = local.secrets.grafana_mcp_server_token

    # Grafana GitHub data source (platform/observability/grafana-github-datasource.yaml):
    # a read-only PAT so the dashboard can link individual workflow runs.
    github_grafana_token = local.secrets.github_grafana_token

    # Alert-triage webhook (platform/alert-triage): bearer token the Grafana
    # contact point sends to the Argo Events EventSource. try() keeps the units
    # valid until the value lands in SOPS.
    alert_triage_webhook_token = try(local.secrets.alert_triage_webhook_token, "")

    # Read-only Proxmox API tokens for prometheus-pve-exporter
    # (platform/observability/pve-exporter.yaml), rendered into pve-exporter-config.
    proxmox_pve_exporter_token_cluster    = local.secrets.proxmox_pve_exporter_token_cluster
    proxmox_pve_exporter_token_standalone = local.secrets.proxmox_pve_exporter_token_standalone
  }

  # Grafana Cloud watchdog: stack API access for the grafana/grafana provider.
  # Manages the Talos folder, the PVE-maintenance dashboard/rules and the
  # cluster-heartbeat rule; the Discord contact point and notification policy are
  # hand-configured (see infra/grafana-cloud-config/README.md). Order-independent
  # unit: it talks to the Grafana Cloud API, not the cluster.
  grafana_cloud = {
    grafana_cloud_stack_url      = local.secrets.grafana_cloud_stack_url
    grafana_cloud_stack_sa_token = local.secrets.grafana_cloud_stack_sa_token
  }

  argocd_config = {
    kubeconfig_path       = local.kubeconfig_path
    gitops_repo_url       = local.gitops_repo_url
    argocd_admin_password = local.secrets.argocd_admin_password
    # Used by the argocd provider when the local admin login is disabled
    # (SSO-only mode). Falls back to admin password while empty (bootstrap).
    argocd_tf_token = try(local.secrets.argocd_tf_token, "")
    # Private foodie app repo (Helm chart source): URL + PAT in SOPS
    # (foodie project/appset, see infra/argocd-config/README.md).
    foodie_repo_url = try(local.secrets.foodie_repo_url, "")
    foodie_pat      = try(local.secrets.foodie_pat, "")
    # Private windrunner application repo (Git directory source): URL + PAT in
    # SOPS (windrunner-apps project/appset, see infra/argocd-config/README.md).
    windrunner_apps_repo_url = try(local.secrets.windrunner_apps_repo_url, "")
    windrunner_apps_pat      = try(local.secrets.windrunner_apps_pat, "")
  }

  viewer_kubeconfig = {
    kubeconfig_path = local.kubeconfig_path
    # Machine-invariant credential home (same value as the cluster unit's).
    artifacts_dir = local.credentials_dir
    cluster_name  = "talos-cluster"
    user_name     = "viewer@talos-cluster"
  }

  # OpenBao in-cluster configuration (infra/openbao-config): auth roles,
  # policies, mounts and secret data via the hashicorp/vault provider. The
  # provider logs in with the AppRole created once by OIDC login after
  # self-init (the only manual step in the new bootstrap flow).
  openbao_config = {
    bao_address           = "https://bao.icaninto.space"
    bao_approle_role_id   = try(local.secrets.openbao_approle_role_id, "")
    bao_approle_secret_id = try(local.secrets.openbao_approle_secret_id, "")

    # argocd/tenants/tenants.json is the single tenant source of truth (the
    # TENANTS marker in the old postStart script is gone).
    tenants = jsondecode(file(abspath("${local.infra_dir}/../argocd/tenants/tenants.json")))

    # Consumer secret values, lifted from the pre-cutover OpenBao into SOPS
    # (openbao-kv.sops.yaml). `mount` is the kv-v2 mount the record lands in
    # (shared `secret` or a tenant mount).
    kv_secrets = {
      for name, entry in local.openbao_kv : name => {
        mount = try(entry.mount, "secret")
        data  = entry.data
      }
    }
  }
}
