include "root" {
  path = find_in_parent_folders("root.hcl")
}

locals {
  env = read_terragrunt_config(find_in_parent_folders("env.hcl"))
}

# No dependencies block: with execution_order_group it blocks the global apply (runatlantis/atlantis#5791).
# Cold bootstrap: re-plan after ArgoCD syncs OpenBaoCluster and self-init creates the AppRole.
errors {
  retry "bao_not_ready" {
    retryable_errors = [
      ".*connection refused.*",
      ".*no such host.*",
      ".*dial tcp .*: connect.*",
      ".*connection reset by peer.*",
    ]
    max_attempts       = 10
    sleep_interval_sec = 30
  }
}

inputs = local.env.locals.openbao_config
