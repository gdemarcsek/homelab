#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export KUBECONFIG="$SCRIPT_DIR/kubeconfig"
export TALOSCONFIG="$SCRIPT_DIR/talosconfig"

CP_NAME="${CP_NAME:-talos-cp-1}"
CP_IP="${CP_IP:-10.50.50.10}"
WORKERS="${WORKERS:-talos-worker-1:10.50.50.12:10.50.40.12 talos-worker-2:10.50.50.13:10.50.40.13}"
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

echo "==> [A] Multi-Node Topology & Option B Placement"
CP_READY="$(kubectl get node "$CP_NAME" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
CP_NODE_IP="$(kubectl get node "$CP_NAME" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
[[ "$CP_READY" == "True" && "$CP_NODE_IP" == "$CP_IP" ]] \
  && ok "Control plane $CP_NAME is Ready with InternalIP $CP_IP" \
  || fail "Control plane $CP_NAME Ready=$CP_READY InternalIP=$CP_NODE_IP (expected True / $CP_IP)"

CP_TAINTS="$(kubectl get node "$CP_NAME" -o jsonpath='{.spec.taints[*].effect}')"
grep -q 'NoSchedule' <<<"$CP_TAINTS" \
  && ok "Control plane $CP_NAME retains NoSchedule taint" \
  || fail "Control plane $CP_NAME missing NoSchedule taint ($CP_TAINTS)"

CP_LINKS="$(talosctl get links --nodes "$CP_IP")"
if grep -qw "$IFACE_DATA" <<<"$CP_LINKS"; then
  fail "Control plane $CP_NAME unexpectedly has $IFACE_DATA attached"
else
  ok "Control plane $CP_NAME has no $IFACE_DATA (L2 air-gapped from VLAN 40)"
fi

for entry in $WORKERS; do
  IFS=: read -r w_name w_mgmt w_data <<<"$entry"
  w_ready="$(kubectl get node "$w_name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
  w_ip="$(kubectl get node "$w_name" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
  [[ "$w_ready" == "True" && "$w_ip" == "$w_mgmt" ]] \
    && ok "Worker $w_name is Ready with InternalIP $w_mgmt" \
    || fail "Worker $w_name Ready=$w_ready InternalIP=$w_ip (expected True / $w_mgmt)"
done

POD_NODE="$(kubectl get pod kata-nginx -o jsonpath='{.spec.nodeName}')"
[[ -n "$POD_NODE" && "$POD_NODE" != "$CP_NAME" ]] \
  && ok "kata-nginx scheduled on worker node ($POD_NODE)" \
  || fail "kata-nginx scheduled on unexpected node ($POD_NODE)"

check_blocked "kube-proxy DaemonSet is disabled" kubectl -n kube-system get ds kube-proxy

K8S_EP="$(kubectl get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')"
[[ "$K8S_EP" == "$CP_IP" ]] \
  && ok "kubernetes API endpoint is $CP_IP" \
  || fail "kubernetes API endpoint is $K8S_EP (expected $CP_IP)"

ETCD_OUT="$(talosctl etcd members --nodes "$CP_IP")"
grep -q "https://${CP_IP}:2379" <<<"$ETCD_OUT" && grep -q "https://${CP_IP}:2380" <<<"$ETCD_OUT" \
  && ok "etcd client/peer URLs pinned to $CP_IP" \
  || fail "etcd URLs not pinned to $CP_IP"

check "etcd :2379 reachable on control-plane mgmt IP ($CP_IP)" nc -zw2 "$CP_IP" 2379
for entry in $WORKERS; do
  IFS=: read -r w_name w_mgmt w_data <<<"$entry"
  check_blocked "etcd :2379 unbound/blocked on $w_name data IP ($w_data)" nc -zw2 "$w_data" 2379
done

L2_ANNOUNCERS=()
for entry in $WORKERS; do
  IFS=: read -r w_name w_mgmt w_data <<<"$entry"
  c_pod="$(kubectl -n kube-system get pods -l k8s-app=cilium --field-selector "spec.nodeName=${w_name}" -o jsonpath='{.items[0].metadata.name}')"
  c_l2="$(kubectl -n kube-system exec "$c_pod" -- cilium-dbg statedb dump | grep -A 3 '"l2-announce":' || true)"
  if grep -q "\"IP\":\"${LB_VIP}\"" <<<"$c_l2" && grep -q "\"NetworkInterface\":\"${IFACE_DATA}\"" <<<"$c_l2"; then
    L2_ANNOUNCERS+=("$w_name")
  fi
done
if (( ${#L2_ANNOUNCERS[@]} == 1 )); then
  ok "Cilium L2 announces $LB_VIP on $IFACE_DATA via worker ${L2_ANNOUNCERS[0]}"
else
  fail "Expected exactly 1 worker announcing $LB_VIP on $IFACE_DATA (found: ${L2_ANNOUNCERS[*]:-none})"
fi

CP_CILIUM_POD="$(kubectl -n kube-system get pods -l k8s-app=cilium --field-selector "spec.nodeName=${CP_NAME}" -o jsonpath='{.items[0].metadata.name}')"
CP_L2="$(kubectl -n kube-system exec "$CP_CILIUM_POD" -- cilium-dbg statedb dump | grep -A 3 '"l2-announce":' || true)"
if grep -q "\"IP\":\"${LB_VIP}\"" <<<"$CP_L2"; then
  fail "Control plane $CP_NAME unexpectedly announcing $LB_VIP"
else
  ok "Control plane $CP_NAME does not announce $LB_VIP"
fi

check "Kata Nginx LoadBalancer VIP http://${LB_VIP} responds HTTP 200" curl -sf --connect-timeout 5 "http://${LB_VIP}"

echo "==> [B] Kata MicroVM Kernel Isolation"
HOST_KERNEL="$(kubectl get node "$POD_NODE" -o jsonpath='{.status.nodeInfo.kernelVersion}')"
POD_KERNEL="$(kubectl exec kata-nginx -- uname -r)"
[[ -n "$POD_KERNEL" && "$POD_KERNEL" != "$HOST_KERNEL" ]] \
  && ok "kata-nginx guest kernel ($POD_KERNEL) isolated from $POD_NODE host ($HOST_KERNEL)" \
  || fail "kata-nginx kernel ($POD_KERNEL) matches $POD_NODE host ($HOST_KERNEL)"

echo "==> [C] Talos nftables Host Firewall (all nodes)"
ALL_NODES=("${CP_NAME}:${CP_IP}")
for entry in $WORKERS; do
  IFS=: read -r w_name w_mgmt w_data <<<"$entry"
  ALL_NODES+=("${w_name}:${w_mgmt}")
done
for node_entry in "${ALL_NODES[@]}"; do
  IFS=: read -r n_name n_ip <<<"$node_entry"
  NFT_OUT="$(talosctl get nftableschains ingress -o yaml --nodes "$n_ip")"
  grep -q 'policy: drop' <<<"$NFT_OUT" \
    && ok "$n_name ($n_ip) Talos ingress nftables chain has policy: drop" \
    || fail "$n_name ($n_ip) Talos ingress nftables chain missing policy: drop"
done

echo "==> [D] Pod DNS, Internet Egress & Isolation (inside kata-nginx on $POD_NODE)"
check "Internal DNS via ClusterIP (kubernetes.default.svc.cluster.local)" \
  kubectl exec kata-nginx -- nslookup kubernetes.default.svc.cluster.local
check "External DNS via ClusterIP (example.com)" \
  kubectl exec kata-nginx -- nslookup example.com
check "Internet egress (https://example.com)" \
  kubectl exec kata-nginx -- wget -q --spider --timeout=5 https://example.com

for target in "10.50.50.11 22" "10.50.50.1 80" "192.168.88.1 80" "${CP_IP} 50000"; do
  read -r host port <<<"$target"
  check_blocked "DMZ egress deny -> ${host}:${port}" \
    kubectl exec kata-nginx -- nc -zw2 "$host" "$port"
done

for entry in $WORKERS; do
  IFS=: read -r w_name w_mgmt w_data <<<"$entry"
  for port in 50000 50001 2379 2380 10250 4244; do
    check_blocked "Host firewall blocks pod -> ${w_name} ${w_data}:${port}" \
      kubectl exec kata-nginx -- nc -zw2 "$w_data" "$port"
  done
done

echo "==> Summary: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
