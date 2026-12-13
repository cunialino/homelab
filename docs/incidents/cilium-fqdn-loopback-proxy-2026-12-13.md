# toFQDNs never populates: DNS proxy bound to loopback only

**Date:** 2026-12-13
**Status:** root cause identified, **not fixed**
**Symptom:** `toFQDNs` policies never allow traffic; pods under them cannot even
resolve names. `cilium-dbg fqdn cache list` is empty on all four nodes.

## Root cause

The in-agent DNS proxy binds **loopback only**, while BPF redirects pod DNS to
the `cilium_host` address:

```
/proc/net/udp            0100007F:A65D   ->  127.0.0.1:42589
cilium-dbg status        Proxy Status: OK, ip 10.42.0.53, 3 redirects active
BPF policy map (ep)      Allow Egress ... 53/UDP   PROXY PORT 42589
```

Redirected packets are addressed to `10.42.0.53:42589`, where nothing listens.
They disappear with no reply and no drop event, so the FQDN cache is never
populated and `fqdn:<name>` selectors resolve to zero IPs.

Direct probe from a pod (`python3`, raw UDP DNS query):

```
10.42.0.53:42589    TimeoutError          # the proxy
192.168.0.2:42589   TimeoutError          # node IP
10.43.0.10:53       rcode=0 answers=1     # CoreDNS, healthy
```

Conntrack shows the redirect firing but never answering:

```
UDP OUT 10.42.0.187 -> 10.42.2.65:53  Flags [ ProxyRedirect ]  Packets=0
UDP OUT 10.42.0.105 -> 10.42.2.65:53  Flags [ ]                (no policy: works)
```

Not node-specific: reproduces identically on `elcungal`, which runs no tailscale
and logs zero errors.

## Working policy shape (required for any of this to engage)

`toFQDNs` alone does nothing. The companion kube-dns rule carrying an explicit
`rules: dns` stanza is what makes Cilium inspect queries:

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

Without the second rule the endpoint keeps egress enforcement disabled, no
redirect is installed, and the cache stays empty for a completely different
reason. An earlier investigation concluded "pod traffic bypasses netfilter
entirely" from exactly this misconfigured test.

With the correct shape everything wires up correctly — enforcement enables,
`53/UDP -> 42589` appears with packet counters incrementing, `fqdn:api.github.com`
is created — and it still fails at the last hop because of the bind address.

## Ruled out

- **`dnsproxy-enable-transparent-mode: false`** (upstream workaround from #31197).
  Tested via Helm upgrade + full agent rollout. Proxy still binds
  `127.0.0.1:42589`; DNS still times out. Reverted.
- **NodePort auto-protection.** `enable-auto-protect-node-port-range: true`, but
  the range is `30000,32767` and 42589 is outside it.
- **Missing tc/BPF attachment.** Cilium 1.20 uses TCX, invisible to
  `tc filter show`. `bpftool net list` confirms `cil_from_container` /
  `cil_to_container` attached to every pod veth, plus `cil_to_host` /
  `cil_from_host` on `cilium_host`.
- **Host endpoint policy.** Endpoint with identity 1 has ingress/egress
  enforcement Disabled and allows `ANY`.
- **tailscale / iptables-nft conflict.** elcungal has none of that and fails the
  same way.

## Likely mechanism (unverified)

Cilium normally delivers to-proxy traffic by **fwmark plus an `ip rule`** that
forces local delivery regardless of the destination address — which is why a
loopback-bound socket is normally fine. On elcungem the fwmark rules present are
only k3s's `0x200/0xf00 -> table 2004` and tailscale's `0x80000/0xff0000` set;
no rule routes Cilium's proxy mark to local delivery. Whether that rule should
exist and is missing, or a different delivery path applies in tunnel/VXLAN mode,
was not determined.

## Consequences for this cluster

Egress policies use `toEntities: world` scoped by `app in [suwayomi, kavita,
manga-sanitize]` instead of FQDN pinning. See `apps/manga/base/netpol.yaml`.
Given the sanitization pipeline and container hardening carry the real risk
reduction for hostile archives, FQDN allowlists are defense-in-depth here rather
than a load-bearing control.

## Debugging notes

- busybox `nslookup` **ignores non-standard ports** — it silently queried :53 and
  confounded one round of testing. Use a real DNS client.
- The proxy produces **no log output even with `Debug: Enabled`** when packets
  fail to reach it, so absence of logs proves nothing. Verify with conntrack
  flags and `/proc/net/udp` instead.
- `cilium_node_map_v2` values are **not** security identities. Decoding them as
  such sends you hunting a corruption that does not exist.
- Reproduce cheaply in a throwaway namespace with a labelled alpine pod; do not
  iterate against production workloads.
