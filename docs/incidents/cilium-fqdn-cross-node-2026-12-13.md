# toFQDNs broken for cross-node DNS in VXLAN tunnel mode

**Date:** 2026-12-13
**Status:** narrowed, **not fixed**. Egress uses `toEntities: world` instead.
**Symptom:** `toFQDNs` policies never allow traffic. `cilium-dbg fqdn cache list`
is empty on all four nodes. Pods under such a policy cannot resolve names at all.

## Finding: the redirect only fails when the DNS server is remote

Measured with byte counters on the endpoint's BPF policy map — same pod, same
policy, consecutive queries against two upstreams:

| upstream | result | redirect bytes |
|---|---|---|
| CoreDNS on **the same node** | answered (`rcode=0`) | **delta 0** — not redirected |
| CoreDNS on a **remote node**, via ClusterIP | `TimeoutError` | delta 66 |
| CoreDNS **remote pod IP**, no ClusterIP DNAT | `TimeoutError` | delta 66 |

```
Allow Egress ...named-ports=dns... 53/UDP   PROXY PORT 34851   <counter>
```

So traffic to a local DNS server bypasses the proxy entirely (and resolves
normally), while traffic to a remote one is redirected and then vanishes. This
also explains the empty cache: the only queries Cilium inspects are the ones that
die, and the ones that survive are the ones it never sees.

Not caused by ClusterIP DNAT — the remote pod IP fails identically.

## What is NOT wrong

Several plausible explanations were tested and cleared. Each cost time, so they
are recorded to save the next reader the detour.

- **The loopbind bind is fine.** An earlier revision of this document claimed the
  proxy binding to `127.0.0.1` was the root cause. That was wrong. Cilium expects
  to-proxy traffic to arrive locally — `ip route get 10.42.0.53` returns
  `local 10.42.0.53 dev lo`, which is exactly how delivery is supposed to work.
- **The proxy itself is healthy.** A raw UDP query to `127.0.0.1:<proxyport>`
  from the host namespace returns `rcode=2` and logs
  `cannot extract endpoint ID from DNS request ... cannot find endpoint with IP
  127.0.0.1`, which is correct behaviour for a synthetic source with no endpoint.
  Socket, handler and logging all work.
- **Host can reach remote CoreDNS.** From a hostNetwork pod: `rcode=0 answers=1`.
  If a packet ever reached the proxy, forwarding across the tunnel would work.
- **Endpoint fully programmed**: present in `cilium_egresscall_policy`, correct
  ipcache entry, `state: ready`.
- **`src_valid_mark` / `accept_local`** — cilium/cilium#48706 matches this symptom
  and lists these as fixes; tailscale does set `src_valid_mark=1` here and every
  stated precondition matched (`table 2004: local default dev lo`, rule pref 9,
  `accept_local=0` on all veths). Tested both via a privileged host pod: no
  effect. Reverted. Their case is native-routed single-node.
- **`dnsproxy-enable-transparent-mode: false`** — workaround from #31197. Tested
  with a full agent rollout: no change. Reverted.
- **NodePort auto-protection** — range is `30000,32767`; the proxy port is outside
  it.
- **tailscale / iptables-nft interference** — elcungal runs none of it and fails
  identically.

## Where it points

The packet disappears inside BPF between the egress-call (to-proxy) decision and
host delivery, and only when the destination is off-node. No loopback packet, no
`cilium_host` packet, no monitor event, no drop recorded.

Likely why upstream has not pinned this down: most reports are native routing or
single-node. The combination here — **tunnel mode + VXLAN + multi-node + FQDN** —
appears genuinely undertested. Worth an upstream report; the local-vs-remote
differential above is the useful part.

## Separate bug found while investigating

`cilium-dbg monitor` emits **no events for pods running on elcungem**, although it
does show overlay, health and veth traffic, and works correctly on elcungal. This
made "packets vanish" indistinguishable from "packets are invisible", and wasted
several hours. May share a root cause with the delivery gap, since both imply
host-side BPF hooks are not seeing pod traffic on that node. Investigate
independently before trusting `monitor` output on elcungem.

## Required policy shape (needed for any of this to engage)

`toFQDNs` alone does nothing. The companion kube-dns rule carrying an explicit
`rules.dns` stanza is what makes Cilium inspect queries:

```yaml
egress:
  - toFQDNs:
      - matchName: "api.github.com"
  - toEndpoints:
      - matchLabels:
          io.kubernetes.pod.namespace: kube-system
          k8s-app: kube-dns
    toPorts:
      - ports:
          - {port: "53", protocol: ANY}
        rules:
          dns: [{matchPattern: "*"}]
```

Without the second rule, egress enforcement stays disabled, no redirect is
installed and the cache stays empty for an entirely different reason. Note also
that `rules` is a mapping, not a list — `rules: [{dns: [...]}]` is rejected by
the CRD.

## Consequences for this cluster

Egress uses `toEntities: world` scoped by
`app in [suwayomi, kavita, manga-sanitize]` — see `apps/manga/base/netpol.yaml`.
Accepted deliberately: sanitization and container hardening carry the real risk
reduction for hostile archives, so FQDN allowlists are defense-in-depth here
rather than a load-bearing control.

## Debugging notes

- busybox `nslookup` **ignores non-standard ports** and silently queries :53,
  which confounded one round of testing. Use a real DNS client.
- The proxy logs **nothing** when packets fail to reach it, even with
  `Debug: Enabled`. Absence of logs proves nothing — use conntrack flags
  (`cilium-dbg bpf ct list global`, look for `Flags [ ProxyRedirect ]`) and
  policy-map byte counters instead.
- `cilium_node_map_v2` values are **not** security identities. Decoding them as
  such sends you hunting a corruption that does not exist.
- tracefs is not mounted in pods on NixOS; kernel `kfree_skb` tracing needs to run
  directly on the host.
- Reproduce in a throwaway namespace with a labelled alpine/python pod. Deleting
  the namespace may hang until the CNP and any Deployments inside are removed
  explicitly.
