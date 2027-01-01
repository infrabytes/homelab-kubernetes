terraform {
  # talos_machine/talos_cluster need OpenTofu >= 1.11.
  required_version = ">= 1.11"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.127.0"
    }
    talos = {
      source = "siderolabs/talos"
      # 0.13.0-beta.1 adds drain_timeout and uncordons failed drains (#718).
      # Renovate skips pre-releases; bump manually to stable once 0.13.0 ships.
      version = "0.13.0-beta.1"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0"
    }
    http = {
      source  = "hashicorp/http"
      version = "~> 3.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}
