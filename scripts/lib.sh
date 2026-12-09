# Shared helpers for the scripts that run inside the toolbox container.
# shellcheck shell=bash

SITES=(site-a site-b)
NS=keycloak

# Pinned upstream charts
INFINISPAN_CHART=${INFINISPAN_CHART:-https://github.com/infinispan/infinispan-helm-charts/archive/refs/tags/0.9.0.tar.gz}
KEYCLOAKX_REPO=https://codecentric.github.io/helm-charts
KEYCLOAKX_VERSION=${KEYCLOAKX_VERSION:-7.4.0}

# kubectl/helm for one site: k <site> get pods
k() { local s=$1; shift; kubectl --kubeconfig "/work/.kube/$s/config" "$@"; }
h() { local s=$1; shift; helm --kubeconfig "/work/.kube/$s/config" "$@"; }

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()  { printf '  \033[32m✔\033[0m %s\n' "$*"; }
bad() { printf '  \033[31m✘\033[0m %s\n' "$*"; }

# REST call to the site's Infinispan, run inside an Infinispan pod
ispn_rest() {
  local s=$1 path=$2
  k "$s" -n "$NS" exec infinispan-0 -c infinispan -- \
    curl -s --digest -u "${ISPN_USERNAME}:${ISPN_PASSWORD}" "http://localhost:11222${path}"
}
