locals {
  kc         = yamldecode(file(var.kubeconfig_path))
  kc_context = local.kc["current-context"]
  kc_ctx     = [for c in local.kc.contexts : c if c.name == local.kc_context][0]
  kc_cluster = [for c in local.kc.clusters : c if c.name == local.kc_ctx.context.cluster][0]
  kc_user    = [for u in local.kc.users : u if u.name == local.kc_ctx.context.user][0]
}

provider "argocd" {
  # Prefer tf-bot token (SSO-only); fall back to admin password while unset.
  # auth_token must be null, not "": provider rejects it combined with password.
  auth_token                  = var.argocd_tf_token != "" ? var.argocd_tf_token : null
  username                    = var.argocd_tf_token != "" ? null : "admin"
  password                    = var.argocd_tf_token != "" ? null : var.argocd_admin_password
  port_forward_with_namespace = "argocd"
  # argocd-server runs plain HTTP (server.insecure).
  plain_text = true
  kubernetes {
    host                   = local.kc_cluster.cluster.server
    cluster_ca_certificate = base64decode(local.kc_cluster.cluster["certificate-authority-data"])
    client_certificate     = base64decode(local.kc_user.user["client-certificate-data"])
    client_key             = base64decode(local.kc_user.user["client-key-data"])
    # No config_context: it resolves against ambient KUBECONFIG, not the file parsed above.
  }
}
