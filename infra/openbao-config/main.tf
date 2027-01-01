# Everything inside OpenBao not owned by self-init: policies, roles, mounts, secret data.
# Self-init owns auth-mount config (no imports needed) and the openbao-admin policy + sso-* roles.

provider "vault" {
  address = var.bao_address

  auth_login {
    path = "auth/approle/login"

    parameters = {
      role_id   = var.bao_approle_role_id
      secret_id = var.bao_approle_secret_id
    }
  }
}

locals {
  # OIDC redirect URIs: LAN UI + CLI.
  oidc_redirect_uris = [
    "https://bao.icaninto.space/ui/vault/auth/oidc/oidc/callback",
    "http://localhost:8250/oidc/callback",
  ]

  # ESO consumers: SA, namespace, read path (ns is not always the map key).
  consumers = {
    arc-runners      = { sa = "arc-runners-eso", ns = "arc-runners", path = "arc-runner-auth" }
    tailscale        = { sa = "tailscale-eso", ns = "tailscale", path = "tailscale-operator" }
    demo             = { sa = "eso-demo", ns = "external-secrets-demo", path = "demo" }
    authentik        = { sa = "authentik-eso", ns = "authentik", path = "authentik" }
    velero           = { sa = "velero-eso", ns = "velero", path = "velero" }
    alert-triage     = { sa = "alert-triage-eso", ns = "alert-triage", path = "alert-triage" }
    memory-rightsize = { sa = "memory-rightsize-eso", ns = "alert-triage", path = "memory-rightsize" }
    cheat-sh         = { sa = "cheat-sh-eso", ns = "cheat-sh", path = "cheat-sh" }
    # SA lives in external-secrets, not the foodie namespace.
    foodie = { sa = "foodie-eso", ns = "external-secrets", path = "foodie" }
  }
}

resource "vault_policy" "consumer_eso" {
  for_each = local.consumers
  name     = "eso-${each.key}"

  # One secret path plus sys/mounts read for ESO store validation.
  policy = <<-EOT
    path "secret/data/${each.value.path}" {
      capabilities = ["read", "list"]
    }
    path "secret/metadata/${each.value.path}" {
      capabilities = ["read", "list"]
    }
    path "sys/mounts/secret" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_policy" "tenant" {
  for_each = { for t in var.tenants : t.tenant => t }
  name     = "${each.key}-tenant"

  # Full control of the tenant's own mount.
  policy = <<-EOT
    path "${each.key}/data/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "${each.key}/metadata" {
      capabilities = ["list"]
    }
    path "${each.key}/metadata/*" {
      capabilities = ["read", "list", "delete"]
    }
    path "${each.key}/delete/*" {
      capabilities = ["update"]
    }
    path "${each.key}/undelete/*" {
      capabilities = ["update"]
    }
    path "${each.key}/destroy/*" {
      capabilities = ["update"]
    }
    path "sys/mounts/${each.key}" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_policy" "tenant_eso" {
  for_each = { for t in var.tenants : t.tenant => t }
  name     = "eso-${each.key}"

  policy = <<-EOT
    path "${each.key}/data/*" {
      capabilities = ["read", "list"]
    }
    path "${each.key}/metadata/*" {
      capabilities = ["read", "list"]
    }
    path "sys/mounts/${each.key}" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_mount" "secret" {
  path        = "secret"
  type        = "kv"
  options     = { version = "2" }
  description = "Shared platform secrets (read by ESO via per-namespace roles)"
}

resource "vault_mount" "tenant" {
  for_each    = { for t in var.tenants : t.tenant => t }
  path        = each.key
  type        = "kv"
  options     = { version = "2" }
  description = "Tenant mount for ${each.key}"
}

resource "vault_kv_secret_v2" "consumer" {
  for_each = var.kv_secrets
  mount    = each.value.mount == "secret" ? vault_mount.secret.path : vault_mount.tenant[each.value.mount].path
  name     = each.key

  # Write-only: values stay out of state; version derives from SOPS data so rotations rewrite
  # (vault provider ≥ 5; out-of-band edits are not detected).
  data_json_wo         = jsonencode(each.value.data)
  data_json_wo_version = parseint(substr(sha256(jsonencode(each.value.data)), 0, 8), 16)
}

resource "vault_kubernetes_auth_backend_role" "consumer_eso" {
  for_each                         = local.consumers
  backend                          = "kubernetes"
  role_name                        = "eso-${each.key}"
  bound_service_account_names      = [each.value.sa]
  bound_service_account_namespaces = [each.value.ns]
  token_policies                   = [vault_policy.consumer_eso[each.key].name]
  token_ttl                        = 3600
}

resource "vault_kubernetes_auth_backend_role" "tenant_eso" {
  for_each                         = { for t in var.tenants : t.tenant => t }
  backend                          = "kubernetes"
  role_name                        = "eso-${each.key}"
  bound_service_account_names      = ["${each.key}-eso"]
  bound_service_account_namespaces = [each.value.namespace]
  token_policies                   = [vault_policy.tenant_eso[each.key].name]
  token_ttl                        = 3600
}

# Break-glass admin: kubectl exec -n openbao openbao-0 -- bao login -method=kubernetes role=openbao-admin.
# Works when the gateway or Authentik is down; self-init does not manage this role.
resource "vault_kubernetes_auth_backend_role" "openbao_admin" {
  backend                          = "kubernetes"
  role_name                        = "openbao-admin"
  bound_service_account_names      = ["openbao-serviceaccount"]
  bound_service_account_namespaces = ["openbao"]
  token_policies                   = ["openbao-admin"]
  token_ttl                        = 3600
}

# One OIDC role per tenant with at least one GitHub login; binds preferred_username.
locals {
  tenant_sso = {
    for t in var.tenants : t.tenant => {
      logins = [for m in t.members : m.user if try(m.user, null) != null]
    }
    if length([for m in t.members : m.user if try(m.user, null) != null]) > 0
  }
}

# vault_generic_endpoint: provider lacks callback_mode, and role writes merge (omitted keys persist).
# client mode required: direct needs a client_nonce the Web UI never sends (400).
# ignore_absent_fields: read-back returns server defaults/leftovers that never match data_json.
resource "vault_generic_endpoint" "tenant_sso" {
  for_each             = local.tenant_sso
  path                 = "auth/oidc/role/sso-${each.key}"
  ignore_absent_fields = true
  data_json = jsonencode({
    role_type             = "oidc"
    user_claim            = "preferred_username"
    oidc_scopes           = ["profile"]
    callback_mode         = "client"
    allowed_redirect_uris = local.oidc_redirect_uris
    token_policies        = [vault_policy.tenant[each.key].name]
    token_ttl             = 3600
    bound_claims = {
      preferred_username = join(",", each.value.logins)
    }
  })

}

resource "vault_policy" "windrunner_eso" {
  name = "eso-windrunner"

  policy = <<-EOT
    path "secret/data/windrunner-*" {
      capabilities = ["read", "list"]
    }
    path "secret/metadata/windrunner-*" {
      capabilities = ["read", "list"]
    }
    path "sys/mounts/secret" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_approle_auth_backend_role" "windrunner_eso" {
  backend        = "approle"
  role_name      = "eso-windrunner"
  token_policies = [vault_policy.windrunner_eso.name]
  token_ttl      = 3600
}
