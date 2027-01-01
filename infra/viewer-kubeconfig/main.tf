# Mints a viewer client cert via the CSR API (no CA key extraction) + standalone kubeconfig.
# RBAC lives in platform/cluster-viewer/rbac.yaml.

resource "tls_private_key" "viewer" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

# CN only, no organizations: no groups, so only the cluster-viewer binding applies.
resource "tls_cert_request" "viewer" {
  private_key_pem = tls_private_key.viewer.private_key_pem

  subject {
    common_name = var.user_name
  }
}

resource "kubernetes_certificate_signing_request_v1" "viewer" {
  metadata {
    name = "cluster-viewer-tls"
  }

  spec {
    signer_name = "kubernetes.io/kube-apiserver-client"
    usages      = ["client auth"]
    request     = tls_cert_request.viewer.cert_request_pem
  }

  # This unit's admin kubeconfig auto-approves; kube-controller-manager issues the cert.
  auto_approve = true
}

resource "local_sensitive_file" "viewer_kubeconfig" {
  content = templatefile("${path.module}/templates/kubeconfig.tftpl", {
    cluster_name           = var.cluster_name
    context_name           = var.user_name
    user_name              = var.user_name
    server                 = var.kubernetes_host
    ca_certificate_b64     = base64encode(var.kubernetes_ca_certificate)
    client_certificate_b64 = base64encode(kubernetes_certificate_signing_request_v1.viewer.certificate)
    client_key_b64         = base64encode(tls_private_key.viewer.private_key_pem)
  })
  filename = "${var.artifacts_dir}/viewer-kubeconfig"

  directory_permission = "0700"
  file_permission      = "0600"

  # Standalone apply does not re-apply cluster: fail loudly instead of writing a broken
  # kubeconfig via the try() fallback in terragrunt.hcl.
  lifecycle {
    precondition {
      condition     = var.kubernetes_ca_certificate != "" && var.kubernetes_host != ""
      error_message = "kubernetes_ca_certificate/kubernetes_host are empty: apply the cluster unit first (it must have been applied with the new outputs, e.g. via terragrunt apply --all)."
    }
  }
}
