resource "argocd_application_set" "bootstrap" {
  metadata {
    name      = "bootstrap"
    namespace = "argocd"
  }

  spec {
    generator {
      git {
        repo_url = var.gitops_repo_url
        revision = "main"
        directory {
          path = "argocd/appsets/*"
        }
      }
    }

    template {
      metadata {
        name = "appset-{{path.basename}}"
      }
      spec {
        project = "default"
        source {
          repo_url        = var.gitops_repo_url
          target_revision = "main"
          path            = "{{path}}"
          directory {
            recurse = true
          }
        }
        destination {
          server = "https://kubernetes.default.svc"
        }
        sync_policy {
          automated {
            prune     = true
            self_heal = true
          }
          retry {
            limit = "5"
            backoff {
              duration     = "30s"
              max_duration = "5m"
              factor       = "2"
            }
          }
        }
      }
    }
  }
}

# ---------------------------------------------------------------------------
# foodie: private recipe-agent app repo; CreateNamespace owns the namespace
# so the project stays namespaced-only (openbao-foodie secrets, PR #842).
# ---------------------------------------------------------------------------
resource "argocd_project" "foodie" {
  metadata {
    name      = "foodie"
    namespace = "argocd"
  }

  spec {
    description  = "foodie recipe agent (private repo; URL in SOPS)"
    source_repos = [var.foodie_repo_url]

    destination {
      server    = "https://kubernetes.default.svc"
      namespace = "foodie"
    }

    namespace_resource_whitelist {
      group = "*"
      kind  = "*"
    }

    namespace_resource_blacklist {
      group = "rbac.authorization.k8s.io"
      kind  = "Role"
    }

    namespace_resource_blacklist {
      group = "rbac.authorization.k8s.io"
      kind  = "RoleBinding"
    }

    # ArgoCD validates the CreateNamespace sync task against the project's
    # cluster-scoped whitelist; without this the foodie namespace creation is
    # denied ("resource :Namespace is not permitted in project foodie").
    # Kind-scoped only — no other cluster-scoped resource is permitted.
    cluster_resource_whitelist {
      group = ""
      kind  = "Namespace"
    }
  }
}

resource "argocd_repository" "foodie" {
  count = var.foodie_pat != "" ? 1 : 0

  repo     = var.foodie_repo_url
  username = "git"
  password = var.foodie_pat
  project  = argocd_project.foodie.metadata[0].name
}

resource "argocd_application_set" "foodie" {
  metadata {
    name      = "foodie"
    namespace = "argocd"
  }

  spec {
    generator {
      git {
        repo_url = var.foodie_repo_url
        revision = "main"
        directory {
          path = "deploy/*"
        }
      }
    }

    template {
      metadata {
        name = "{{path.basename}}"
      }
      spec {
        project = "foodie"
        source {
          repo_url        = var.foodie_repo_url
          target_revision = "main"
          path            = "{{path}}"
          helm {
            values = yamlencode({
              namespace = { create = false }
              eso = {
                enabled   = true
                storeName = "openbao-foodie"
                storeKind = "ClusterSecretStore"
              }
              # Initial estimate (2026-12-30), no Grafana history yet; re-derive
              # from the p95 window after two weeks. No CPU limit (convention).
              agent = {
                resources = {
                  requests = { cpu = "100m", memory = "256Mi" }
                  limits   = { cpu = null, memory = "1Gi" }
                }
              }
              postgresql = {
                storageClass = "longhorn"
                # Initial estimate (2026-12-30); re-measure after two weeks.
                resources = {
                  requests = { cpu = "50m", memory = "256Mi" }
                  limits   = { memory = "512Mi" }
                }
                monitoring = { enablePodMonitor = true }
              }
            })
          }
        }
        destination {
          server    = "https://kubernetes.default.svc"
          namespace = "foodie"
        }
        sync_policy {
          automated {
            prune     = true
            self_heal = true
          }
          sync_options = ["ServerSideApply=true", "CreateNamespace=true"]
          retry {
            limit = "5"
            backoff {
              duration     = "30s"
              max_duration = "5m"
              factor       = "2"
            }
          }
        }
      }
    }
  }
}

resource "argocd_project" "windrunner_apps" {
  metadata {
    name      = "windrunner-apps"
    namespace = "argocd"
  }

  spec {
    description  = "windrunner migrated Compose applications (private repo; URL in SOPS)"
    source_repos = [var.windrunner_apps_repo_url]

    destination {
      server    = "https://192.168.0.23:6443"
      namespace = "*"
    }

    namespace_resource_whitelist {
      group = "*"
      kind  = "*"
    }

    namespace_resource_blacklist {
      group = "rbac.authorization.k8s.io"
      kind  = "Role"
    }

    namespace_resource_blacklist {
      group = "rbac.authorization.k8s.io"
      kind  = "RoleBinding"
    }

    cluster_resource_whitelist {
      group = ""
      kind  = "Namespace"
    }
  }
}

resource "argocd_repository" "windrunner_apps" {
  count = var.windrunner_apps_pat != "" ? 1 : 0

  repo     = var.windrunner_apps_repo_url
  username = "git"
  password = var.windrunner_apps_pat
  project  = argocd_project.windrunner_apps.metadata[0].name
}

resource "argocd_application_set" "windrunner_apps" {
  metadata {
    name      = "windrunner-apps"
    namespace = "argocd"
  }

  spec {
    generator {
      git {
        repo_url = var.windrunner_apps_repo_url
        revision = "deploy"
        directory {
          path = "apps/*"
        }
      }
    }

    template {
      metadata {
        name = "{{path.basename}}"
      }
      spec {
        project = "windrunner-apps"
        source {
          repo_url        = var.windrunner_apps_repo_url
          target_revision = "deploy"
          path            = "{{path}}"
          directory {
            recurse = true
          }
        }
        destination {
          server    = "https://192.168.0.23:6443"
          namespace = "{{path.basename}}"
        }
        sync_policy {
          automated {
            prune     = true
            self_heal = true
          }
          sync_options = ["CreateNamespace=true"]
          retry {
            limit = "5"
            backoff {
              duration     = "30s"
              max_duration = "5m"
              factor       = "2"
            }
          }
        }
      }
    }
  }
}
