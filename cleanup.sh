#!/bin/bash

virsh destroy talos-k8s 2>/dev/null || true
virsh undefine talos-k8s --remove-all-storage --nvram 2>/dev/null || true

rm -f ./talosconfig \
      ./kubeconfig \
      ./controlplane.yaml \
      ./worker.yaml \
      ./patch.yaml \
      ./patch-controlplane.yaml
