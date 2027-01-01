# Grafana MCP server

Chart app `grafana-mcp` (release `grafana-mcp` in `observability`,
`grafana-community/grafana-mcp`, pinned `targetRevision`). Streamable HTTP on
`/mcp` (port 8000; `/healthz` at root), talking to local Grafana
(`grafana-service:3000`).

`grafana/grafana-mcp` is deprecated and bundles mcp-grafana 0.8.2, predating
caller auth (`--server-auth-token`), `--allowed-hosts` and `--disable-api`;
`grafana-community` is the maintained continuation whose appVersion tracks the
image, so the server follows the chart `targetRevision` under Renovate.

## Exposure and auth

LAN-only HTTPRoute `grafana-mcp.icaninto.space` on the `grafana-mcp-https`
listener (RFC1918 gateway IP — Cloudflare record must stay DNS-only). `/mcp`
requires `Authorization: Bearer <caller token>` (401 without) and strips the
header before any Grafana request; `/healthz` and `/metrics` stay unauthenticated
at the server root by upstream design. Kubelet probes use `tcpSocket` because HTTP probes fail Host
validation (kubelet sends the pod IP as Host).

Read-only: `disableWrite` (`--disable-write`) + `--disable-api` drop the mutating
and raw-API tool groups; the Grafana service account has only Viewer — direct
`POST /api/dashboards/db` with that token gets 403. `disabledCategories` drops
tool groups whose plugins (oncall, incident, snapshot, asserts) and image renderer
are absent; `--usage-stats=disabled` suppresses upstream telemetry.

`--allowed-hosts` replaces the loopback-only default implied by
`--address 0.0.0.0:8000`, listing the LAN host and
`grafana-mcp.observability.svc.cluster.local:8000` — middleware compares `Host`
literally and the alert-triage sandbox (`platform/alert-triage`) calls the Service
directly in-cluster.

## Credentials

`grafana-mcp-credentials` in `observability` is Terraform-owned (`infra/addons`),
not ESO: `grafana-token` (Grafana service account) and `server-token` (caller
bearer), from `infra/secrets.sops.yaml` as `grafana_mcp_service_account_token`
and `grafana_mcp_server_token`.

Create the service account once (no Grafana IaC path):

```sh
kubectl -n observability port-forward --address 127.0.0.1 svc/grafana-service 13300:3000
# SA:     POST /api/serviceaccounts {"name":"grafana-mcp","role":"Viewer","isDisabled":false}
# token:  POST /api/serviceaccounts/<id>/tokens {"name":"grafana-mcp-lan","secondsToLive":0}
```

Authenticate with Grafana admin break-glass credentials; record `key` as
`grafana_mcp_service_account_token`. Caller token: `openssl rand -hex 32`, stored
as `grafana_mcp_server_token`.

Rotate: mint new value, `sops set --value-file`, PR (Atlantis applies the
Secret), then `kubectl -n observability rollout restart deploy/grafana-mcp` (a
Secret change alone does not roll pods). Update Pi's config in the same step for
the caller token.

The chart must never mint this token itself: `serverAuth.tokenSecret` in
`application.yaml` points at this Secret. At its default (`serverAuth.token:
""`), chart 0.29 renders its own `grafana-mcp` Secret with a random
`server-token` plus a second `MCP_GRAFANA_SERVER_TOKEN` env entry ahead of any
`envValueFrom` one; first entry wins, so callers sending the token above get 401
while the random value works (2026-10-25, chart 0.29.0). Same for `alert-triage`:
its sandboxes send this token.

## Pi wiring

Pi reads user servers from `~/.pi/agent/mcp.json` (project: `.pi/mcp.json`);
`~/.config/mcp/mcp.json` is not a Pi path. Route is LAN-only and the host resolver
has no `*.icaninto.space`, so point the name at the gateway first:

```sh
echo '192.168.0.200 grafana-mcp.icaninto.space' | sudo tee -a /etc/hosts
```

```json
{
  "mcpServers": {
    "grafana": {
      "url": "https://grafana-mcp.icaninto.space/mcp",
      "headers": { "Authorization": "Bearer ${GRAFANA_MCP_SERVER_TOKEN}" }
    }
  }
}
```

Pi expands `${GRAFANA_MCP_SERVER_TOKEN}` from the environment, or runs the `!`
command form without one (keeps the token out of the file):

```json
"headers": { "Authorization": "!sops -d --extract '[\"grafana_mcp_server_token\"]' /path/to/repo/infra/secrets.sops.yaml | sed 's/^/Bearer /'" }
```

## Future: network policy

`observability` is not in the netpol phase-1 table, so no policy work today. A
default-deny here would need ingress from gateway `ingress` entity on 8000, egress
to `grafana-service:3000` + DNS.
