# Kubelet probes dropped by namespace default-deny

**Date:** 2026-12-13
**Symptom:** `kavita` stuck `0/1 Running`, startup/liveness probes failing on
`elcungem`. Container healthy, app logs clean, `/api/health` returns 200 when
reached directly.

## Root cause

Cilium classifies **node-originated pod traffic as `reserved:world`**, not
`reserved:host`. The kubelet talks to pods from the node's own address, so its
probes arrive as `world`. `manga-default` is a namespace-wide default-deny whose
only ingress allow was `fromEndpoints: matchLabels: {}` (same-namespace pods),
so every probe was dropped:

```
Policy verdict log: local EP ID 3919, remote ID world, proto 6, ingress,
  action deny, match none, 192.168.0.2:52110 -> 10.42.0.194:8080 tcp SYN
xx drop (Policy denied) identity world->7078
```

Host traffic resolving to `world` **is an upstream bug**, not intended
behaviour. Two open issues:

- **cilium/cilium#49208** (filed against v1.20.2) traces it to commit `990f79b`
  ("Generalize SNAT conflict detection"). The conflict path runs `snat_v4_nat()`
  which calls `ctx_snat_done_set()`, overwriting `MARK_MAGIC_HOST` with
  `MARK_MAGIC_SNAT_DONE`; `inherit_identity_from_host()` then falls through to
  `WORLD_ID`. pwru trace: mark `0xc00` at `ip_output`, `0x300` by
  `dev_hard_start_xmit`.
- **cilium/cilium#43012** reports the same symptom since 1.18 with health checks,
  still open, `pinned`. A maintainer reached "I've reached the end of my
  expertise" on a sysdump in June 2026.

Fix PR **#49232** exists but is unmerged as of 2026-12-13 (still carries
`dont-merge/needs-release-note-label`; issue marked `stale`). Not present in
v1.20.4. Its scope is CNI chaining, so it may only partially apply here — its
second commit does cover the BPF-masquerade port-reservation path this cluster
uses. Re-test when it lands.

Note that `fromEntities: host` and `fromCIDRSet` both fail to fix this, because
the traffic genuinely is not `host` by the time policy is evaluated.

## Fix

`apps/manga/base/netpol.yaml` — add a second ingress rule allowing `world`,
bound to the container ports only:

```yaml
- fromEntities:
    - world
  toPorts:
    - ports:
        - {port: "5000", protocol: TCP}   # kavita
        - {port: "4567", protocol: TCP}   # suwayomi
```

Realised BPF policy map confirms the scope stays narrow; `world` is reachable
only on those two ports, everything else remains denied:

```
Allow Ingress reserved:host       ANY
Allow Ingress reserved:world      5000/TCP
Allow Ingress reserved:world      4567/TCP
```

Any future workload added to this namespace needs its container port appended
to that list, or it will hang on readiness the same way.

## Wrong turns worth recording

Several hypotheses were chased and disproved. Each looked plausible and cost
time, so they are listed to save the next reader the detour.

- **"Host traffic should be `reserved:host`."** The ipcache says
  `192.168.0.2/32 reserved:host` and the endpoint policy map contains
  `Allow Ingress reserved:host`, yet the verdict log reports `world`. Both are
  correct: the ipcache entry describes the *address*, while the probe path
  resolves to `world`. Reading either one alone is misleading — only
  `cilium-dbg monitor` + the verdict log gives the real identity.
- **`fromEntities: host` looks like the obvious fix and does nothing**, for the
  same reason. Neither does `fromCIDRSet` with the node subnet.
- **Missing self-CIDR route.** `elcungem` had no aggregate route for its own
  `10.42.0.0/24`, so `ip route get <pod-ip>` fell through to the default route
  out `wlp4s0`. This appeared to be the smoking gun, and an agent restart was
  spent on it. It is not: all four nodes behave identically (each has routes to
  the three *remote* pod CIDRs and none for its own; local pods are reached by
  per-pod `/32 dev lxc*` routes). A manually added aggregate route changed
  nothing and was removed to stay consistent with the other nodes.
- **VXLAN tunnel switch.** Probes failed identically under native routing.
- **tailscale nft rules, rp_filter, nixos-fw, netavark, MTU, stale endpoints.**
  All checked, all clean. Agent restart did not alter the behaviour.

## Debugging method that worked

Isolate in a throwaway namespace, then bisect policy shape rather than cluster
state:

```bash
kubectl create ns sbx
# pod with a readinessProbe, no policy -> Ready
# add `ingress: [{fromEndpoints: [{}]}]` -> NotReady
# add `ingress: [{fromEntities: [world]}]` -> Ready
```

Enable datapath tracing on one agent only, at runtime, no rollout:

```bash
kubectl -n kube-system exec <agent> -c cilium-agent -- cilium-dbg config Debug=true
kubectl -n kube-system exec <agent> -c cilium-agent -- \
  cilium-dbg monitor | grep -iE 'verdict|drop'
# remember: cilium-dbg config Debug=false
```

The verdict log line is the authoritative answer. Raw `bpftool map dump` output
is easy to misread — `cilium_node_map_v2` values are not security identities,
and reading them as such sent this investigation down a dead end.
