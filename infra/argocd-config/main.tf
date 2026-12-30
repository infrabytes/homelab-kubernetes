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
# gurkerl: the Factory-managed application repo (private). The repo URL and
# its credential come from SOPS — the public homelab repo never names them.
# Same guardrails the pdeu appset carries: the project's own namespaces only
# (gurkerl-*), namespaced resources only, Role/RoleBinding blacklisted so the
# agent cannot escalate; new app namespaces are self-serve (CreateNamespace).
# ---------------------------------------------------------------------------
resource "argocd_project" "gurkerl" {
  metadata {
    name      = "gurkerl"
    namespace = "argocd"
  }

  spec {
    description  = "Factory-managed gurkerl app deployments (private repo; URL in SOPS)"
    source_repos = [var.gurkerl_repo_url]

    destination {
      server    = "https://kubernetes.default.svc"
      namespace = "gurkerl-*"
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
  }
}

resource "argocd_repository" "gurkerl" {
  count = var.gurkerl_pat != "" ? 1 : 0

  repo     = var.gurkerl_repo_url
  username = "git"
  password = var.gurkerl_pat
  project  = argocd_project.gurkerl.metadata[0].name
}

resource "argocd_application_set" "gurkerl" {
  metadata {
    name      = "gurkerl"
    namespace = "argocd"
  }

  spec {
    generator {
      git {
        repo_url = var.gurkerl_repo_url
        revision = "main"
        directory {
          path = "deploy/shopper"
        }
      }
    }

    template {
      metadata {
        name = "gurkerl-{{path.basename}}"
      }
      spec {
        project = "gurkerl"
        source {
          repo_url        = var.gurkerl_repo_url
          target_revision = "main"
          path            = "{{path}}"
          # Kustomize applies the CI digest pins; directory would apply
          # kustomization.yaml raw (no Kustomization CRD on the cluster)
          kustomize {}
        }
        destination {
          server    = "https://kubernetes.default.svc"
          namespace = "gurkerl-{{path.basename}}"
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

# ---------------------------------------------------------------------------
# foodie: the recipe-agent app repo (private). Same shape as gurkerl: URL and
# credential from SOPS, project guardrails (namespaced resources only,
# Role/RoleBinding blacklisted), one Application per deploy/* chart. The
# chart renders no Namespace (namespace.create=false); CreateNamespace owns
# it, so the project stays namespaced-only. Secrets come from the
# openbao-foodie ClusterSecretStore (platform/external-secrets, PR #842).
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
                # Initial estimate (2026-12-30), sized like factory-pg; re-measure
                # after two weeks.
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
