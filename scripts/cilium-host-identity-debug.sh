#!/usr/bin/env bash
# Captures the state needed to explain why host->pod traffic on this node is
# classified as 'world' instead of 'reserved:host', which makes any policy that
# does not allow world wedge kubelet readiness probes.
#
# Run as root on the affected node (elcungem). Writes /tmp/cilium-debug.txt

set -uo pipefail

OUT=${OUT:-/tmp/cilium-debug.txt}
NS=${NS:-dbg-sbx}
POD=dbg
NODE=$(hostname)

log() { printf '\n=== %s ===\n' "$*" >>"$OUT"; }

: >"$OUT"

SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo"

log "TIME / UPTIME"
date -u >>"$OUT" 2>&1
uptime >>"$OUT" 2>&1

log "KERNEL / NODE"
uname -r >>"$OUT" 2>&1
echo "hostname: $NODE" >>"$OUT"
kubectl get nodes -o wide --no-headers 2>&1 | awk '{print $1,$6,$7}' >>"$OUT"

# ---------------------------------------------------------------- target pod
log "ENSURING DEBUG POD ($NS/$POD on $NODE)"
kubectl create ns "$NS" --dry-run=client -o yaml | kubectl apply -f - >>"$OUT" 2>&1

kubectl -n "$NS" apply -f - >>"$OUT" 2>&1 <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $POD, namespace: $NS}
spec:
  nodeName: $NODE
  containers:
  - name: c
    image: alpine:3.20
    command: ["/bin/sh","-c","while true; do printf 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok' | nc -lp 8080; done"]
    readinessProbe: {httpGet: {path: /, port: 8080}, periodSeconds: 3}
EOF

echo "waiting 50s for pod start + endpoint programming..." >&2
sleep 50

SIP=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}' 2>/dev/null)
log "TARGET POD"
echo "ip: ${SIP:-NOT-RESOLVED}" >>"$OUT"
kubectl -n "$NS" get pod "$POD" -o wide --no-headers 2>&1 |
  awk '{print "state:",$2,$3,"node:",$8}' >>"$OUT"

# ------------------------------------------------------------- agent lookup
AGENT=$(kubectl -n kube-system get pods -l k8s-app=cilium \
  --field-selector "spec.nodeName=$NODE" \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

log "CILIUM AGENT POD"
echo "${AGENT:-NOT-FOUND}" >>"$OUT"

IFACE=""
EPID=""

if [ -n "$AGENT" ]; then
  log "AGENT ipcache: 192.168.0.x entries"
  kubectl -n kube-system exec "$AGENT" -c cilium-agent -- \
    bash -c 'cilium-dbg ip list 2>/dev/null | grep 192.168.0' >>"$OUT" 2>&1

  log "AGENT ipcache: entry count"
  kubectl -n kube-system exec "$AGENT" -c cilium-agent -- \
    bash -c 'cilium-dbg ip list 2>/dev/null | tail -n +2 | wc -l' >>"$OUT" 2>&1

  log "AGENT endpoint row for $NS"
  kubectl -n kube-system exec "$AGENT" -c cilium-agent -- \
    bash -c "cilium-dbg endpoint list 2>/dev/null | grep -E 'ENDPOINT|$NS'" >>"$OUT" 2>&1

  EPID=$(kubectl -n kube-system exec "$AGENT" -c cilium-agent -- \
    bash -c "cilium-dbg endpoint list 2>/dev/null | grep '$NS'" 2>/dev/null |
    awk '{print $1}' | head -1)
  echo "resolved endpoint id: ${EPID:-none}" >>"$OUT"

  if [[ "$EPID" =~ ^[0-9]+$ ]]; then
    log "AGENT bpf policy map for endpoint $EPID"
    kubectl -n kube-system exec "$AGENT" -c cilium-agent -- \
      cilium-dbg bpf policy get "$EPID" >>"$OUT" 2>&1

    IFACE=$(kubectl -n kube-system exec "$AGENT" -c cilium-agent -- \
      bash -c "cilium-dbg endpoint get $EPID -o json 2>/dev/null" 2>/dev/null |
      grep -oE '"interfaceName": *"[^"]*"' | head -1 |
      sed -E 's/.*": *"//; s/"$//')
    echo "endpoint iface: ${IFACE:-unknown}" >>"$OUT"
  fi
fi

# ------------------------------------------------------- live drop evidence
log "LIVE DROPS WHILE PROBING"
if [ -n "$AGENT" ] && [ -n "$SIP" ]; then
  (
    kubectl -n kube-system exec "$AGENT" -c cilium-agent -- \
      timeout 12 bash -c 'cilium-dbg monitor --type drop 2>/dev/null | head -8' >>"$OUT" 2>&1
  ) &
  MONPID=$!
  sleep 3
  for i in 1 2 3; do
    timeout 3 nc -z -w 2 "$SIP" 8080 >>"$OUT" 2>&1
    echo "(probe attempt $i exit=$?)" >>"$OUT"
  done
  wait "$MONPID" 2>/dev/null
else
  echo "skipped: no agent or pod ip" >>"$OUT"
fi

# ------------------------------------------- decisive: source at the veth
log "CAPTURE AT POD VETH (is src still the node IP, or rewritten?)"
if [ -n "$IFACE" ] && [ -n "$SIP" ] && [ -n "$AGENT" ]; then
  (
    kubectl -n kube-system exec "$AGENT" -c cilium-agent -- \
      timeout 18 tcpdump -ni "$IFACE" -c 6 -nn "tcp port 8080" >>"$OUT" 2>&1
  ) &
  TCPID=$!
  sleep 3
  for i in 1 2 3; do timeout 3 nc -z -w 2 "$SIP" 8080 >/dev/null 2>&1; done
  wait "$TCPID" 2>/dev/null
else
  echo "skipped: iface/pod-ip unavailable" >>"$OUT"
fi

log "CAPTURE ON cilium_host (host side view)"
(
  $SUDO timeout 18 tcpdump -ni cilium_host -c 6 -nn \
    "tcp port 8080 and net 10.42.0.0/16" >>"$OUT" 2>&1
) &
TCPID2=$!
sleep 3
if [ -n "$SIP" ]; then
  for i in 1 2 3; do timeout 3 nc -z -w 2 "$SIP" 8080 >/dev/null 2>&1; done
fi
wait "$TCPID2" 2>/dev/null

# ------------------------------------------------------------ host networking
log "ADDRESSES scope global"
ip -o addr show scope global | sort >>"$OUT" 2>&1

log "ROUTE LOOKUPS"
[ -n "$SIP" ] && ip route get "$SIP" >>"$OUT" 2>&1
ip route get 1.1.1.1 >>"$OUT" 2>&1

log "ROUTES table all mentioning 10.42 / cilium_host"
ip route show table all 2>/dev/null |
  grep -E '10\.42\.|cilium_host' | head -25 >>"$OUT"

log "IP RULES"
ip rule show >>"$OUT" 2>&1

log "RP_FILTER all/default/per-iface"
sysctl net.ipv4.conf.all.rp_filter net.ipv4.conf.default.rp_filter 2>>"$OUT" >>"$OUT"
for f in /proc/sys/net/ipv4/conf/*/rp_filter; do
  printf '%s=' "$(basename "$(dirname "$f")")"
  cat "$f" 2>/dev/null
done >>"$OUT"

log "TC FILTERS cilium_host ingress/egress"
tc filter show dev cilium_host ingress 2>/dev/null | head -12 >>"$OUT"
tc filter show dev cilium_host egress 2>/dev/null | head -12 >>"$OUT"

log "TC FILTERS pod veth ${IFACE:-none}"
[ -n "$IFACE" ] && tc filter show dev "$IFACE" ingress 2>/dev/null | head -12 >>"$OUT"

# --------------------------------------------------------------- BPF maps
log "BPF ipcache entry for this node IP (expect identity 0x01)"
NIP=$(kubectl get node "$NODE" \
  -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null)
NHEX=""
if [ -n "$NIP" ]; then
  NHEX=$(printf '%02x %02x %02x %02x' ${NIP//./ })
fi
echo "node ip: ${NIP:-?}   hex: ${NHEX:-?}" >>"$OUT"
if [ -n "$NHEX" ]; then
  bpftool map dump pinned /sys/fs/bpf/tc/globals/cilium_ipcache_v2 2>/dev/null |
    grep -B2 -A4 "$NHEX" | head -20 >>"$OUT"
fi

log "BPF node map first 40 lines"
bpftool map dump pinned /sys/fs/bpf/tc/globals/cilium_node_map_v2 2>/dev/null |
  head -40 >>"$OUT"

log "BPF maps present"
ls /sys/fs/bpf/tc/globals/ 2>/dev/null >>"$OUT"

# ---------------------------------------------------------- netfilter state
log "iptables-nft mangle (readable?)"
iptables-nft -t mangle -S 2>&1 | head -25 >>"$OUT"

log "iptables-nft nat"
iptables-nft -t nat -S 2>&1 | head -25 >>"$OUT"

log "iptables-legacy nat"
if command -v iptables-legacy >/dev/null 2>&1; then
  iptables-legacy -t nat -S 2>&1 | head -15 >>"$OUT"
else
  echo "iptables-legacy not installed" >>"$OUT"
fi

log "nft tables"
nft list tables 2>/dev/null >>"$OUT"

log "nft chain ip nat ts-postrouting (tailscale)"
nft list chain ip nat ts-postrouting 2>/dev/null | head -20 >>"$OUT"

log "nft chains in ip mangle"
for c in $(nft -j list chains ip mangle 2>/dev/null | tr ',' '\n' |
  grep -oE '"name": *"[a-z0-9_-]+"' | sed -E 's/.*": *"//; s/"//' | head -6); do
  echo "--- chain $c ---"
  nft list chain ip mangle "$c" 2>/dev/null | head -12
done >>"$OUT"

# --------------------------------------------------------------- tailscale
log "TAILSCALE status"
if tailscale status --peers=false --json >>"$OUT" 2>&1; then
  :
else
  tailscale status 2>&1 | head -10 >>"$OUT"
fi

log "tailscale table 52 + fwmark rules"
ip route show table 52 2>/dev/null | head -12 >>"$OUT"
ip rule show 2>/dev/null | grep -E '52|fwmark' >>"$OUT"

# -------------------------------------------------------------- agent logs
log "AGENT LOGS filtered: identity / ipcache / policy"
CID=$($SUDO crictl ps --name cilium-agent -q 2>/dev/null | head -1)
if [ -n "$CID" ]; then
  $SUDO crictl logs --tail 400 "$CID" 2>&1 |
    grep -iE 'identity|reserved:host|ipcache|syncing cache|regenerat|policy' |
    tail -30 >>"$OUT"
elif [ -n "$AGENT" ]; then
  echo "crictl unavailable, using kubectl logs" >>"$OUT"
  kubectl -n kube-system logs "$AGENT" -c cilium-agent --tail=400 2>&1 |
    grep -iE 'identity|reserved:host|ipcache|policy' | tail -30 >>"$OUT"
else
  echo "no agent container found" >>"$OUT"
fi

log "AGENT effective cmdline"
if [ -n "$AGENT" ]; then
  kubectl -n kube-system exec "$AGENT" -c cilium-agent -- \
    bash -c 'tr "\0" " " < /proc/1/cmdline; echo' >>"$OUT" 2>&1
fi

# ------------------------------------------------------------------ cleanup
log "CLEANUP"
kubectl -n "$NS" delete pod "$POD" --wait=false --ignore-not-found >>"$OUT" 2>&1
cat <<EOF >>"$OUT"
Namespace $NS left in place so re-runs are fast. Remove when finished:
  kubectl delete ns $NS
EOF

log "DONE"
echo "wrote $OUT ($(wc -l <"$OUT") lines)" >&2
