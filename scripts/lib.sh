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

# REST call to the site's Infinispan, run inside infinispan-0. Port 11222
# serves Hot Rod and REST, so with Hot Rod TLS the REST API is HTTPS too.
# curl checks the server certificate like Keycloak does: against the CA and
# the Service name (resolved to this pod, so the call stays local). The CA
# comes from the endpoint Secret, mounted by the chart at /etc/encrypt/endpoint
# and by the Infinispan Operator at /etc/encrypt/keystore.
#   ispn_curl <site> <path> [more curl options]
ispn_curl() {
  local s=$1 path=$2; shift 2
  k "$s" -n "$NS" exec infinispan-0 -c infinispan -- sh -c '
    ca=$(ls /etc/encrypt/endpoint/ca.crt /etc/encrypt/keystore/ca.crt 2>/dev/null | head -1)
    host=infinispan.$0.svc.cluster.local
    url=$1; shift
    exec curl -s --cacert "$ca" --resolve "$host:11222:127.0.0.1" "$@" "https://$host:11222$url"' \
    "$NS" "$path" --digest -u "${ISPN_USERNAME}:${ISPN_PASSWORD}" "$@"
}
ispn_rest() { ispn_curl "$1" "$2"; }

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
  hotrod_tls_secrets "$s"
  # HTTPS between the load balancer and Keycloak (PEM, kubernetes.io/tls:
  # read by the keycloakx values and by the Keycloak Operator's tlsSecret).
  k "$s" -n "$NS" create secret tls keycloak-tls \
    --cert="/work/.certs/keycloak-$s.crt" --key="/work/.certs/keycloak-$s.key" \
    --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
  ok "$s: namespace and secrets (incl. TLS: infinispan-endpoint-tls, infinispan-ca, keycloak-tls)"
}


# Layout A and LAYOUT=operator: the cross-site TLS stores from .certs/
# (scripts/gen-xsite-certs.sh, run by ./lab.sh up).
# Hot Rod TLS (every layout): the site's Infinispan endpoint keystore, and the
# CA alone for Keycloak's trust store. Key names suit both installers: the
# chart mounts the whole Secret, the Infinispan Operator reads keystore.p12,
# alias and password.
hotrod_tls_secrets() {
  local s=$1
  [[ -f "/work/.certs/hotrod-$s.p12" ]] || { bad "no .certs/hotrod-$s.p12 - run ./lab.sh up (it runs scripts/gen-xsite-certs.sh)"; exit 1; }
  k "$s" -n "$NS" create secret generic infinispan-endpoint-tls \
    --from-file=keystore.p12="/work/.certs/hotrod-$s.p12" \
    --from-file=ca.crt=/work/.certs/ca.crt \
    --from-literal=alias=server \
    --from-literal=password=changeit \
    --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
  k "$s" -n "$NS" create secret generic infinispan-ca \
    --from-file=ca.crt=/work/.certs/ca.crt \
    --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
}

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
          ispn_curl "$s" "/rest/v2/container/x-site/backups/$p?action=$a" -o /dev/null -X POST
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

# Lab memory: OLM and the two operators stay installed after leaving
# LAYOUT=operator, but they are not needed by the Helm layouts (measured:
# about 0.3 GiB per cluster). Scale them to zero there, and back up for
# LAYOUT=operator. OLM first: it would restore the CSV-managed deployments
# (infinispan-operator, packageserver) to their CSV replica counts.
operators_idle() {
  local s=$1 d
  k "$s" get namespace olm >/dev/null 2>&1 || return 0
  for d in olm/olm-operator olm/catalog-operator olm/packageserver \
           operators/infinispan-operator-controller-manager "$NS"/keycloak-operator; do
    k "$s" -n "${d%%/*}" scale deployment "${d#*/}" --replicas=0 >/dev/null 2>&1 || true
  done
  ok "$s: OLM and operators scaled to 0 (installed, not running)"
}
operators_active() {
  local s=$1 d
  k "$s" get namespace olm >/dev/null 2>&1 || return 0
  for d in olm/olm-operator olm/catalog-operator; do
    k "$s" -n olm scale deployment "${d#*/}" --replicas=1 >/dev/null 2>&1 || true
  done
  # OLM brings packageserver and the Infinispan Operator back to their CSV
  # replica counts; scale them too, so this does not wait for OLM.
  k "$s" -n olm scale deployment packageserver --replicas=2 >/dev/null 2>&1 || true
  k "$s" -n operators scale deployment infinispan-operator-controller-manager --replicas=1 >/dev/null 2>&1 || true
  k "$s" -n "$NS" scale deployment keycloak-operator --replicas=1 >/dev/null 2>&1 || true
}
