# Cilium CNI rendered locally into a controlplane inline manifest (Talos applies it at bootstrap).
# https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium/
resource "tls_private_key" "cilium_ca" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "cilium_ca" {
  private_key_pem   = tls_private_key.cilium_ca.private_key_pem
  is_ca_certificate = true

  subject {
    common_name  = "Cilium CA"
    organization = "homelab"
  }

  validity_period_hours = 87600

  allowed_uses = [
    "key_encipherment",
    "digital_signature",
    "cert_signing",
  ]
}

resource "tls_private_key" "hubble_server" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_cert_request" "hubble_server" {
  private_key_pem = tls_private_key.hubble_server.private_key_pem

  subject {
    common_name = "*.default.hubble-grpc.cilium.io"
  }

  dns_names = ["*.default.hubble-grpc.cilium.io"]
}

resource "tls_locally_signed_cert" "hubble_server" {
  cert_request_pem   = tls_cert_request.hubble_server.cert_request_pem
  ca_private_key_pem = tls_private_key.cilium_ca.private_key_pem
  ca_cert_pem        = tls_self_signed_cert.cilium_ca.cert_pem

  is_ca_certificate = false

  validity_period_hours = 87600

  allowed_uses = [
    "key_encipherment",
    "digital_signature",
    "server_auth",
    "client_auth",
  ]
}

resource "tls_private_key" "hubble_relay_client" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_cert_request" "hubble_relay_client" {
  private_key_pem = tls_private_key.hubble_relay_client.private_key_pem

  subject {
    common_name = "*.hubble-relay.cilium.io"
  }

  dns_names = ["*.hubble-relay.cilium.io"]
}

resource "tls_locally_signed_cert" "hubble_relay_client" {
  cert_request_pem   = tls_cert_request.hubble_relay_client.cert_request_pem
  ca_private_key_pem = tls_private_key.cilium_ca.private_key_pem
  ca_cert_pem        = tls_self_signed_cert.cilium_ca.cert_pem

  is_ca_certificate = false

  validity_period_hours = 87600

  allowed_uses = [
    "key_encipherment",
    "digital_signature",
    "client_auth",
  ]
}

# Local ClientOnly render (no cluster contact), usable before bootstrap.
data "helm_template" "cilium" {
  name       = "cilium"
  repository = "https://helm.cilium.io/"
  chart      = "cilium"
  version    = var.cilium_chart_version
  namespace  = "kube-system"
  # Default kube version is too low for the chart's kubeVersion constraint without a cluster.
  kube_version = var.kubernetes_version

  # Plain `helm template` omits crds/; the inline manifest must include them.
  include_crds = true

  # Talos values (Sidero "without kube-proxy" variant); SYS_MODULE excluded and cgroup already mounted by Talos.
  values = [<<-EOT
    ipam:
      mode: kubernetes
    kubeProxyReplacement: true
    k8sServiceHost: localhost
    k8sServicePort: 7445
    l2announcements:
      enabled: true
    gatewayAPI:
      enabled: false
    # WireGuard encryption; Talos ships CONFIG_WIREGUARD and generates keys at runtime.
    encryption:
      enabled: true
      type: wireguard
      nodeEncryption: true
    # Pin Hubble certs: hubble.tls.auto generates a fresh CA each render (no cluster lookup).
    tls:
      ca:
        cert: ${base64encode(tls_self_signed_cert.cilium_ca.cert_pem)}
        key: ${base64encode(tls_private_key.cilium_ca.private_key_pem)}
    # Agent metrics on :9962; chart ServiceMonitors carry the `k8s_app`/`io_cilium_app` labels dashboards filter on and keep cilium_dashboard_families.
    prometheus:
      enabled: true
      serviceMonitor:
        enabled: true
        # Local render: skip CRD validation.
        trustCRDsExist: true
        metricRelabelings:
          - action: keep
            sourceLabels: [__name__]
            regex: "${join("|", local.cilium_dashboard_families)}"
    # Six dashboard ConfigMaps in kube-system; imported by platform/observability/dashboards.
    dashboards:
      enabled: true
    hubble:
      # :9965 metrics for the Hubble dashboards; namespace labels only except http (workload) to bound cardinality.
      # port-distribution off: 649 series for one panel.
      metrics:
        enabled:
          - flow:labelsContext=source_namespace,destination_namespace
          - drop:labelsContext=source_namespace,destination_namespace
          - tcp:labelsContext=source_namespace,destination_namespace
          # query adds the DNS name label Top 10 queries groups by; ignoreAAAA halves cardinality.
          - dns:query;ignoreAAAA;labelsContext=source_namespace,destination_namespace
          # http groups by workload in its dashboard; pair labels would multiply series elsewhere.
          - http:labelsContext=source_namespace,destination_namespace,source_workload,destination_workload
          - icmp:labelsContext=source_namespace,destination_namespace
        dashboards:
          enabled: true
        serviceMonitor:
          enabled: true
          trustCRDsExist: true
      tls:
        auto:
          enabled: false
        server:
          cert: ${base64encode(tls_locally_signed_cert.hubble_server.cert_pem)}
          key: ${base64encode(tls_private_key.hubble_server.private_key_pem)}
      relay:
        enabled: true
        tls:
          client:
            cert: ${base64encode(tls_locally_signed_cert.hubble_relay_client.cert_pem)}
            key: ${base64encode(tls_private_key.hubble_relay_client.private_key_pem)}
        # 2026-08-27..09-10 (Grafana Cloud, 13d22h): request = p95 rounded up, limit = max(1.5x, 1.25x peak); CPU requests only.
        resources:
          requests:
            cpu: 10m
            memory: 64Mi
          limits:
            memory: 96Mi
    # L2 leader-election rate limit; 16/32 for homelab lease count.
    k8sClientRateLimit:
      qps: 16
      burst: 32
    # 2026-08-27..09-10 (Grafana Cloud, 13d22h): request = p95 rounded up, limit = max(1.5x, 1.25x peak); CPU requests only.
    resources:
      requests:
        cpu: 140m
        memory: 448Mi
      limits:
        memory: 672Mi
    operator:
      dashboards:
        enabled: true
      prometheus:
        serviceMonitor:
          enabled: true
          trustCRDsExist: true
          metricRelabelings:
            - action: keep
              sourceLabels: [__name__]
              regex: "${join("|", local.cilium_dashboard_families)}"
      resources:
        requests:
          cpu: 20m
          memory: 192Mi
        limits:
          memory: 288Mi
    envoy:
      resources:
        requests:
          cpu: 20m
          memory: 64Mi
        limits:
          memory: 96Mi
    securityContext:
      capabilities:
        ciliumAgent:
          - CHOWN
          - KILL
          - NET_ADMIN
          - NET_RAW
          - IPC_LOCK
          - SYS_ADMIN
          - SYS_RESOURCE
          - DAC_OVERRIDE
          - FOWNER
          - SETGID
          - SETUID
        cleanCiliumState:
          - NET_ADMIN
          - SYS_ADMIN
          - SYS_RESOURCE
    cgroup:
      autoMount:
        enabled: false
      hostRoot: /sys/fs/cgroup
  EOT
  ]
}
