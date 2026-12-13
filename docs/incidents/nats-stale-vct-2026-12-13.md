# nats-cluster HelmRelease blocked: stale StatefulSet volumeClaimTemplate

**Date:** 2026-12-13
**Status:** fixed. PVCs and all 11.3M messages preserved.
**Symptom:** every `nats-cluster` upgrade failed since Dec 12 (revision 1992 onward):

```
Helm upgrade failed for release nats/nats-cluster with chart nats@2.15.2:
server-side apply failed for object nats/nats-cluster apps/v1, Kind=StatefulSet:
StatefulSet.apps "nats-cluster" is invalid: spec: Forbidden: updates to statefulset
spec for fields other than 'replicas', 'ordinals', 'template', 'updateStrategy',
'revisionHistoryLimit', 'persistentVolumeClaimRetentionPolicy' and 'minReadySeconds'
are forbidden
```

## Root cause

The live StatefulSet was stale relative to git. Exactly one immutable field differed:

```
volumeClaimTemplates[0].resources.requests.storage:   live 5Gi  ->  git 8Gi
```

An earlier resize raised the PVCs to 8Gi successfully, but `volumeClaimTemplates` cannot
be updated in place, so the template kept recording 5Gi. Git had been correct throughout
(`infrastructure/controllers/nats/helmrelease-cluster.yaml`, `jetstream.fileStore.pvc.size`).
Every subsequent helm upgrade of this release was blocked by that one stale value.

## The ArgoCD theory was wrong - check before acting

This failure had previously been attributed to leftover ArgoCD ownership blocking
helm-controller. That is incorrect, and it matters because acting on it would have
stripped metadata from ~200 objects to fix nothing.

ManagedFields on the STS, checked directly:

```
argocd-controller op=Apply   claims: podManagementPolicy, selector, serviceName, template
helm-controller   op=Apply   claims: volumeClaimTemplates     <- the only claimant
k3s               op=Update  claims: (none of these)
```

ArgoCD never touched the conflicting field. Separately, there is no ArgoCD control plane
left at all - zero CRDs, zero namespaces, zero pods - so whatever owns metadata can never
be reconciled again. Residual state, all inert:

- ~200 objects across 15 namespaces keep `argocd-controller` managedFields entries
- 361 objects keep `argocd.argoproj.io/tracking-id` annotations
- **zero finalizers**, so nothing can wedge or be unexpectedly collected

Recommendation: leave these alone. SSA field ownership decays naturally as other managers
write, and no controller remains to exploit them. Cleaning 361 annotations is churn with
no functional gain and its own risk surface.

## Second dead end: there is no retention key to pin

Before recreating the STS it looked like `persistentVolumeClaimRetentionPolicy` might
reset to a destructive default, losing JetStream PVC protection. It cannot:

- **The chart has no such key.** Grepping `values.yaml`, `files/` and all templates for
  `retentionPolicy|whenScaled|whenDeleted` returns nothing. `files/stateful-set/jetstream-pvc.yaml`
  emits only `accessModes`, `storage`, `storageClassName`. Adding a guessed key would have
  been silently ignored.
- **The live `Retain/Retain` is a server-side default, not user-set.** No manager owns the
  field - argocd-controller, helm-controller and k3s all report false - and Helm's stored
  manifest mentions it zero times.
- **Kubernetes defaults to Retain for both** `whenDeleted` and `whenScaled`. PVCs survive
  deletion and scaledown unless someone explicitly opts into `Delete`.
- Corroborated by neighbours: `oxicloud` and `openwebui` STSs show identical
  `Retain/Retain`; `prometheus-loki` shows `<unset>` and is equally safe.

So the recreate could not regress retention, and pinning it was unnecessary.

Also worth noting: an early diff appeared to show a second immutable change involving
`maxUnavailable`. That was `updateStrategy.rollingUpdate.maxUnavailable`, which is mutable
and unrelated - context bled across adjacent fields in the diff output. Strip
`updateStrategy` and exactly one difference remains. Verify diffs field-by-field before
trusting them; `kubectl apply --server-side --dry-run=server` passes even here, because
dry-run does not enforce StatefulSet immutability.

## Fix

Safe because the STS was already at 0 replicas with no pods running, and orphan cascade
leaves PVCs alone regardless.

```bash
# record PVC identity first
kubectl -n nats get pvc -o custom-columns=NAME:.metadata.name,VOL:.spec.volume,UID:.metadata.uid \
  | tee /tmp/nats-pvc-before.txt

kubectl -n nats delete sts nats-cluster --cascade=orphan
kubectl -n nats patch hr nats-cluster --type=merge -p '{"spec":{"suspend":false}}'
kubectl -n nats patch hr nack         --type=merge -p '{"spec":{"suspend":false}}'
kubectl -n flux-system patch kustomization nats --type=merge -p '{"spec":{"suspend":false}}'
```

Both HelmReleases were still individually suspended from hibernation; resuming the
Kustomization alone was not enough.

## Verification

- Template now `nats-cluster-js size=8Gi sc=longhorn-wdblack`, matching git
- `persistentVolumeClaimRetentionPolicy` still `{"whenDeleted":"Retain","whenScaled":"Retain"}`
- **PVC UIDs byte-identical before/after** - same Longhorn volumes, nothing recreated
- All three pods `2/2`; cluster routes formed; `gapstream` and `tradesstream` elected leaders
- `nats stream report`: tradesstream `11,349,179 msgs / 1.1 GiB / Lost: 0`, 3 replicas,
  consumer attached. Stream creation date `2026-06-20` proves it is the original store,
  not a fresh one
- End to end confirmed: stream grew to 11,349,980 within a minute, collector connected to
  NATS plus Binance websocket, batcher drained its 1234-message backlog with
  `Unprocessed: 0 Redelivered: 0`

## Note on garage status checks

The garage image is distroless - no `garage` CLI, no `sh`. `kubectl exec ... -- garage
status` cannot work. Check health over HTTP instead:

- S3 API: `curl -o /dev/null -w '%{http_code}' http://<garage-svc>:3900/` -> `403` means
  alive and enforcing auth
- Metrics: `curl http://<garage-svc>:3903/metrics`

On startup garage logged a one-off `Missing block 5c7b8f01a3a83e94` during resync. It did
not repeat, caused no restarts, and nothing re-requested the block - an orphaned block
from before hibernation. Not actionable without the admin CLI, and harmless.
