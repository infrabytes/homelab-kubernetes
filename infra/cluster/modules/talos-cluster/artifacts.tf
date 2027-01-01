# 0700/0600: hooks and readers run as the same user on the same machine.
resource "local_sensitive_file" "talosconfig" {
  content  = data.talos_client_configuration.this.talos_config
  filename = "${var.credentials_dir}/talosconfig"

  directory_permission = "0700"
  file_permission      = "0600"
}

resource "local_sensitive_file" "kubeconfig" {
  content  = talos_cluster_kubeconfig.this.kubeconfig_raw
  filename = "${var.credentials_dir}/kubeconfig"

  directory_permission = "0700"
  file_permission      = "0600"
}
