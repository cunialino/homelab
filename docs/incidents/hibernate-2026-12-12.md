# Hibernation 2026-12-12

Cluster hibernated ahead of a Cilium routing-mode change (native -> VXLAN tunnel).
Baseline replica counts: `docs/incidents/hibernate-baseline.txt`.

## Why Flux was suspended

Scaling workloads to zero is not enough on its own. The root `flux-system`
Kustomization reconciles `clusters/`, which re-applies every child
`Kustomization` manifest, and that **resets `spec.suspend` on the children**. Observed
directly: suspending `postgres` alone at ~09:51 was undone at 09:53:16 by the parent
reconcile, which also stripped `cnpg.io/hibernation` and brought all three PG pods back.

So the root Kustomization has to be suspended first, then the children. Restore in the
reverse order or the same race undoes the wake-up.

Second trap: the Flux Kustomization name is not the namespace name. `crypto-batcher`
is owned by the Kustomization called `batcher`, `crypto-collector` by `collector`. Suspending
by namespace name silently no-ops and the workload reappears — this happened and had to
be corrected. Enumerate with
`kubectl -n flux-system get kustomization -o custom-columns=N:.metadata.name,S:.spec.suspend`
rather than guessing.

## Suspended — restore in this order

HelmReleases first (they are children of their Kustomizations), then Kustomizations,
and `flux-system` last so it does not clobber the ones just resumed.

```bash
# 1. HelmReleases
kubectl -n arc-runners patch hr arc-controller arc-scale-set-crypto arc-scale-set-homelab \
  --type=merge -p '{"spec":{"suspend":false}}'
kubectl -n lakekeeper  patch hr lakekeeper --type=merge -p '{"spec":{"suspend":false}}'
kubectl -n monitoring  patch hr alloy loki prometheus --type=merge -p '{"spec":{"suspend":false}}'
kubectl -n nats        patch hr nack nats-cluster --type=merge -p '{"spec":{"suspend":false}}'
kubectl -n openwebui   patch hr openwebui --type=merge -p '{"spec":{"suspend":false}}'
kubectl -n oxicloud    patch hr oxicloud --type=merge -p '{"spec":{"suspend":false}}'

# 2. Kustomizations (NOT flux-system yet)
kubectl -n flux-system patch kustomization garage monitoring nats ntfy postgres \
  ddg-search arc-runners batcher collector graphiti immich lakekeeper openwebui \
  oxicloud vikunja manga arc-runners-crypto --type=merge -p '{"spec":{"suspend":false}}'

# 3. Root, last
kubectl -n flux-system patch kustomization flux-system --type=merge -p '{"spec":{"suspend":false}}'
```

## Scale-backs that Flux does NOT cover

CNPG uses an annotation rather than a replica count, so resuming Flux will not wake it:

```bash
kubectl -n cnpg-system annotate cluster pg-cluster cnpg.io/hibernation-
```

Verify with `kubectl -n cnpg-system get cluster pg-cluster` — expect 3/3 healthy,
all six PVCs (`pg-cluster-{1,2,3}` plus `-wal`) still Bound.

The sanitize CronJob was suspended separately:

```bash
kubectl -n manga patch cronjob manga-sanitize -p '{"spec":{"suspend":false}}'
```

## Bring-up order (mirror of shutdown)

1. CNPG — un-hibernate, wait for 3/3 and primary elected.
2. Garage — `kubectl -n garage scale deploy/garage --replicas=1`, wait for
   `/garage -c /etc/garage/garage.toml status` to report one healthy node before
   starting its clients.
3. `crypto-batcher/iceberg-batcher` (the only Garage S3 consumer).
4. Everything else; Flux reconciles most of it once resumed.

## Left running on purpose

- `longhorn-system/*` — storage plane; scaling it would orphan every volume.
- `kube-system/*` — coredns, cilium-operator, hubble, metrics-server.
- `flux-system/*` controllers, `cnpg-system` operator, `keda/*`.
- `tailscale/*` ingress StatefulSets — derived from Ingress resources by the tailscale
  operator, so manual scaling fights it. Stateless and cheap.
- `monitoring` alloy + loki-canary DaemonSets.
- Two ARC `AutoscalingListener` pods — owned by the suspended `arc-controller`; idle.

## State at hibernation

- Longhorn: 28/28 volumes `detached`, none stuck attached.
- Nodes: all four Ready.
- Garage: single-node v2.5.0, layout v1, buckets `hummock001`, `arroyo001`, `lakehouse`.
  PVC `garage-pvc` 100Gi detached cleanly.
- CNPG: `pg-cluster` hibernated via annotation, 6 PVCs retained, no barman/S3 backup
  configured so nothing was mid-upload.
