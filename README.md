# homelab

Simple kubernetes homelab infra for my little intel nuc: `ansible-playbook -K talos-build.yaml` (runs [verify.sh](./verify.sh) at the end, which can also be run standalone).

## 1. Network Topology
- **Core Router**: MikroTik RouterOS v7.
  - Bridge VLAN Filtering enabled (trunks VLAN 40 and VLAN 50 to the managed switch).
  - DNS: Secure DoH via Cloudflare with full CA bundle verification (`verify-doh-cert=yes`).
  - Management services: WinBox and SSH restricted to `192.168.88.0/24` (and `192.168.99.0/24` for OOB).
  - VLAN 40 DHCP intentionally omits a default gateway so outbound cluster egress routes via `10.50.50.1` (`iface_mgmt`), keeping `10.50.40.0/24` strictly for L2 / inter-VLAN service and data-plane traffic.
- **Managed Switch**: Zyxel GS1200 series.
  - Uplink to MikroTik: Trunk (VLAN 40 & VLAN 50 tagged).
  - Port 8 (to NUC): Hybrid port — untagged VLAN 50 (PVID 50) + tagged VLAN 40.
- **Physical & VLAN Segments**:
  - LAN: `192.168.88.0/24` (Trusted personal devices, Mac).
  - Management / Cluster Internals (VLAN 50): `10.50.50.0/24` (Fedora hypervisor, Talos & K8s control-plane APIs, `etcd`, `kubelet` `InternalIP`, Cilium VXLAN/direct routing, outbound gateway `10.50.50.1`).
  - K8s External Services / DMZ Front-End (VLAN 40): `10.50.40.0/24` (Cilium L2 LoadBalancer VIPs only; no default gateway; host ingress blocked by Talos nftables firewall).
  - Guest (VLAN 60): `192.168.60.0/24` (Untrusted Wi-Fi, `wlan-guest`).
  - OOB: `192.168.99.0/24` (Physical off-bridge backdoor port).

## 2. Server & Hypervisor Stack
- **Host**: Intel NUC running Fedora Server 40+.
  - Physical interface: `enp89s0` connected to Zyxel Port 8 (`8021q` module loaded; NetworkManager profiles in `files/network/`).
  - `br-mgmt` (enslaves `enp89s0`, untagged VLAN 50): Host IP `10.50.50.11/24` (Default Gateway: `10.50.50.1`).
  - `br-data` (enslaves `enp89s0.40`, tagged VLAN 40): IPv4/IPv6 disabled on the host so the hypervisor has no L3 presence on the data plane.
- **Hypervisor**: KVM / QEMU managed via libvirt.
- **VM Configuration (`talos-k8s`)**:
  - Dual vNIC setup (**Option B — DMZ Front-End**):
    1. Management / Cluster Fabric (`iface_mgmt`): `mac=52:54:00:00:00:01` (`enp1s0`) bridged to `br-mgmt` (VLAN 50, IP `10.50.50.10/24`, default gateway `10.50.50.1` — Talos API `:50000`, K8s API `:6443`, `etcd` `:2379-2380`, pinned `kubelet` `InternalIP` `:10250`, Cilium direct routing / VXLAN `:8472`, and outbound internet egress).
    2. Service Front-End (`iface_data`): `mac=52:54:00:00:00:02` (`enp2s0`) bridged to `br-data` (VLAN 40, IP `10.50.40.10/24` — Cilium L2 LoadBalancer VIPs only; no cluster/mgmt sockets allowed via Talos host ingress firewall).
  - System Extensions: `siderolabs/gvisor`, `siderolabs/kata-containers`.

## 3. Kubernetes & Cilium
- **Talos Version**: `v1.14.7` (with `workloadIsolation: true`, `KubeNodeConfig.nodeIP.validSubnets` and `etcd` `advertisedSubnets`/`listenSubnets` pinned to `10.50.50.0/24`).
  - **Host Ingress Firewall** (native nftables): `NetworkDefaultActionConfig` set to `ingress: block`, with `NetworkRuleConfig` allowlists:
    - `:50000` (`apid`) & `:6443` (`kube-apiserver`): `10.50.50.0/24`, `192.168.88.0/24`, `192.168.99.0/24`.
    - `:6443` (`kube-apiserver` from pods): `10.244.0.0/16`.
    - `:2379-2380` (`etcd`), `:10250` (`kubelet`), `:50001` (`trustd`), `:4240`/`:4244-4245` (Cilium/Hubble), `:8472/udp` (Cilium VXLAN): `10.50.50.0/24` only.
    - `:68/udp` (DHCP renewals): `10.50.50.0/24`, `10.50.40.0/24`.
    - Everything else (including any management/cluster-internal access from VLAN 40) is dropped.
- **CNI**: Cilium `v1.20.5` (Kube-proxy replacement mode enabled on `enp1s0,enp2s0`, `bpf.hostLegacyRouting=true` for Talos hostDNS compatibility, `socketLB.hostNamespaceOnly=true` for Kata/gVisor & service mesh ClusterIP compatibility).
  - Direct Routing Device: `enp1s0` (management / cluster fabric vNIC).
  - L2 Announcements: Enabled on `enp2s0` (VLAN 40 service front-end vNIC).
  - LoadBalancer IP Pool: `10.50.40.200-220` (`cilium.io/v2`).
  - Egress Policy (`dmz-block-lan-egress`): Cluster-wide Cilium policy (`enableDefaultDeny.egress: false`) denying pod egress to `192.168.88.0/24` (LAN), `192.168.60.0/24` (Guest), `192.168.99.0/24` (OOB), and `10.50.50.0/24` (Management/Hypervisor) while allowing cluster and internet egress.
  - Target Service: Kata Nginx LoadBalancer (`10.50.40.200:80`).

## 4. Pending / Next Evolutionary Steps

1. **Multi-node cluster**: Deploy 3 KVM instances of Talos to build a multi-node virtual cluster on the 64GB RAM NUC running Fedora Server. Each node should be given 18 GB of RAM and 4 to 6 vCPUs. Configure VM virtual disk cache to writeback.
2. **Remote Ingress**:
   - Deploy `cloudflared` tunnel as a Kubernetes deployment on the NUC to proxy subdomains to internal LoadBalancer services.
3. **IaC Transition**:
   - Use Terraform with the `bpg/routeros` provider against the RouterOS REST API, backed by SOPS for secret management.
   - Optional: decide whether to keep pod internet SNAT via `10.50.50.1` or route pod egress out VLAN 40 via RouterOS forward rules.
4. **Service Mesh & Distributed Demo / CI-CD**:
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
                                    v                                 v
                          +------------------------------------------------------+
                          |                Talos Linux KVM VM                    |
                          |                (talos-k8s v1.14.7)                   |
                          |                                                      |
                          |  NIC 1 (52:54:00:00:00:01 / enp1s0)                    |
                          |  IP: 10.50.50.10/24, GW: 10.50.50.1 (Cluster Fabric) |
                          |  - Talos API (:50000), K8s API (:6443), etcd         |
                          |  - Kubelet InternalIP (:10250) & Cilium VXLAN        |
                          |                                                      |
                          |  NIC 2 (52:54:00:00:00:02 / enp2s0)                    |
                          |  IP: 10.50.40.10/24, no GW (DMZ Service Front-End)   |
                          |  - Cilium L2 LoadBalancer VIPs ONLY (10.50.40.200+)  |
                          |  - Talos nftables default-block drops host ingress   |
                          |                                                      |
                          |  Cilium CNI v1.20.5 (Kube-Proxy Replacement):        |
                          |  - Direct Routing on NIC 1; L2 Announcements on NIC2 |
                          |  - LoadBalancer VIP Pool: 10.50.40.200-220           |
                          |  - Egress Deny: .88/24, .60/24, .99/24, 10.50.50/24  |
                          |  - Target App: Kata Nginx (10.50.40.200:80)          |
                          +------------------------------------------------------+
```

