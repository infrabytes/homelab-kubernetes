# tailscale-operator

Tailscale Operator (chart `tailscale-operator`, `pkgs.tailscale.com/helmcharts`)
with in-process API server proxy enabled.

## Prerequisites (Tailscale admin console)

1. Enable MagicDNS and HTTPS certificates.
2. Tag owners `tag:k8s-operator: ["autogroup:admin"]`,
   `tag:k8s: ["tag:k8s-operator"]`.
3. Create an OAuth client (write scope: General/Services, Devices/Core, Keys/Auth
   Keys; tagged `tag:k8s-operator`); record ID and secret.
4. ACL `grants` permitting `tcp:443` to `tag:k8s-operator` (and `tag:k8s`).

## OAuth credentials

OpenBao `secret/tailscale-operator` (`client_id`, `client_secret`), written by
hand via `bao` CLI (see openbao README); ESO syncs it into Secret `operator-oauth`
in namespace `tailscale` (`creationPolicy: Owner`). The pod crash-loops until ESO
creates that Secret after first deploy — expected, self-heals in seconds.

## Tailnet hostnames

Layer-7 `Ingress` only (`ingressClassName: tailscale`): the operator runs Tailscale
Serve in a proxy pod and auto-provisions the MagicDNS name + Let's Encrypt cert —
no Service annotations, no manual `tailscale serve`.

- `tailscale-operator.<tailnet>.ts.net` — API server proxy for kubectl.
- `headlamp.<tailnet>.ts.net` — Headlamp
  (`platform/headlamp/tailnet-ingress.yaml` → `headlamp:80`).

## Gateway reachability (subnet router)

`connector.yaml` declares a `Connector` (`lan-subnet-router`, hostname
`homelab-subnet-router`, tag `tag:k8s`) advertising **only the gateway VIPs
`192.168.0.200/32` (Talos) and `192.168.0.23/32` (windrunner)** — never the LAN
subnet. Remote browsers reach the gateways' LAN-only vhosts and private SeaweedFS
endpoints; the Authentik issuer's public record uses the windrunner public edge.
Everything else on the LAN stays unreachable; gateway HTTPS vhosts are, gated by
ACL grants below. Operator reconciles proxy StatefulSet `ts-lan-subnet-router-*`.

One-time admin-console steps:

1. Approve advertised `192.168.0.200/32` and `192.168.0.23/32` (Machines →
   `homelab-subnet-router` → route settings) or add `autoApprovers.routes`.
2. Keep ACL `grants` deliberate: `tcp:443` to `tag:k8s-operator`/`tag:k8s` is the
   only control point (routes are IP prefixes; ACL cannot filter hostnames).

Verify from a tailnet device:

```sh
ping 192.168.0.200                 # the gateway L2 IP
curl -sI https://bao.icaninto.space
```

## kubectl from the tailnet

```sh
tailscale configure kubeconfig https://tailscale-operator.<tailnet>.ts.net
kubectl get nodes
```

Owner's Tailscale identity is bound to `cluster-admin` via `ts-cluster-admin`
ClusterRoleBinding in `rbac.yaml`.

## Files

- `application.yaml` — ArgoCD Helm chart app (tailscale-operator 1.102.3,
  `apiServerProxyConfig.mode: "true"`).
- `external-secret.yaml` — ESO ExternalSecret (`operator-oauth` from OpenBao).
- `namespace.yaml` — `tailscale` namespace,
  `pod-security.kubernetes.io/enforce: privileged` (proxy pods are privileged;
  Talos baseline PSA rejects them otherwise).
- `connector.yaml` — subnet-router `Connector` advertising only
  `192.168.0.200/32` and `192.168.0.23/32`.
