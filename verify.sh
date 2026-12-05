#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export KUBECONFIG="$SCRIPT_DIR/kubeconfig"
export TALOSCONFIG="$SCRIPT_DIR/talosconfig"

MGMT_IP="${MGMT_IP:-10.50.50.10}"
DATA_IP="${DATA_IP:-10.50.40.10}"
LB_VIP="${LB_VIP:-10.50.40.200}"
IFACE_DATA="${IFACE_DATA:-enp2s0}"

PASS=0
FAIL=0

ok()   { echo "  [PASS] $*"; PASS=$((PASS + 1)); }
fail() { echo "  [FAIL] $*"; FAIL=$((FAIL + 1)); }

check() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; else fail "$desc"; fi
}

check_blocked() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then fail "$desc (unexpectedly reachable)"; else ok "$desc"; fi
}

echo "==> Waiting for kata-nginx pod & LoadBalancer VIP..."
kubectl wait --for=condition=Ready pod/kata-nginx --timeout=120s >/dev/null
for _ in $(seq 1 15); do
  curl -sf --connect-timeout 2 "http://${LB_VIP}" >/dev/null 2>&1 && break
  sleep 2
done

echo "==> [A] Option B Control/Data Plane Placement"
NODE_IP="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
[[ "$NODE_IP" == "$MGMT_IP" ]] && ok "Node InternalIP is $MGMT_IP" || fail "Node InternalIP is $NODE_IP (expected $MGMT_IP)"

check_blocked "kube-proxy DaemonSet is disabled" kubectl -n kube-system get ds kube-proxy

K8S_EP="$(kubectl get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')"
[[ "$K8S_EP" == "$MGMT_IP" ]] && ok "kubernetes API endpoint is $MGMT_IP" || fail "kubernetes API endpoint is $K8S_EP (expected $MGMT_IP)"

ETCD_OUT="$(talosctl etcd members --nodes "$MGMT_IP")"
grep -q "https://${MGMT_IP}:2379" <<<"$ETCD_OUT" && grep -q "https://${MGMT_IP}:2380" <<<"$ETCD_OUT" \
  && ok "etcd client/peer URLs pinned to $MGMT_IP" \
  || fail "etcd URLs not pinned to $MGMT_IP"

check "etcd :2379 reachable on mgmt IP ($MGMT_IP)" nc -zw2 "$MGMT_IP" 2379
check_blocked "etcd :2379 unbound/blocked on data IP ($DATA_IP)" nc -zw2 "$DATA_IP" 2379

L2_OUT="$(kubectl -n kube-system exec ds/cilium -- cilium-dbg statedb dump | grep -A 3 '"l2-announce":')"
grep -q "\"IP\":\"${LB_VIP}\"" <<<"$L2_OUT" && grep -q "\"NetworkInterface\":\"${IFACE_DATA}\"" <<<"$L2_OUT" \
  && ok "Cilium L2 announces $LB_VIP on $IFACE_DATA" \
  || fail "Cilium L2 announcement missing for $LB_VIP on $IFACE_DATA"

check "Kata Nginx LoadBalancer VIP http://${LB_VIP} responds HTTP 200" curl -sf --connect-timeout 5 "http://${LB_VIP}"

echo "==> [B] Kata MicroVM Kernel Isolation"
HOST_KERNEL="$(kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.kernelVersion}')"
POD_KERNEL="$(kubectl exec kata-nginx -- uname -r)"
[[ -n "$POD_KERNEL" && "$POD_KERNEL" != "$HOST_KERNEL" ]] \
  && ok "kata-nginx guest kernel ($POD_KERNEL) isolated from host ($HOST_KERNEL)" \
  || fail "kata-nginx kernel ($POD_KERNEL) matches host ($HOST_KERNEL)"

echo "==> [C] Talos nftables Host Firewall"
NFT_OUT="$(talosctl get nftableschains ingress -o yaml --nodes "$MGMT_IP")"
grep -q 'policy: drop' <<<"$NFT_OUT" \
  && ok "Talos ingress nftables chain has policy: drop" \
  || fail "Talos ingress nftables chain does not have policy: drop"

echo "==> [D] Pod DNS, Internet Egress & Isolation (inside kata-nginx)"
check "Internal DNS via ClusterIP (kubernetes.default.svc.cluster.local)" \
  kubectl exec kata-nginx -- nslookup kubernetes.default.svc.cluster.local
check "External DNS via ClusterIP (example.com)" \
  kubectl exec kata-nginx -- nslookup example.com
check "Internet egress (https://example.com)" \
  kubectl exec kata-nginx -- wget -q --spider --timeout=5 https://example.com

for target in "10.50.50.11 22" "10.50.50.1 80" "192.168.88.1 80"; do
  read -r host port <<<"$target"
  check_blocked "DMZ egress deny -> ${host}:${port}" \
    kubectl exec kata-nginx -- nc -zw2 "$host" "$port"
done

for port in 50000 50001 2379 2380 10250 4244; do
  check_blocked "Host firewall blocks pod -> ${DATA_IP}:${port}" \
    kubectl exec kata-nginx -- nc -zw2 "$DATA_IP" "$port"
done

echo "==> Summary: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
