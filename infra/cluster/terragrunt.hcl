include "root" {
  path = find_in_parent_folders("root.hcl")
}

locals {
  env = read_terragrunt_config(find_in_parent_folders("env.hcl"))
}

# Serialize applies: parallel node upgrades would drop all Longhorn replicas or risk etcd quorum.
terraform {
  extra_arguments "serialize_apply" {
    commands  = ["apply"]
    arguments = ["-parallelism=1"]
  }
}

inputs = local.env.locals.cluster
