#!/bin/bash

for vm in talos-k8s talos-cp-1 talos-worker-1 talos-worker-2; do
  virsh destroy "$vm" 2>/dev/null || true
  virsh undefine "$vm" --remove-all-storage --nvram 2>/dev/null || true
done

rm -f ./talosconfig \
      ./kubeconfig \
      ./controlplane.yaml \
      ./worker.yaml \
      ./patch.yaml \
      ./patch-controlplane.yaml \
      ./patch-worker.yaml \
      ./talos-cp-*.yaml \
      ./talos-worker-*.yaml
