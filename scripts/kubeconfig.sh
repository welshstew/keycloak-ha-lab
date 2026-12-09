#!/usr/bin/env bash
# Runs in the toolbox. k3s writes a kubeconfig that points at 127.0.0.1.
# Rewrite it to point at the server's address on that site's network.
set -euo pipefail
declare -A API=([site-a]=10.10.1.100 [site-b]=10.10.2.100)
for s in site-a site-b; do
  sed -e "s#https://127.0.0.1:6443#https://${API[$s]}:6443#" \
      -e "s#: default\$#: ${s}#" \
      "/work/.kube/$s/kubeconfig.yaml" > "/work/.kube/$s/config"
  chmod 600 "/work/.kube/$s/config"
  echo "==> $s: waiting for both nodes to be Ready"
  for _ in $(seq 1 60); do
    ready=$(kubectl --kubeconfig "/work/.kube/$s/config" get nodes --no-headers 2>/dev/null | grep -c ' Ready' || true)
    [[ "$ready" -ge 2 ]] && break
    sleep 3
  done
  kubectl --kubeconfig "/work/.kube/$s/config" get nodes -o wide
done
