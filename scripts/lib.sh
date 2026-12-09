# Shared helpers for the scripts that run inside the toolbox container.
# shellcheck shell=bash

SITES=(site-a site-b)
NS=keycloak

# Pinned upstream charts
INFINISPAN_CHART=${INFINISPAN_CHART:-https://github.com/infinispan/infinispan-helm-charts/archive/refs/tags/0.9.0.tar.gz}
KEYCLOAKX_REPO=https://codecentric.github.io/helm-charts
KEYCLOAKX_VERSION=${KEYCLOAKX_VERSION:-7.4.0}

# LAYOUT=operator: pinned operators
OLM_VERSION=${OLM_VERSION:-v0.46.0}
ISPN_OPERATOR_CSV=${ISPN_OPERATOR_CSV:-infinispan-operator.v2.5.19}
KEYCLOAK_OPERATOR_VERSION=${KEYCLOAK_OPERATOR_VERSION:-26.8.2}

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

# Namespace and the Secrets every layout uses (Infinispan identities, DB,
# Keycloak admin and remote-cache credentials).
secrets() {
  local s=$1
  k "$s" create namespace "$NS" --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
  # Identities batch for the Infinispan chart (deploy.security.secretName).
  # It creates the user Keycloak connects as, plus the chart's metrics user.
  k "$s" -n "$NS" create secret generic infinispan-identities \
    --from-literal=username=monitor \
    --from-literal=password="${ISPN_PASSWORD}-monitor" \
    --from-literal=identities-batch="user create ${ISPN_USERNAME} -p ${ISPN_PASSWORD} -g admin
user create monitor -p ${ISPN_PASSWORD}-monitor --users-file metrics-users.properties --groups-file metrics-groups.properties" \
    --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
  k "$s" -n "$NS" create secret generic keycloak-db \
    --from-literal=username="${KC_DB_USERNAME}" \
    --from-literal=password="${KC_DB_PASSWORD}" \
    --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
  k "$s" -n "$NS" create secret generic keycloak-secrets \
    --from-literal=admin-username="${KC_ADMIN_USERNAME}" \
    --from-literal=admin-password="${KC_ADMIN_PASSWORD}" \
    --from-literal=ispn-username="${ISPN_USERNAME}" \
    --from-literal=ispn-password="${ISPN_PASSWORD}" \
    --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
  # LAYOUT=operator: the Infinispan Operator's endpoint users, and the
  # Keycloak Operator's bootstrap admin (it wants username/password keys).
  k "$s" -n "$NS" create secret generic infinispan-operator-identities \
    --from-literal=identities.yaml="credentials:
  - username: ${ISPN_USERNAME}
    password: ${ISPN_PASSWORD}
    roles: [admin]" \
    --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
  k "$s" -n "$NS" create secret generic keycloak-bootstrap-admin \
    --from-literal=username="${KC_ADMIN_USERNAME}" \
    --from-literal=password="${KC_ADMIN_PASSWORD}" \
    --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
  ok "$s: namespace and secrets"
}


# Layout A and LAYOUT=operator: the cross-site TLS stores from .certs/
# (scripts/gen-xsite-certs.sh, run by ./lab.sh up).
xsite_tls_secret() {
  local s=$1
  [[ -f /work/.certs/truststore.p12 ]] || { bad "no .certs/ - run ./lab.sh up (it runs scripts/gen-xsite-certs.sh)"; exit 1; }
  k "$s" -n "$NS" create secret generic xsite-tls \
    --from-file=router.p12="/work/.certs/router-$s.p12" \
    --from-file=transport.p12="/work/.certs/transport-$s.p12" \
    --from-file=truststore.p12=/work/.certs/truststore.p12 \
    --from-literal=password=changeit \
    --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
}

# Wait until a resource is gone: wait_gone <site> <kind/name>
wait_gone() {
  local s=$1 r=$2
  for _ in $(seq 1 120); do
    k "$s" -n "$NS" get "$r" >/dev/null 2>&1 || return 0
    sleep 5
  done
  bad "$s: $r still present after 10 min"; exit 1
}

# Switching layouts. The Helm layouts and LAYOUT=operator create objects with
# the same names (StatefulSets infinispan and keycloak, Service infinispan),
# so the other side's workloads must be gone first. Operators and OLM stay
# installed (idle) when switching back to a Helm layout.
remove_operator_workloads() {
  local s=$1
  if k "$s" get crd keycloaks.k8s.keycloak.org >/dev/null 2>&1 && k "$s" -n "$NS" get keycloak keycloak >/dev/null 2>&1; then
    k "$s" -n "$NS" delete keycloak keycloak --wait=true >/dev/null
    k "$s" -n "$NS" delete service keycloak-lb --ignore-not-found >/dev/null
    wait_gone "$s" statefulset/keycloak
    ok "$s: removed the operator-managed Keycloak"
  fi
  if k "$s" get crd infinispans.infinispan.org >/dev/null 2>&1 && k "$s" -n "$NS" get infinispan infinispan >/dev/null 2>&1; then
    k "$s" -n "$NS" delete cache --all --wait=true >/dev/null 2>&1 || true
    k "$s" -n "$NS" delete infinispan infinispan --wait=true >/dev/null
    k "$s" -n "$NS" delete ingressroutetcp infinispan-xsite --ignore-not-found >/dev/null 2>&1 || true
    wait_gone "$s" statefulset/infinispan
    wait_gone "$s" service/infinispan
    ok "$s: removed the operator-managed Infinispan"
  fi
}

remove_helm_workloads() {
  local s=$1 r removed=0
  for r in keycloak xsite-router infinispan; do
    if h "$s" status "$r" -n "$NS" >/dev/null 2>&1; then
      h "$s" uninstall "$r" -n "$NS" --wait >/dev/null
      ok "$s: removed helm release $r"; removed=1
    fi
  done
  # Only after an uninstall: on a rerun these names belong to the operators.
  if [[ $removed == 1 ]]; then
    wait_gone "$s" statefulset/keycloak
    wait_gone "$s" statefulset/infinispan
    wait_gone "$s" service/infinispan
  fi
}

# Wait until each site's Infinispan backs up to the other: all caches online.
# A backup taken offline earlier (takeOffline after a failure) does not come
# back by itself. Once the bridge is up (status "mixed": some caches online),
# bring the rest online and push state.
wait_xsite_online() {
  local s p out i
  for s in "${SITES[@]}"; do
    p=$([[ $s == site-a ]] && echo site-b || echo site-a)
    for i in $(seq 1 60); do
      out=$(ispn_rest "$s" /rest/v2/container/x-site/backups 2>/dev/null || true)
      if [[ "$out" == *"\"$p\":{\"status\":\"online\"}"* ]]; then ok "$s: $out"; break; fi
      if [[ "$out" == *'"status":"mixed"'* || "$out" == *'"status":"offline"'* ]] && (( i % 6 == 0 )); then
        for a in bring-online start-push-state; do
          k "$s" -n "$NS" exec infinispan-0 -c infinispan -- curl -s -o /dev/null --digest \
            -u "${ISPN_USERNAME}:${ISPN_PASSWORD}" -X POST \
            "http://localhost:11222/rest/v2/container/x-site/backups/$p?action=$a"
        done
        ok "$s: backups to $p were offline ($out): bring-online + push-state"
      fi
      [[ $i -eq 60 ]] && { bad "$s: cross-site not online: $out"; exit 1; }
      sleep 5
    done
  done
}

# Operator resources: wait until the operator has processed the latest spec
# (status.observedGeneration == metadata.generation), so a following
# "wait --for=condition=Ready" does not see the previous version's status.
wait_observed() {
  local s=$1 r=$2 i g o
  for i in $(seq 1 60); do
    g=$(k "$s" -n "$NS" get "$r" -o jsonpath='{.metadata.generation}')
    o=$(k "$s" -n "$NS" get "$r" -o jsonpath='{.status.observedGeneration}')
    [[ -n "$o" && "$o" == "$g" ]] && return 0
    sleep 5
  done
  bad "$s: $r: operator did not observe generation $g"; exit 1
}
