provider "proxmox" {
  endpoint = var.proxmox_endpoint

  # Empty values become null so the provider falls back to PROXMOX_VE_* env vars.
  api_token = var.proxmox_api_token != "" ? var.proxmox_api_token : null
  username  = var.proxmox_username != "" ? var.proxmox_username : null
  password  = var.proxmox_password != "" ? var.proxmox_password : null

  insecure = var.proxmox_insecure
}

provider "talos" {}

# Used only by data.helm_template (ClientOnly render; never contacts a cluster).
provider "helm" {}
