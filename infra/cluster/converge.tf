# Talos applies inline manifests once only, so chart bumps never reach running objects;
# these steps re-apply the renders. --field-manager=talos matches Talos's own field ownership.
# credentials_dir keeps absolute paths stable across checkouts/workspaces.
resource "local_sensitive_file" "cilium_manifest" {
  content  = data.helm_template.cilium.manifest
  filename = "${var.credentials_dir}/cilium-manifest.yaml"

  file_permission = "0600"
}

resource "local_sensitive_file" "gateway_api_crds_manifest" {
  content  = local.gateway_api_inline_manifest
  filename = "${var.credentials_dir}/gateway-api-crds-manifest.yaml"

  file_permission = "0600"
}

resource "terraform_data" "inline_manifest_converge" {
  triggers_replace = [
    sha256(data.helm_template.cilium.manifest),
    sha256(local.gateway_api_inline_manifest),
  ]

  provisioner "local-exec" {
    command = join("\n", [
      "kubectl --kubeconfig ${module.talos_cluster.kubeconfig} apply --server-side --field-manager=talos -f ${local_sensitive_file.gateway_api_crds_manifest.filename}",
      "kubectl --kubeconfig ${module.talos_cluster.kubeconfig} apply --server-side --field-manager=talos -f ${local_sensitive_file.cilium_manifest.filename}",
    ])
  }

  depends_on = [module.talos_cluster]
}
