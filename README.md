# homelab

Simple 3-node Talos Kubernetes homelab infra for my Intel NUC: `ansible-playbook -K talos-build.yaml` (runs [verify.sh](./verify.sh) at the end, which can also be run standalone).

## 1. Network Topology
- **Core Router**: MikroTik RouterOS v7.
  - Bridge VLAN Filtering enabled (trunks VLAN 40 and VLAN 50 to the managed switch).
  - DNS: Secure DoH via Cloudflare with full CA bundle verification (`verify-doh-cert=yes`).
  - Management services: WinBox and SSH restricted to `192.168.88.0/24` (and `192.168.99.0/24` for OOB).
  - VLAN 40 DHCP intentionally omits a default gateway so outbound cluster egress routes via `10.50.50.1` (`enp1s0`), keeping `10.50.40.0/24` strictly for L2 / inter-VLAN service and data-plane traffic.
  - Static DHCP leases pin each VM's MACs to deterministic IPs on VLAN 50 and VLAN 40.
- **Managed Switch**: Zyxel GS1200 series.
  - Uplink to MikroTik: Trunk (VLAN 40 & VLAN 50 tagged).
  - Port 8 (to NUC): Hybrid port — untagged VLAN 50 (PVID 50) + tagged VLAN 40.
- **Physical & VLAN Segments**:
  - LAN: `192.168.88.0/24` (Trusted personal devices, Mac).
  - Management / Cluster Internals (VLAN 50): `10.50.50.0/24` (Fedora hypervisor `.11`, Talos & K8s control-plane APIs, `etcd`, `kubelet` `InternalIP`, Cilium VXLAN/direct routing, outbound gateway `10.50.50.1`).
  - K8s External Services / DMZ Front-End (VLAN 40): `10.50.40.0/24` (attached to **worker nodes only**; Cilium L2 LoadBalancer VIPs `10.50.40.200–220`; no default gateway; host ingress blocked by Talos nftables firewall).
  - Guest (VLAN 60): `192.168.60.0/24` (Untrusted Wi-Fi, `wlan-guest`).
  - OOB: `192.168.99.0/24` (Physical off-bridge backdoor port).

## 2. Server & Hypervisor Stack
- **Host**: Intel NUC (i7-1165G7, 64 GB RAM) running Fedora Server 40+.
  - Physical interface: `enp89s0` connected to Zyxel Port 8 (`8021q` module loaded; NetworkManager profiles in `files/network/`).
  - `br-mgmt` (enslaves `enp89s0`, untagged VLAN 50): Host IP `10.50.50.11/24` (Default Gateway: `10.50.50.1`).
  - `br-data` (enslaves `enp89s0.40`, tagged VLAN 40): IPv4/IPv6 disabled on the host so the hypervisor has no L3 presence on the data plane.
- **Hypervisor**: KVM / QEMU managed via libvirt (`cache=writeback` virtio qcow2 disks).
- **3-Node VM Cluster (Option B — DMZ Front-End, Workloads on Workers Only)**:

  | VM / Node | Role | RAM | vCPUs | Disk | `enp1s0` (`br-mgmt` / VLAN 50) | `enp2s0` (`br-data` / VLAN 40) |
  |---|---|---|---|---|---|---|
  | `talos-cp-1` | Control Plane (tainted `NoSchedule`) | 10 GB | 2 | 40 GB | `52:54:00:00:00:01` → `10.50.50.10` | *None (L2 air-gapped from DMZ)* |
  | `talos-worker-1` | Worker (workloads + L2 LB) | 22 GB | 4 | 50 GB | `52:54:00:00:00:11` → `10.50.50.12` | `52:54:00:00:00:12` → `10.50.40.12` |
  | `talos-worker-2` | Worker (workloads + L2 LB) | 22 GB | 4 | 50 GB | `52:54:00:00:00:21` → `10.50.50.13` | `52:54:00:00:00:22` → `10.50.40.13` |

  - System Extensions (all nodes): `siderolabs/gvisor`, `siderolabs/kata-containers`.

## 3. Kubernetes & Cilium
- **Talos Version**: `v1.14.7` (with `workloadIsolation: true`, static `HostnameConfig`, `KubeNodeConfig.nodeIP.validSubnets` and `etcd` `advertisedSubnets`/`listenSubnets` pinned to `10.50.50.0/24`).
  - **Host Ingress Firewall** (native nftables on all 3 nodes): `NetworkDefaultActionConfig` set to `ingress: block`, with `NetworkRuleConfig` allowlists:
    - `:50000` (`apid`) & `:6443` (`kube-apiserver`): `10.50.50.0/24`, `192.168.88.0/24`, `192.168.99.0/24`.
    - `:6443` (`kube-apiserver` from pods): `10.244.0.0/16`.
    - `:2379-2380` (`etcd`), `:10250` (`kubelet`), `:50001` (`trustd`), `:4240`/`:4244-4245` (Cilium/Hubble), `:8472/udp` (Cilium VXLAN): `10.50.50.0/24` only.
    - `:68/udp` (DHCP renewals): `10.50.50.0/24`, `10.50.40.0/24`.
    - Everything else (including any management/cluster-internal access from VLAN 40) is dropped.
- **CNI**: Cilium `v1.20.5` (Kube-proxy replacement mode enabled, `operator.replicas=2`, `devices=enp+`, `bpf.hostLegacyRouting=true` for Talos hostDNS compatibility, `socketLB.hostNamespaceOnly=true` for Kata/gVisor & service mesh ClusterIP compatibility).
  - Direct Routing Device: `enp1s0` (management / cluster fabric vNIC on all nodes).
  - L2 Announcements: Enabled on `enp2s0` with `nodeSelector` excluding `node-role.kubernetes.io/control-plane` (workers only).
  - LoadBalancer IP Pool: `10.50.40.200-220` (`cilium.io/v2`).
  - Egress Policy (`dmz-block-lan-egress`): Cluster-wide Cilium policy (`enableDefaultDeny.egress: false`) denying pod egress to `192.168.88.0/24` (LAN), `192.168.60.0/24` (Guest), `192.168.99.0/24` (OOB), and `10.50.50.0/24` (Management/Hypervisor/Control Plane) while allowing cluster and internet egress.
  - Target Service: Kata Nginx LoadBalancer (`10.50.40.200:80`).

## 4. Pending / Next Evolutionary Steps

1. **Remote Ingress**:
   - Deploy `cloudflared` tunnel as a Kubernetes deployment on the NUC to proxy subdomains to internal LoadBalancer services.
2. **IaC Transition**:
   - Use Terraform with the `bpg/routeros` provider against the RouterOS REST API, backed by SOPS for secret management.
   - Optional: decide whether to keep pod internet SNAT via `10.50.50.1` or route pod egress out VLAN 40 via RouterOS forward rules.
3. **Service Mesh & Distributed Demo / CI-CD**:
   - Add SPIFFE/SPIRE workload identity, back it with TPM, install a service mesh (Istio or Linkerd), and improve telemetry. Use ACME for auto TLS and ensure services have domain names to use locally.
   - Deploy OpenTelemetry Demo (Astronomy Shop) and CI/CD infrastructure.

## Network Map

```
+-------------------------------------------------------------------------------------------------------+
|                                        PHYSICAL & L2 TOPOLOGY                                         |
+-------------------------------------------------------------------------------------------------------+

                                              [ Internet / WAN ]
                                                      |
                                                      | (ISP Cable -> SageCom ISP Router in PPPoE Passthrough)
                                                      v
                                        +----------------------------+
                                        |   MikroTik Router (Core)   |
                                        |        RouterOS v7         |
                                        +----------------------------+
                                          |          |            |
                     +--------------------+          |            +-----------------------+
                     | (Access PVID 60)              | (Trunk:    | (Dedicated Off-Bridge | (Bridge / Untagged)
                     v                               |  VLANs     |  Emergency Backdoor)  v
            +----------------------+                 |  40 & 50)  v                   [ LAN Wi-Fi / Ports ]
            | Virtual AP:          |                 |            +---------------+     - 192.168.88.0/24
            | wlan-guest           |                 |            | etherX (OOB)  |     - MacBook Pro
            | SSID: MikroTik-Guest |                 |            | 192.168.99.1  |     - Trusted Admin
            | Auth: WPA2/WPA3      |                 |            +---------------+
            +----------------------+                 v
                                            +------------------+
                                            |   Zyxel Switch   |
                                            +------------------+
                                                     |
                                                     | Port 8 (Hybrid: PVID 50 Untagged + VLAN 40 Tagged)
                                                     v
                              +---------------------------------------------+
                              |          NUC: Fedora Server 40+             |
                              |              NIC: enp89s0                   |
                              +---------------------------------------------+
                                    |                                 |
          [ br-mgmt (enp89s0) ]     |                                 | [ br-data (enp89s0.40) ]
          VLAN 50 Untagged          |                                 | VLAN 40 Tagged
          Host IP: 10.50.50.11/24   |                                 | Host IP: none (L2 only)
                    +---------------+---------------+                 +-------------------+
                    |               |               |                                     |
                    v               |               |                                     |
         +--------------------+     |               |                                     |
         |    talos-cp-1      |     |               |                                     |
         | (10 GB / 2 vCPU)   |     |               |                                     |
         | enp1s0: 10.50.50.10|     |               |                                     |
         | No VLAN 40 NIC!    |     |               |                                     |
         | Tainted NoSchedule |     |               |                                     |
         +--------------------+     |               |                                     |
                                    v               v                                     v
                         +--------------------+   +--------------------+    (enp2s0 attached to workers ONLY)
                         |   talos-worker-1   |   |   talos-worker-2   |<-----------------+
                         |  (22 GB / 4 vCPU)  |   |  (22 GB / 4 vCPU)  |
                         | enp1s0: 10.50.50.12|   | enp1s0: 10.50.50.13|
                         | enp2s0: 10.50.40.12|   | enp2s0: 10.50.40.13|
                         +--------------------+   +--------------------+
                                   \                     /
                                    +-------------------+
                                              |
                      Cilium CNI v1.20.5 (Kube-Proxy Replacement, operator x2):
                      - Direct Routing / VXLAN on enp1s0 (VLAN 50)
                      - L2 Announcements on enp2s0 (workers only, VLAN 40)
                      - LoadBalancer VIP Pool: 10.50.40.200-220
                      - Egress Deny: .88/24, .60/24, .99/24, 10.50.50/24
                      - Target App: Kata Nginx (10.50.40.200:80)
```
