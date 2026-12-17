# toFQDN policies silently dead on elcungem: tailscaled's `src_valid_mark`

**Date:** 2026-12-17 · **Node:** elcungem · **Status:** resolved, verified on all four nodes

## Symptom

`toFQDNs` network policies never matched for pods on elcungem. DNS queries to
any FQDN-policy endpoint timed out. Ordinary DNS on the same node was
unaffected, so nothing looked broken from the outside.

Three of four nodes worked:

| node | tailscaled | resolve cilium.io | `policy_l7_total{rule=received}` |
|---|---|---|---|
| elcunal | no | ok | increments |
| elcunhp1 | no | ok | increments |
| opizero3 | no | ok | increments |
| **elcungem** | **yes** | **timeout** | **stuck at 0** |

## Root cause

`src_valid_mark=1` makes the kernel fold `skb->mark` into *reverse-path source
validation*. Cilium marks FQDN-proxy traffic `0x200` and adds
`ip rule 9: fwmark 0x200/0xf00 lookup 2004`, where table 2004 is
`local default dev lo`. That rule exists to turn a packet aimed at a *remote*
pod IP into local delivery for dnsproxy.

With the sysctl on, the validation lookup also carries the mark, so it hits
that same rule and resolves to `RTN_LOCAL` on a veth whose `accept_local=0`.
The kernel drops it:

```
kfree_skb: reason=IP_LOCAL_SOURCE  location=ip_rcv_finish_core
```

Upstream: cilium/cilium#48706, tailscale/tailscale#19796.

tailscaled has written `net.ipv4.conf.all.src_valid_mark=1` since **1.98**, on
every start, to make its own connmark rp_filter workaround function. This host
has `all.rp_filter=0`, so that workaround is inert here and the sysctl buys
nothing while breaking Cilium.

Tailscale is not intrinsically the cause — NetBird reproduces the same
collision — but elcungem is the only node running tailscaled.

## Why it was so hard to find

The drop is **silent**. No netfilter counter, no ICMP, no agent log line, and
`policy_l7_total{rule=received}` simply stays at 0, which reads as "dnsproxy
never got the packet".

Two dead ends are worth recording because both looked like the answer:

- **Missing `CILIUM_*` chains.** Real, and fixed separately (tailscaled was
  creating `table ip nat` before k3s without iptables-nft's management marker,
  so Cilium's reconciler failed forever). Fixing it changed nothing about DNS.
- **"Stop tailscaled and retest."** Stopping the daemon does **not** reset a
  sysctl it already wrote. `src_valid_mark` stayed 1, so the test came back
  negative and tailscale was wrongly cleared.

What finally located it: `nft monitor trace` (`meta nftrace set 1`) showed the
packet passing every PREROUTING hook with verdict `continue` and then visiting
**no further hook** — no INPUT, no FORWARD, no drop. That rules out netfilter
entirely and points at routing. Reproducing the kernel's own lookup confirmed
it:

```
# elcunhp1 / elcunal / opizero3
ip route get 10.42.2.208 iif lxcXXXX from <podIP> mark 0x200
  local 10.42.2.208 from <podIP> dev lo table 2004 mark 0x200

# elcungem
  RTNETLINK answers: Invalid argument
```

Note `ip route get <dst> mark 0x200` *without* `iif` and `from` succeeds on
elcungem too — the failure only appears with the full tuple.

## Fix

`hosts/elcungem/default.nix`:

```nix
systemd.services.tailscaled.serviceConfig.Environment = [
  "TS_DEBUG_DISABLE_SRC_VALID_MARK=1"
];
```

Tailscale gates the write on `envknob.RegisterBool("TS_DEBUG_DISABLE_SRC_VALID_MARK")`
(`wgengine/router/osrouter/router_linux.go`).

A `boot.kernel.sysctl` entry would **not** work: tailscaled rewrites the sysctl
on every start, and does not reset it on stop. Verified by restarting
tailscaled with the value at 0 and watching it return to 1.

## Verification

Live `echo 0 > /proc/sys/net/ipv4/conf/all/src_valid_mark` was instant and
complete: `cilium.io` resolved, HTTP to it reachable, `example.com` still
blocked, `received` went 0 → 56.

After deploying the config, elcungem reports:

- tailscaled logs `envknob: TS_DEBUG_DISABLE_SRC_VALID_MARK="1"` then
  `router: skipping src_valid_mark sysctl`
- `net.ipv4.conf.all.src_valid_mark` = 0 and stable
- `cilium.io` resolves, HTTP reachable, `example.com` blocked
- 10 `CILIUM_*` chains, `table ip raw` present, 0 iptables errors in the agent
- `policy_l7_total{proxy_type=fqdn,rule=received}` = 120 and climbing
- all four nodes resolve

Note the knob only *suppresses* tailscaled's write; it does not reset the value.
A node that already has `src_valid_mark=1` keeps it until something clears it,
so a stale 1 survives a plain `nixos-rebuild switch`.

### Benign side effect: connmark warning

Since `0b6b9a3` moved tailscaled onto the iptables backend, its connmark
rp_filter workaround fails at startup with
`CHAIN_ADD failed (File exists): chain OUTPUT` (Cilium already owns that chain),
producing a `health(warnable=router)` warning. It fires only during activation,
not repeatedly, and is harmless here: the workaround exists solely for
`rp_filter=1`, and this host runs `all.rp_filter=0`. Tailscale peers remain
reachable. There is no knob to disable the workaround independently.

## Also fixed during this investigation

- **`74dfd84`** — elcunal was running a stale generation without the
  `rpfilter-allow` rule for mark `0x200`; adding it fixed toFQDN there at once.
- **`0b6b9a3`** — tailscaled's `TS_DEBUG_FIREWALL_MODE=nftables` made it create
  the iptables tables before k3s, so iptables-nft rejected them and Cilium
  installed none of its rules (0 of 10 chains).

## Still outstanding

elcunal keeps its fix via a hand-added live nft rule; a `nixos-rebuild switch`
makes it permanent.