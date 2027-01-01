# Velero

Chart app `velero` (`vmware-tanzu/velero`, pinned `targetRevision`), namespace
`velero`. ESO-owned `cloud-credentials` Secret (`platform/velero/`) feeds the BSL
credential ref and node-agent `AWS_SHARED_CREDENTIALS_FILE`.

## Data path

kopia filesystem backup only (`snapshotsEnabled: false`, no CSI plugin, no
VolumeSnapshotClasses): node-agent reads Longhorn volumes directly. Velero skips
HostPath/secret/configmap volumes itself (`GetVolumesByPod`, v1.18.2), so
host-mounted DaemonSets (node-exporter, alloy) need no exclude annotations. The
server image omits the aws plugin, hence the `velero-plugin-for-aws` init
container.

Schedule CR `velero-daily-all` (chart prefixes the release name) must stay exact:
it is the `schedule` metric label regex-matched by
`platform/observability/alerting/infra-health.yaml`.

## Sizing (initial 2026-09-27 — re-measure two weeks after cutover)

| Container | Requests | Limits | Why |
|---|---|---|---|
| velero server | 10m / 256Mi | 640Mi mem | orchestrates backup; kopia dedup peak over ~5Gi Longhorn data is bounded |
| node-agent (per node) | 50m / 64Mi | 256Mi mem | kopia hashing/compression during backup |
| aws plugin init + CRD-upgrade hook | 10m / 32Mi | 48Mi mem | one-shot / `velero install --crds-only` |

No CPU limits (house style). Re-derive memory pairs from VictoriaMetrics p95
after two weeks of 03:30 runs.

## Decisions

- **grafana-pg rests on the Velero fileset alone.** Its Postgres PVC is copied
  crash-consistently (no fsfreeze, no Postgres awareness); that kopia fileset is
  its only copy — no PITR, restore returns to the last fileset. A second copy
  needs a bucket-scoped S3 key, never the state-bucket admin pair.
- **Volume skips are a Velero resource policy**, referenced from the schedule
  template (`configMaps.resource-policies` -> `spec.template.resourcePolicy`);
  scheduled and `--from-schedule` backups inherit them:
  - `emptyDir`: control-plane static-pod `tmp`/`run` volumes have no kubelet host
    path (API mirror pod UID never matches kubelet's config-hash pod dir), so
    every attempt failed the PVB exposer and left backups `PartiallyFailed`
    (stale-backup alert keys on `Completed` only). Also silences ~60/run
    `Skip pod volume scratch` warnings from completed kopia maintenance jobs.
  - `nfs-nas`: enforced at the backup layer regardless of pod annotations.
- **nfs-nas excludes stay in chart `podAnnotations` too** (belt & braces, one-off
  exclusions): vmsingle/Loki pods belong to other ArgoCD Applications, so a patch
  from `platform/velero/` would fight their `selfHeal`. Volume names:
  `server-volume` (vmsingle), `storage` (Loki).
- **Dedicated bucket-scoped key**, not the state-bucket admin pair: the SeaweedFS
  policy for `velero_access_key` only reaches `homelab-kubernetes-backups`.
