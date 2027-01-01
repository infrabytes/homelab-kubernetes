# Talks to the Kubernetes API: only plan/apply against a live cluster (after infra/cluster).
provider "helm" {
  kubernetes = {
    config_path = var.kubeconfig_path
  }
}

provider "kubernetes" {
  config_path = var.kubeconfig_path
}
