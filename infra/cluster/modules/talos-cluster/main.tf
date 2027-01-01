resource "talos_machine_secrets" "this" {}

locals {
  # Talos 1.14+ multi-document config: v1alpha1 patches must target the new documents,
  # applied at generation time before the config reaches talos_machine.
  config_patches = {
    for key, node in var.nodes : key => concat(
      [
        templatefile("${path.module}/templates/node-config.yaml.tmpl", {
          hostname = node.hostname
          # Fall back to /dev/sda so the UnattendedInstallConfig selector is always set.
          install_disk   = node.install_disk == null || node.install_disk == "" ? "/dev/sda" : node.install_disk
          install_img    = node.install_img
          ip_address     = format("%s/%d", node.ipv4_address, node.ipv4_prefix)
          gateway        = node.ipv4_gateway
          dns_servers    = node.dns_servers
          interface_name = node.mac_address != "" ? format("enx%s", lower(replace(node.mac_address, ":", ""))) : "eth0"
          node_labels    = node.node_labels
          node_taints    = node.node_taints
        })
      ],
      # Stream Talos logs as json_lines to Alloy on the node IP (hostNetwork).
      # https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/logging-and-telemetry/logging
      var.talos_log_enabled ? [
        yamlencode({
          machine = {
            logging = {
              destinations = [
                {
                  endpoint  = "tcp://${node.ipv4_address}:${var.talos_log_port}/"
                  format    = "json_lines"
                  extraTags = { node = node.hostname }
                }
              ]
            }
          }
        })
      ] : [],
      # Controlplanes only: disable Flannel and kube-proxy (Cilium replaces both; L2 needs kube-proxy replacement).
      node.role == "controlplane" ? [
        yamlencode({
          apiVersion = "v1alpha1"
          kind       = "KubeFlannelCNIConfig"
          "$patch"   = "delete"
        }),
        yamlencode({
          apiVersion = "v1alpha1"
          kind       = "KubeProxyConfig"
          enabled    = false
        })
      ] : [],
      # Rotate kubelet serving certs so metrics-server needs no --kubelet-insecure-tls.
      # https://docs.siderolabs.com/kubernetes-guides/monitoring-and-observability/deploy-metrics-server
      [
        yamlencode({
          apiVersion = "v1alpha1"
          kind       = "KubeletConfig"
          extraArgs = {
            "rotate-server-certificates" = "true"
          }
        })
      ],
      # Retain unpacked layers so nodes can serve images to peers (Spegel).
      # https://docs.siderolabs.com/kubernetes-guides/advanced-guides/spegel
      [
        yamlencode({
          machine = {
            files = [
              {
                path    = "/etc/cri/conf.d/20-customization.part"
                op      = "create"
                content = "[plugins.\"io.containerd.cri.v1.images\"]\n  discard_unpacked_layers = false\n"
              }
            ]
          }
        })
      ],
      # Encrypted swap on the whole scsi2 disk + zswap, on all nodes.
      # https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/storage-and-disk-management/swap
      [
        yamlencode({
          apiVersion = "v1alpha1"
          kind       = "SwapVolumeConfig"
          name       = "swap"
          provisioning = {
            diskSelector = {
              match = "'/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi2' in disk.symlinks"
            }
            # minSize is a floor; maxSize unset grows to fill the disk.
            minSize = "3GiB"
          }
          encryption = {
            provider = "luks2"
            keys = [
              {
                # nodeID key (node UUID + partition label); TPM needs a Secure Boot UKI, which this cluster lacks.
                slot   = 0
                nodeID = {}
              }
            ]
          }
        })
      ],
      [
        yamlencode({
          apiVersion      = "v1alpha1"
          kind            = "ZswapConfig"
          maxPoolPercent  = 20
          shrinkerEnabled = true
        })
      ],
      # Let the kubelet use swap.
      # https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/storage-and-disk-management/swap#kubernetes-and-swap
      [
        yamlencode({
          apiVersion = "v1alpha1"
          kind       = "KubeletConfig"
          config = {
            memorySwap = {
              swapBehavior = "LimitedSwap"
            }
          }
        })
      ],
      # Worker-only Longhorn disk: scsi1 mounted at /var/mnt/longhorn.
      # https://docs.siderolabs.com/kubernetes-guides/csi/longhorn
      node.role == "worker" ? [
        yamlencode({
          apiVersion = "v1alpha1"
          kind       = "UserVolumeConfig"
          name       = "longhorn"
          volumeType = "disk"
          provisioning = {
            diskSelector = {
              match = "'/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1' in disk.symlinks"
            }
          }
        })
      ] : [],
      # Controlplane-only docs; inline manifests apply in order (Gateway API CRDs before Cilium).
      node.role == "controlplane" ? [
        # Talos 1.15+ EtcdMemberConfig replaces .cluster.etcd.
        # https://docs.siderolabs.com/kubernetes-guides/monitoring-and-observability/etcd-metrics
        yamlencode({
          apiVersion = "v1alpha1"
          kind       = "EtcdMemberConfig"
          extraArgs = {
            "listen-metrics-urls" = "http://0.0.0.0:2381"
          }
        }),
        # Talos replaces the whole `configuration` blob on merge (verified); restate the health allowlist.
        yamlencode({
          apiVersion = "v1alpha1"
          kind       = "KubeAuthenticationConfig"
          configuration = {
            anonymous = {
              conditions = [
                { path = "/livez" },
                { path = "/readyz" },
                { path = "/healthz" },
              ]
              enabled = true
            }
            jwt = [
              {
                issuer = {
                  url       = "https://authentik.icaninto.space/application/o/headlamp/"
                  audiences = ["headlamp"]
                }
                claimMappings = {
                  username = {
                    claim  = "preferred_username"
                    prefix = "oidc:"
                  }
                }
              },
            ]
          }
        }),
        yamlencode({
          apiVersion = "v1alpha1"
          kind       = "KubeInlineManifestConfig"
          name       = "gateway-api-crds"
          manifest   = var.gateway_api_inline_manifest
        }),
        yamlencode({
          apiVersion = "v1alpha1"
          kind       = "KubeInlineManifestConfig"
          name       = "cilium"
          manifest   = var.cilium_inline_manifest
        }),
      ] : []
    )
  }
}

# kubernetes_version sets bootstrap image tags; running nodes upgrade via talos_cluster.
data "talos_machine_configuration" "this" {
  for_each = var.nodes

  cluster_name       = var.cluster_name
  cluster_endpoint   = var.cluster_endpoint
  machine_type       = each.value.role == "controlplane" ? "controlplane" : "worker"
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  talos_version      = var.talos_version
  kubernetes_version = var.kubernetes_version
  config_patches     = local.config_patches[each.key]
}

# Ephemeral admin kubeconfig for cordon+drain; never persisted to state or disk.
ephemeral "talos_cluster_kubeconfig" "drain" {
  cluster_name    = var.cluster_name
  machine_secrets = talos_machine_secrets.this.machine_secrets
  endpoint        = var.cluster_endpoint
}

# Ordering gate: VM before config apply. Keep as a resource edge; module-level depends_on
# defers data sources on pending VM changes (unknown talosconfig at plan).
resource "terraform_data" "node_vm" {
  for_each = var.vm_ids
  input    = each.value
}

# Applies machine config and upgrades Talos in place on image change. ignore_kubernetes_upgrade_drift
# keeps k8s image tags (owned by talos_cluster) out of the drift hash. Controlplanes before workers
# (workers serialize via -parallelism=1); drain_timeout 20m > provider 5m for Longhorn teardown.
resource "talos_machine" "controlplane" {
  for_each = { for k, v in var.nodes : k => v if v.role == "controlplane" }

  depends_on = [terraform_data.node_vm]

  node                            = each.key
  image                           = each.value.install_img
  machine_configuration           = data.talos_machine_configuration.this[each.key].machine_configuration
  client_configuration            = talos_machine_secrets.this.client_configuration
  kubeconfig_wo                   = ephemeral.talos_cluster_kubeconfig.drain.kubeconfig_raw
  drain_on_upgrade                = each.value.drain_on_upgrade
  drain_timeout                   = "20m"
  ignore_kubernetes_upgrade_drift = true
}

resource "talos_machine" "worker" {
  for_each = { for k, v in var.nodes : k => v if v.role == "worker" }

  depends_on = [talos_machine.controlplane, terraform_data.node_vm]

  node                            = each.key
  image                           = each.value.install_img
  machine_configuration           = data.talos_machine_configuration.this[each.key].machine_configuration
  client_configuration            = talos_machine_secrets.this.client_configuration
  kubeconfig_wo                   = ephemeral.talos_cluster_kubeconfig.drain.kubeconfig_raw
  drain_on_upgrade                = each.value.drain_on_upgrade
  drain_timeout                   = "20m"
  ignore_kubernetes_upgrade_drift = true
}

locals {
  controlplane_ips      = [for k, v in var.nodes : k if v.role == "controlplane"]
  first_controlplane_ip = local.controlplane_ips[0]
}

# Bootstraps etcd (idempotent) and owns Kubernetes upgrades via Talos upgrade-k8s.
resource "talos_cluster" "this" {
  depends_on = [
    talos_machine.controlplane,
    talos_machine.worker,
  ]

  client_configuration = talos_machine_secrets.this.client_configuration
  node                 = local.first_controlplane_ip
  control_plane_nodes  = local.controlplane_ips
  kubernetes_version   = var.kubernetes_version
}

data "talos_client_configuration" "this" {
  cluster_name         = var.cluster_name
  client_configuration = talos_machine_secrets.this.client_configuration
  nodes                = keys(var.nodes)
  endpoints            = local.controlplane_ips
}

resource "talos_cluster_kubeconfig" "this" {
  depends_on = [talos_cluster.this]

  client_configuration = talos_machine_secrets.this.client_configuration
  node                 = local.first_controlplane_ip
}
