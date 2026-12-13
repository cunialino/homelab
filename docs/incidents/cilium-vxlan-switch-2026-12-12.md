# Cilium native -> VXLAN tunnel switch — 2026-12-12

Helm release `cilium` (kube-system), chart 1.20.2. Revision 77 -> 79.
Rollback: `helm -n kube-system rollback cilium 77`.
Backups taken beforehand: `/tmp/cilium-bak/values-live.yaml`, `/tmp/cilium-bak/manifest-live.yaml`.

## What changed

| Key | Before | After |
|---|---|---|
| `routingMode` | `native` | `tunnel` |
| `autoDirectNodeRoutes` | `true` | `false` |
| `ipv4NativeRoutingCIDR` | `10.42.0.0/16` | `""` (dropped from ConfigMap) |
| `tunnelProtocol` | `vxlan` | `vxlan` (unchanged, now actually used) |
| `devices` | `w+ enp+ eno+ end+` | unchanged — see below |

Firewall needed no change: `sys_mods/k3s/default.nix` already allows UDP 8472 and TCP/UDP
4240/4244 on `${eth}`.

Observed effect on the datapath, exactly as intended:

```
# before (native) — routes into the LAN, dependent on tailscale RPDB not interfering
10.42.1.0/24 via 192.168.0.3 dev enp3s0 proto kernel

# after (tunnel) — encapsulated, MTU auto-derived at 1450
10.42.1.0/24 via 10.42.0.53 dev cilium_host proto kernel src 10.42.0.53 mtu 1450
```

`cilium_vxlan` present on all nodes; agents report `Cilium: Ok`; all four nodes stayed
Ready throughout both rollouts.

## Masquerading: final answer (rev 82)

Wanted: keep Cilium's BPF off the wireless NIC, and have masquerading expressed as an
ordinary netfilter rule rather than as a side effect of `devices`. Achieved with:

```yaml
devices: "enp+ eno+ end+"
bpf:
  masquerade: false
egressMasqueradeInterfaces: "wlp+"
```

Result on elcungem/elcunal:

```
KubeProxyReplacement: True [eno1, enp3s0 ...]        # BPF only on wired now
Masquerading:         IPTables [IPv4: Enabled, IPv6: Disabled]
MASQUERADE all -- * wlp+ 0.0.0.0/0 !10.42.0.0/24  /* cilium masquerade non-cluster */
```

Verified on all four nodes: cross-node pod ping 0% loss, pod HTTPS 200, DNS resolving.

Two things that had to be true for this to work:

1. **`bpf.masquerade` must be turned off.** With it on, the agent refuses to start:
   `BPF masquerade does not allow to specify devices via --egress-masquerade-interfaces
   (use --devices instead)` — CrashLoopBackOff on every agent until rolled back (rev 80).
   The chart comment is literal: `egressMasqueradeInterfaces` limits *iptables-based*
   masquerading only.
2. **opizero3 and hp_1 do not rely on this rule at all.** Their default route is
   `via 192.168.0.111 dev end0`, i.e. out through elcungem, where the existing NixOS
   `gateway-masq` nft table (`ip saddr { 192.168.0.4/32, 192.168.0.5/32 } oifname wlp masquerade`)
   does the NAT. So on opizero3 the `wlp+` MASQUERADE rule matches nothing and its counter
   stays at zero while egress still works. Not a bug, but it means the effective NAT point
   for those two nodes is the gateway node, not themselves.

Cost of dropping BPF masquerade: SNAT moves from eBPF to netfilter, so slightly more overhead
on outbound connections. Irrelevant at homelab scale; the upside is that masquerading is now
visible and editable in plain iptables/nft terms.

## The devices mistake (do not repeat)

I narrowed `devices` from `"w+ enp+ eno+ end+"` to `"enp+ eno+ end+"` in the first attempt
(rev 78) while BPF masquerade was still enabled, reasoning that excluding wireless would stop
the VXLAN tunnel source from being picked off a wifi uplink. **This broke all pod internet
egress cluster-wide.**

Why: `devices` also scopes *masquerading*. These machines reach the internet over wifi
(`wlp4s0`/`wlp2s0` -> `192.168.1.254`), while the wired `192.168.0.0/24` is only the
node-to-node segment. With `w+` gone, `Masquerading: BPF [eno1, enp3s0]` — so pod traffic
that routed out `wlp*` was never SNATed. The query left with the pod IP as source, the reply
was addressed to an unroutable `10.42.x.x` and vanished. Symptom chain: CoreDNS sent 36
upstream queries and received 0 replies, with no drops anywhere in `cilium-dbg monitor`,
while host-netns resolution kept working (hence the misleading "only pods are broken").

Restoring `w+` (rev 79) fixed it immediately: `Masquerading: BPF [eno1, enp3s0, wlp4s0]`.

Rule of thumb: under **BPF** masquerade, `devices` also selects where masquerading applies,
so removing the default-route interface silently kills egress. That trap no longer applies at
rev 82 because masquerading is iptables-based and pinned by `egressMasqueradeInterfaces`.

## Dead config found

`ipv4.mtu: 1280` in the Helm values is **not a valid key** in chart 1.20.2 and is silently
ignored — confirmed by `--mtu='0'` in agent args and no `mtu:` entry in the ConfigMap. The
real key is top-level `MTU` (default `0` = auto-detect). Auto-detection is correct here and
yields 1450 under VXLAN, so just delete the bogus `ipv4.mtu` key rather than translating it.

## FQDN / DNS proxy: still NOT working

The original motivation — getting `toFQDNs` interception working — is **not** resolved by
tunnel mode. Verified after the switch, with a policy-selected pod (`manga/kavita`) doing
lookups:

- `CILIUM_PRE_mangle` MARK + TPROXY rules: **0 packets**
- `cilium-dbg fqdn cache list`: **0 entries** on every node
- The dns-egress proxy listener is not even bound any more

So pod egress still bypasses netfilter mangle PREROUTING entirely, as it did under native
routing. My hypothesis that VXLAN encapsulation would force the traffic through the host
stack and make the redirect reachable was wrong. Egress works because of the `world`
entity policy, not because of anything related to the proxy.

Unrelated but adjacent: upstream reports cilium/cilium#49772 and #49784 describe L7-proxy
breakage measured on kernel 7.3.x, which is what these nodes run (7.3.0 elcunal, 7.3.4 the
rest). Worth revisiting if L7 policies are ever needed; for now `toEntities: world` covers
the manga workloads.

## Still outstanding

- NixOS cleanup not yet done: `nft-delete-mangle.service` in `sys_mods/k3s/default.nix`
  deletes `inet`/`ip` mangle tables before k3s starts, and `hosts/elcungem/default.nix` has
  four hand-written `ip rule` entries at priorities 2500–2503. Both exist only because of
  native routing and can now be removed. They are inert today but are reboot-order hazards.
- Workloads are still hibernated (see `hibernate-2026-12-12.md`). Kavita was started to run
  the FQDN test; everything else remains at zero and Flux is still suspended.

## Post-reboot: tailscale's nft rules block iptables-nft (elcungem only)

After a full node reboot, pod internet egress was dead on elcungem, elcunhp1 and opizero3;
only elcunal still worked. Cilium logged this from its very first check and retried forever:

```
level=error msg="iptables rules full reconciliation failed, will retry another one later"
  error="failed to remove old backup rules: unable to run 'iptables -t nat -S' ...
         table `nat' is incompatible, use 'nft' tool."
```

`nft list table ip nat` on elcungem contained **no Cilium chains at all**. With masquerade in
iptables mode that means nothing SNATs pod traffic, replies come back addressed to unroutable
`10.42.x.x`, and the failure is completely silent — no drops, no counters, DNS sends queries
and receives nothing.

### Cause

Reading the ruleset needs an `nft` new enough for kernel 7.3; Alpine's segfaults, Debian
trixie's 1.1.3 works. It showed two chains belonging to **tailscaled**, created because of
`TS_DEBUG_FIREWALL_MODE=nftables`:

```
table ip nat {
    chain ts-postrouting { meta mark & 0x00ff0000 == 0x00040000 masquerade }
}
table ip mangle {
    chain PREROUTING { ct state established,related ct mark & 0x00ff0000 != 0x0 meta mark set ct mark & 0x00ff0000 }
    chain OUTPUT     { ct state new meta mark & 0x00ff0000 != 0x0 ct mark set meta mark & 0x00ff0000 }
}
```

Those expressions have **no iptables-compat equivalent**. When they are present, `iptables-nf_tables`
refuses to translate the entire `ip nat` / `ip mangle` table rather than guess. Deleting them made
`iptables-nft -t nat -S` succeed immediately; a bare nft-created chain does *not* cause this, so it
is specifically the rule form, not merely "nft rules existing".

Only elcungem runs tailscaled, which is exactly why only it broke. elcunhp1 and opizero3 have no
wifi uplink (`default via 192.168.0.111 dev end0`) and depend on elcungem, so they took their
egress down with it. The reboot mattered because tailscaled installs these rules at boot, before
Cilium starts.

### Wrong turn worth recording

I first blamed **netavark/podman**, which does create a `table inet netavark` with nat hooks at
iptables' srcnat/dstnat priorities on elcungem (from `is_registry = true`). Plausible, and wrong:
deleting that table changed nothing. I had written a dotfiles fix for it (registry on host
networking, plus a unit deleting netavark state) and reverted it. Netavark may still be worth
cleaning up eventually, but it is not what breaks Cilium.

### Fix: go back to BPF masquerade

The real conflict is structural — tailscale fully nft-native and Cilium doing iptables-based
masquerade cannot coexist in the same nat table. BPF masquerade sidesteps it entirely by never
touching netfilter, which is also why this stayed latent for months.

```yaml
devices: "w+ enp+ eno+ end+"
bpf:
  masquerade: true
# egressMasqueradeInterfaces must NOT be set; the agent refuses to start if it is
```

Verified after the change, including a deliberate `systemctl restart tailscaled` on elcungem:

- tailscale reinstalled `ts-postrouting`, and `iptables-nft` again reports both tables
  incompatible — **and egress keeps working**, because NAT lives in BPF
  (`cilium_snat_v4_external` has ~1450 live entries).
- Cilium logs **zero** errors now. In BPF mode it stops reconciling iptables altogether, so the
  unreadable table is simply irrelevant instead of fatal. This is the durability property that
  makes option (a) the right call.
- HTTPS 200 from pods on all four nodes, cross-node ping 0% loss, kavita egress 200, all agents
  `Ok` with 0 restarts, all tailscale pods healthy.

Cost: `w+` stays in `devices`, which is broad. It is required, not incidental — wifi carries the
default route on elcunal/elcungem/elcunhp1 (`wlp0s20f0u5` on elcunhp1 is easy to miss), and
`devices` scopes where BPF SNAT applies. Dropping it silently kills egress; see the earlier
"devices mistake" section.

### Applying it

Pure Helm values, no NixOS change needed:

```
helm -n kube-system upgrade cilium cilium/cilium --version 1.20.2 \
  --set routingMode=tunnel --set tunnelProtocol=vxlan \
  --set autoDirectNodeRoutes=false --set ipv4NativeRoutingCIDR= \
  --set devices="w+ enp+ eno+ end+" --set bpf.masquerade=true \
  --set egressMasqueradeInterfaces="" --set rollOutCiliumPods=true
```

Already applied (revision 83) and survives `tailscaled` restarts. Keep `TS_DEBUG_FIREWALL_MODE=nftables`.

## Dotfiles cleanup (native-routing leftovers removed)

Two things existed only because of native routing. Both verified unnecessary before removal,
by deleting them at runtime and re-running the full battery.

**`nft-delete-mangle` (`sys_mods/k3s/default.nix`) — removed. It was actively dangerous.**

Its script runs `nft delete table ip mangle`. That table currently holds live Cilium feeder
rules plus tailscale's ct-mark restore:

```
chain POSTROUTING { ... jump CILIUM_POST_mangle }   # 557K packets
chain PREROUTING  { ct mark -> meta mark; jump CILIUM_PRE_mangle }   # 552K packets
```

Deleting it would wipe all of that. Nothing has blown up so far purely because of unit ordering
(`after nftables`, `before k3s`) — it runs before Cilium creates anything. That is a latent
landmine, not a safety property: any re-ordering, manual `systemctl start`, or future dependency
change turns it into an outage.

Nothing in the repo creates an `inet mangle` table any more (the unit's original purpose), and
k3s runs with `flannel-backend: "none"`, so there is no longer anything for it to clean up.
Removed rather than fixed — there is no correct version of "delete a table someone else owns".

**elcungem `networking.localCommands` ip rules — removed.**

Four rules forced pod/service/LAN traffic to `lookup main` at priorities 2500–2503 to dodge
tailscale's routing tables. Verified safe to drop:

- elcunal never had them and works fine.
- tailscale's table 52 contains only `/32` tailnet peer routes and **no default**, so falling
  through to it cannot misroute internet-bound pod traffic.
- With those rules present *or* absent, ping to the stale table-52 peers fails identically — so
  they were not providing tailnet reachability either. Tailscale itself stays healthy (all 16
  pods Running, `tailscale0` addressed).

Post-removal on elcungem: pod HTTPS 200 on all four nodes, cross-node ping 0% loss, kube-vip
`192.168.0.111:6443` reachable, kavita egress 200, agents `Ok` with 0 restarts.

This also unblocks the exit-node idea: those rules existed specifically to keep pod traffic *off*
tailscale's tables, which is the opposite of routing pods through a VPN.

Untouched on purpose: `TS_DEBUG_FIREWALL_MODE=nftables` (keep — see above) and the
`gateway-masq` ruleset. Note `gateway-masq` renders as `192.168.0.4/32, 192.168.0.5/32`; it only
ever NATs those two hosts' own traffic, never pod traffic, since forwarded pod packets are
already SNATed by BPF to the node IP before reaching it.
