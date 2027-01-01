include "root" {
  path = find_in_parent_folders("root.hcl")
}

locals {
  env = read_terragrunt_config(find_in_parent_folders("env.hcl"))
}

# Order-independent: no dependencies; runs in parallel in apply --all.

inputs = local.env.locals.grafana_cloud
