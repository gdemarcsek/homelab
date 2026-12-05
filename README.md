# homelab

Simple kubernetes homelab infra for my little intel nuc: `ansible-playbook -K talos-build.yaml`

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
  - Management / Infra (VLAN 50): `10.50.50.0/24` (Fedora hypervisor, Talos & K8s control-plane APIs, outbound gateway `10.50.50.1`).
  - K8s Data Plane / Services (VLAN 40): `10.50.40.0/24` (Kubelet `InternalIP`, Cilium direct routing, L2 LoadBalancer VIPs; no default gateway).
  - Guest (VLAN 60): `192.168.60.0/24` (Untrusted Wi-Fi, `wlan-guest`).
  - OOB: `192.168.99.0/24` (Physical off-bridge backdoor port).

## 2. Server & Hypervisor Stack
- **Host**: Intel NUC running Fedora Server 40+.
  - Physical interface: `enp89s0` connected to Zyxel Port 8 (`8021q` module loaded; NetworkManager profiles in `files/network/`).
  - `br-mgmt` (enslaves `enp89s0`, untagged VLAN 50): Host IP `10.50.50.11/24` (Default Gateway: `10.50.50.1`).
  - `br-data` (enslaves `enp89s0.40`, tagged VLAN 40): IPv4/IPv6 disabled on the host so the hypervisor has no L3 presence on the data plane.
- **Hypervisor**: KVM / QEMU managed via libvirt.
- **VM Configuration (`talos-k8s`)**:
  - Dual vNIC setup:
    1. Management / Control Plane (`iface_mgmt`): `mac=52:54:00:00:00:01` (`enx525400000001`) bridged to `br-mgmt` (VLAN 50, IP `10.50.50.10/24`, default gateway `10.50.50.1` — operator endpoint for Talos API `:50000` & K8s API `:6443`, plus outbound internet egress).
    2. Data Plane (`iface_data`): `mac=52:54:00:00:00:02` (`enx525400000002`) bridged to `br-data` (VLAN 40, IP `10.50.40.10/24` — pinned kubelet `InternalIP`, Cilium direct routing, and L2 LoadBalancer VIPs).
  - System Extensions: `siderolabs/gvisor`, `siderolabs/kata-containers`.

## 3. Kubernetes & Cilium
- **Talos Version**: v1.7.6 (`kubelet.nodeIP.validSubnets` pinned to `10.50.40.0/24`).
- **CNI**: Cilium v1.16.1 (Kube-proxy replacement mode enabled on `enx525400000001` and `enx525400000002`).
  - Direct Routing Device: `enx525400000002` (data plane vNIC).
  - L2 Announcements: Enabled on `enx525400000002`.
  - LoadBalancer IP Pool: `10.50.40.200-220`.
  - Egress Policy (`dmz-block-lan-egress`): Cluster-wide Cilium policy denying pod egress to `192.168.1.0/24`, `192.168.88.0/24`, and `10.50.50.0/24` (isolating LAN and the management subnet while allowing internet egress via `10.50.50.1`).
  - Target Service: Kata Nginx LoadBalancer (port 80).

## 4. Pending / Next Evolutionary Steps

1. **Finish Control/Management vs. Data Plane Isolation** *(VLAN & Linux bridge split is done, but L3/L4 service & traffic isolation is still incomplete)*:
   - **Current gaps**:
     - `etcd` (`:2379-2380`) and `kube-apiserver` (`kubernetes` Service endpoint `:6443`) are not pinned to `10.50.50.0/24` yet and currently advertise `10.50.40.10` (`br-data`).
     - Control/management daemons (`:50000` Talos `apid`, `:6443` `kube-apiserver`, `:2379-2380` `etcd`, `:10250` `kubelet`, `:4244` Hubble) bind to `0.0.0.0` (`*`) with no host ingress firewall (`Cilium Host Firewall` is disabled and Talos `v1.7.6` predates `v1.8`'s native `NetworkRuleConfig`), leaving those sockets reachable on VLAN 40 (protected only by mTLS).
     - Outbound pod internet egress SNATs out `iface_mgmt` (`10.50.50.1` on `br-mgmt`) because VLAN 40 has no default gateway.
   - **Architecture decision for next session (leaning toward Option A)**:
     - **Option A (preferred)**: Keep east-west (`kubelet` `InternalIP` `:10250`, Cilium VXLAN `:8472`, Cilium `direct-routing-device`) and LoadBalancer VIPs on `br-data` (`10.50.40.0/24`) so pod traffic stays off `br-mgmt`; pin `cluster.etcd.advertisedSubnets` and `apiServer` advertise address to `10.50.50.0/24`; and enforce a host firewall on `iface_data` (`Cilium Host Firewall` or upgrading Talos to `v1.8+` `NetworkRuleConfig`) to drop `:50000/:6443/:2379-2380` on VLAN 40 and restrict `:10250/:8472` to cluster nodes.
     - **Option B (alternative)**: Move all cluster internals (`etcd`, `apiserver`, `kubelet` `InternalIP`, VXLAN, `direct-routing-device`) onto `br-mgmt` (`10.50.50.0/24`), and lock down `br-data` (`10.50.40.0/24`) via host firewall so `iface_data` serves external LoadBalancer VIPs only.
2. **Multi-node cluster**: Deploy 3 KVM instances of Talos to build a multi-node virtual cluster on the 64GB RAM NUC running Fedora Server. Each node should be given 18 GB of RAM and 4 to 6 vCPUs. Configure VM virtual disk cache to writeback.
3. **Remote Ingress**:
   - Deploy `cloudflared` tunnel as a Kubernetes deployment on the NUC to proxy subdomains to internal LoadBalancer services.
4. **IaC Transition**:
   - Use Terraform with the `bpg/routeros` provider against the RouterOS REST API, backed by SOPS for secret management.
5. **Service Mesh**:
   - Add SPIFFE/SPIRE workload identity, back it with TPM, install a service mesh and improve telemetry. Use ACME for auto TLS and ensure services have domain names to use locally.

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
                          +-----------------------------------------------------+
                          |                Talos Linux KVM VM                   |
                          |                    (talos-k8s)                      |
                          |                                                     |
                          |  NIC 1 (52:54:00:00:00:01 / enx525400000001)        |
                          |  IP: 10.50.50.10/24, GW: 10.50.50.1 (Mgmt / Egress) |
                          |  - Operator endpoint for Talos (:50000) & K8s API   |
                          |                                                     |
                          |  NIC 2 (52:54:00:00:00:02 / enx525400000002)        |
                          |  IP: 10.50.40.10/24, no GW (Data Plane / Services)  |
                          |  - Kubelet InternalIP & East-West Direct Routing    |
                          |  - Note: mgmt sockets bind * (host FW still TODO)   |
                          |                                                     |
                          |  Cilium CNI (Kube-Proxy Replacement):               |
                          |  - Direct Routing & L2 Announcements on NIC 2       |
                          |  - LoadBalancer VIP Pool: 10.50.40.200-220          |
                          |  - Egress Deny: 192.168.1/24, .88/24, 10.50.50/24   |
                          |  - Target App: Kata Nginx (port 80)                 |
                          +-----------------------------------------------------+
```

