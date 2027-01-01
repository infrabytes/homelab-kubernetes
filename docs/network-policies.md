# NetworkPolicies

Supplemental policies chart values cannot express, plus per-namespace
ingress default-denies making chart port-scoped allows binding.

## Posture

Every covered namespace gets:

1. chart network policies via chart values;
2. committed `default-deny-ingress` NetworkPolicy (`podSelector: {}`,
   `policyTypes: [Ingress]`), making the chart's port list binding (undeclared
   ports are otherwise reachable from any source);
3. per-pod egress from observed flows: chart values where they exist, Cilium
   only for edges plain NetworkPolicy cannot name;
4. supplements beside their component (`platform/<component>/`), one per file,
   for what chart values cannot express.

## Verified rules

**Policies match post-DNAT pod and port, both directions.** Traffic to a
Service matches the backend pod + container port, never the Service frontend
port; egress toward a Service must allow its `targetPort`, named ports resolve
against destination pod container ports. Example: `kubernetes` Service
advertises 443; API traffic must allow 6443.

**Standalone Envoy Gateway proxy pods are datapath peers, not the gateway VIP.**
On Talos: two proxy pods in `envoy-gateway-system`, selected by
`gateway.envoyproxy.io/owning-gateway-name: homelab` and
`gateway.envoyproxy.io/owning-gateway-namespace: gateway`; Gateway Service is a
Cilium LB-IPAM `LoadBalancer` (192.168.0.200) in front:

- `from` selectors must select those pods (`*-allow-gateway-ingress.yaml`), not
  Cilium host-network `ingress`/`remote-node` entities;
- `ext_authz` dials backend Service pod IPs directly: allow all Envoy replicas,
  not just the client node's; a missing replica drops half the checks, Envoy
  Gateway fails closed (5s timeout, then 403);
- through the Gateway, client egress policy applies to the HTTPRoute backend
  pod/port; VIP- or node-targeted rules are inert. Authentik UI reachability:
  the authentik server pod on 9000 (`authentik-allow-gateway-ingress.yaml`);
- a pod calling out through the Gateway (Headlamp, OpenBao fetching the
  Authentik issuer) is authorized against backend pod identity; only a Cilium
  rule matching those pods works. Plain NetworkPolicy on backend pods, VIP
  `toCIDR` and `toEntities: [ingress]` each get envoy 403 `Access denied`
  (`headlamp-allow-authentik-egress.yaml`,
  `openbao-allow-authentik-egress.yaml`).

**Kubelet probes need no allow.** Cilium auto-adds
`Allow Ingress reserved:host ANY` to every endpoint; default-deny cannot break
liveness/readiness checks.

**Chart ingress rules select pods, not identities.**
`from: [{namespaceSelector: {}}]` reads as "allow everything" but matches only
pods in namespaces, not host-network peers like the Gateway. Port-scoped rules
(ports, no `from`) keep API-server/gateway traffic working; see cert-manager and
external-secrets policies.

## Conventions

- One file per policy. Supplements `<workload>-allow-<what>.yaml`; namespace
  default-deny `<namespace>-default-deny-ingress.yaml`, object name
  `default-deny-ingress`.
- Additive: network policies union, so a narrow allow supplements
  chart-rendered policies instead of restating them.
- Each file names its chart and why chart values could not express the rule.
- CiliumNetworkPolicy only for `toEntities`/`fromEntities` (`kube-apiserver`,
  `host`, `remote-node`, `ingress`) or a Gateway-reached peer (pod selector
  there matches only as Cilium identity rule); other namespace/pod selectors
  with ports belong in plain NetworkPolicy.

## Covered namespaces (phase 1)

| Namespace | Chart values | Supplements here |
| --- | --- | --- |
| `cert-manager` | controller, webhook and cainjector `networkPolicy` | `cert-manager-default-deny-ingress.yaml` |
| `external-secrets` | controller, webhook and cert-controller `networkPolicy`: DNS, OpenBao 8200 | `external-secrets-allow-apiserver-egress.yaml`, `external-secrets-default-deny-ingress.yaml` |
| `openbao` | `server.networkPolicy`: DNS, raft 8201 | `openbao-allow-apiserver-egress.yaml`, `openbao-allow-authentik-egress.yaml` (Cilium: identity rule to Authentik server pods on 9000, else Gateway denies issuer 403), `openbao-allow-gateway-ingress.yaml`, `openbao-default-deny-ingress.yaml` |
| `headlamp` | — (no chart `networkPolicy` values) | `headlamp-default-deny-ingress.yaml`, `headlamp-allow-gateway-ingress.yaml`, `headlamp-allow-tailnet-ingress.yaml`, `headlamp-allow-egress.yaml` (DNS + issuer's gateway VIP on 443), `headlamp-allow-authentik-egress.yaml` (Cilium: identity rule to Authentik server pods on 9000, else Gateway denies issuer 403), `headlamp-allow-apiserver-egress.yaml` |
| `hubble-observer` | `ciliumNetworkPolicy`: relay egress, cf2cnp ingress from cluster/world | `hubble-observer-allow-relay-egress.yaml`, `hubble-observer-allow-dns-egress.yaml`, `hubble-observer-cf2cnp-allow-envoy-ingress.yaml`, `hubble-observer-default-deny-ingress.yaml` |
| `longhorn-system` | longhorn's internal policies (`restrictInternalTraffic`) | `longhorn-manager-allow-metrics.yaml` |
| `alert-triage` | — (Argo Events renders none; sandbox pods get controller-managed `SandboxTemplate.spec.networkPolicy`: DNS, `grafana-mcp` 8000, Loki 3100 for gates/memory, API server 6443, internet 443 (npm, models, Discord, GitHub); breaking-change sandbox: DNS + 443 only) | `alert-triage-default-deny-ingress.yaml`, `alert-triage-eventsource-allow-grafana-ingress.yaml`, `alert-triage-eventbus-allow-clients-ingress.yaml`, `alert-triage-eventsource-allow-egress.yaml`, `alert-triage-sensor-allow-egress.yaml`, `alert-triage-sensor-allow-apiserver-egress.yaml` (Cilium, API-server entity), `alert-triage-allow-monitoring-ingress.yaml` |
| `authentik` | — (no chart `networkPolicy` values) | `authentik-allow-gateway-ingress.yaml` (Cilium, Envoy proxy pod selector → 9000, also forward-auth checks for gated UIs + `/outpost.goauthentik.io` flow paths), `authentik-allow-metrics.yaml` (Alloy → 9300), `authentik-allow-egress.yaml` (Cilium: DNS, in-namespace Postgres 5432, SMTP submission 587/465/2525, API server 443/6443 for outpost controller) |

Known gaps inside covered namespaces:

- cert-manager's one-shot `startupapicheck` hook Job: no network-policy values,
  not selected by the chart's podSelectors.
- `alert-triage` EventBus: no egress policy (NATS needs none); controller pod
  egress unrestricted yet. Only EventSource/Sensor locked down (edges known up
  front, not audited).
- Ingress stays source-unrestricted on declared ports by design; tightening
  needs `fromEntities` for API-server/Gateway traffic, a later phase.
- `authentik` has no namespace-wide `default-deny-ingress`: its policies select
  the authentik pods, so shared-namespace CloudNativePG keeps operator, backup
  and S3 edges (not modelled yet). Add the namespace deny with those CNPG edges.

## Phase 2 backlog

- Rung 2, chart-value workloads: `external-dns`, k8s-monitoring stack
  (`alloy-metrics` — including static scrape of PVE hosts' node_exporter on
  192.168.0.11-14:9100 — `alloy-logs`, `kube-state-metrics`, `node-exporter`),
  `spegel`, both ARC charts, longhorn manager + CSI metrics edges.
- Rung 3, raw manifests: `metrics-server`, `kubelet-serving-cert-approver`,
  `kube-system` (cilium, coredns, hubble-relay, hubble-ui, Gateway envoy).
- Rung 4: `CiliumClusterwideNetworkPolicy` default-deny.
- `argocd`: tighten `argocd-server` allow-all ingress, restrict repo-server
  egress; needs `global.networkPolicy.create: false` + per-component re-enables
  in `infra/addons/main.tf`, then manual `terragrunt apply`; hence not phase 1.
- Namespace-level egress default-denies (phase 1 restricts egress only where a
  chart's policy selects pods).
- Tenant namespaces (`charts/tenant-access`, `pdeu`), unmanaged namespaces
  (`pi-sandbox`, `kagent`, `agent-sandbox-system`).
