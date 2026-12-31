# Everything inside OpenBao that the OpenBaoCluster self-init does not own:
# policies, Kubernetes-auth and OIDC roles, kv-v2 mounts and secret data.
# Self-init owns the auth-mount configuration itself (oidc discovery/creds,
# kubernetes host) — TF only writes resources *under* those mounts, so a
# fresh cluster needs no imports.
#
# Idempotency vs. self-init: self-init created the `openbao-admin` policy and
# the `sso-admin`/`sso-user` roles; TF does not re-manage those.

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
  # OIDC roles register the LAN and CLI redirect URIs (verbatim from the
  # retired postStart script).
  oidc_redirect_uris = [
    "https://bao.icaninto.space/ui/vault/auth/oidc/oidc/callback",
    "http://localhost:8250/oidc/callback",
  ]

  # Platform consumers: namespace → SecretStore SA → read-scoped path.
  # ns is the namespace the store's ServiceAccount lives in (not always the
  # map key: the memory-rightsize store is the second alert-triage store).
  consumers = {
    arc-runners      = { sa = "arc-runners-eso", ns = "arc-runners", path = "arc-runner-auth" }
    tailscale        = { sa = "tailscale-eso", ns = "tailscale", path = "tailscale-operator" }
    demo             = { sa = "eso-demo", ns = "external-secrets-demo", path = "demo" }
    authentik        = { sa = "authentik-eso", ns = "authentik", path = "authentik" }
    velero           = { sa = "velero-eso", ns = "velero", path = "velero" }
    alert-triage     = { sa = "alert-triage-eso", ns = "alert-triage", path = "alert-triage" }
    memory-rightsize = { sa = "memory-rightsize-eso", ns = "alert-triage", path = "memory-rightsize" }
    cheat-sh         = { sa = "cheat-sh-eso", ns = "cheat-sh", path = "cheat-sh" }
    # ClusterSecretStore openbao-foodie (platform/external-secrets): the SA
    # lives in external-secrets, not in the foodie namespace.
    foodie = { sa = "foodie-eso", ns = "external-secrets", path = "foodie" }
  }
}

# ---------------------------------------------------------------------------
# Policies
# ---------------------------------------------------------------------------

resource "vault_policy" "consumer_eso" {
  for_each = local.consumers
  name     = "eso-${each.key}"

  # Read-only on one secret path under the shared mount, plus the sys/mounts
  # read ESO's store validation (mount type/version check) needs.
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

  # Full control of the tenant's own mount (verbatim from the retired postStart).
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

# ---------------------------------------------------------------------------
# kv-v2 mounts: the shared platform mount + one per tenant
# ---------------------------------------------------------------------------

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

# ---------------------------------------------------------------------------
# Secret data (values from SOPS)
# ---------------------------------------------------------------------------

resource "vault_kv_secret_v2" "consumer" {
  for_each = var.kv_secrets
  mount    = each.value.mount == "secret" ? vault_mount.secret.path : vault_mount.tenant[each.value.mount].path
  name     = each.key

  # Write-only: secret values stay out of tfstate and plan output. The version
  # is derived from the SOPS data, so a rotation rewrites the record without a
  # manual bump (vault provider >= 5; out-of-band edits are no longer detected).
  data_json_wo         = jsonencode(each.value.data)
  data_json_wo_version = parseint(substr(sha256(jsonencode(each.value.data)), 0, 8), 16)
}

# ---------------------------------------------------------------------------
# Kubernetes-auth roles (ESO consumers + tenant stores)
# ---------------------------------------------------------------------------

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

# Break-glass admin path: exec into a pod and log in with its own SA token
# (kubectl exec -n openbao openbao-0 -- bao login -method=kubernetes
# role=openbao-admin). This is what the old postStart used; it keeps an
# authenticated admin session available even when the gateway or Authentik
# are down. The role existed pre-cutover; the TF create is the first write
# after it (self-init does not manage kubernetes-auth roles).
resource "vault_kubernetes_auth_backend_role" "openbao_admin" {
  backend                          = "kubernetes"
  role_name                        = "openbao-admin"
  bound_service_account_names      = ["openbao-serviceaccount"]
  bound_service_account_namespaces = ["openbao"]
  token_policies                   = ["openbao-admin"]
  token_ttl                        = 3600
}

# ---------------------------------------------------------------------------
# OIDC roles for tenant SSO (one per tenant with GitHub logins)
# ---------------------------------------------------------------------------

# One role per tenant whose members carry at least one GitHub login; a tenant
# without logins gets no role (mirrors the old postStart delete). The logins
# come from tenants.json `members[].user` and bind the Authentik username
# (`preferred_username`, the same string as the GitHub login).
locals {
  tenant_sso = {
    for t in var.tenants : t.tenant => {
      logins = [for m in t.members : m.user if try(m.user, null) != null]
    }
    if length([for m in t.members : m.user if try(m.user, null) != null]) > 0
  }
}

# vault_generic_endpoint instead of vault_jwt_auth_backend_role: the provider
# resource has no callback_mode field, and the value has to be written
# explicitly — role writes merge, so an omitted key leaves whatever the path
# already holds. Switched in place: terraform import
# 'vault_generic_endpoint.tenant_sso["<tenant>"]' auth/oidc/role/sso-<tenant>
# (one-time per tenant, done at cutover).
#
# client, not direct: direct mode requires a client_nonce on auth_url that the
# Web UI never sends, so the OIDC login form 400s ("Invalid role").
# ignore_absent_fields: role reads return server defaults and leftover keys, so the full read-back never matches data_json.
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
