terraform {
  # hashicorp/vault 5.x requires OpenTofu >= 1.11.
  required_version = ">= 1.11"

  required_providers {
    # Stock hashicorp/vault drives OpenBao (same API); openbao/terraform-provider-vault has no releases.
    vault = {
      source  = "hashicorp/vault"
      version = "~> 5.0"
    }
  }
}
