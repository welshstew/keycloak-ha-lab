#!/usr/bin/env bash
# Deploys the Keycloak multi-site setup (layout A) to two OpenShift clusters.
# Runs on your workstation, from anywhere: it finds the repo itself.
#
#   openshift/deploy.sh            install or upgrade everything
#   openshift/deploy.sh status     cross-site status and pods in both sites
#   openshift/deploy.sh render     render all manifests to openshift/rendered/ (no cluster changes)
#
# Needs: oc (or kubectl), helm 3.x, and podman or docker if CERTS_DIR does
# not exist yet. Settings: openshift/openshift.env (copy the .example).
# Every step is in openshift/README.md, so you can also run them by hand.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

ENV_FILE=${ENV_FILE:-openshift/openshift.env}
[[ -f "$ENV_FILE" ]] || { echo "missing $ENV_FILE (copy openshift/openshift.env.example)"; exit 1; }
set -a; source "$ENV_FILE"; set +a

NS=keycloak   # also in the tunnel hosts, the certificate SANs and lab.infinispanHost
SITES=(site-a site-b)
INFINISPAN_CHART=https://github.com/infinispan/infinispan-helm-charts/archive/refs/tags/0.9.0.tar.gz
KEYCLOAKX_REPO=https://codecentric.github.io/helm-charts
KEYCLOAKX_VERSION=7.4.0
CERTS_DIR=${CERTS_DIR:-openshift/.certs}
KUBECTL=$(command -v oc || command -v kubectl)

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()  { printf '  \033[32m✔\033[0m %s\n' "$*"; }
die() { printf '  \033[31m✘\033[0m %s\n' "$*"; exit 1; }

ctx() { case $1 in site-a) echo "$SITE_A_CONTEXT" ;; site-b) echo "$SITE_B_CONTEXT" ;; esac; }
k()   { local s=$1; shift; "$KUBECTL" --context "$(ctx "$s")" "$@"; }
h()   { local s=$1; shift; helm --kube-context "$(ctx "$s")" "$@"; }
peer() { [[ $1 == site-a ]] && echo site-b || echo site-a; }
ispn_rest() {   # ispn_rest <site> <path>: REST call inside infinispan-0
  k "$1" -n "$NS" exec infinispan-0 -c infinispan -- \
    curl -s --digest -u "${ISPN_USERNAME}:${ISPN_PASSWORD}" "http://localhost:11222$2"
}

# helm arguments per release and site: the single source for install and render
router_args() { echo "charts/xsite-gossip-router -f openshift/values/gossip-router.yaml -f openshift/values/$1/gossip-router.yaml"; }
ispn_args() {
  echo "$INFINISPAN_CHART -f values/infinispan-common.yaml -f values/$1/infinispan.yaml" \
       "-f openshift/values/infinispan.yaml -f openshift/values/$1/infinispan.yaml"
}
keycloak_args() {
  local a="codecentric/keycloakx --version $KEYCLOAKX_VERSION -f values/keycloak-common.yaml -f values/$1/keycloak.yaml"
  a+=" -f openshift/values/keycloak.yaml -f openshift/values/$1/keycloak.yaml --set database.username=${KC_DB_USERNAME}"
  [[ -n "${KEYCLOAK_ROUTE_CERT:-}" ]] && a+=" --set-file openshift.route.tls.certificate=$KEYCLOAK_ROUTE_CERT --set-file openshift.route.tls.key=$KEYCLOAK_ROUTE_KEY"
  echo "$a"
}

preflight() {
  log "Preflight"
  command -v helm >/dev/null || die "helm not found"
  for s in "${SITES[@]}"; do
    k "$s" auth can-i create deployments -n "$NS" >/dev/null 2>&1 \
      || k "$s" auth can-i create namespaces >/dev/null 2>&1 \
      || die "$s: context '$(ctx "$s")' cannot create resources (log in with oc login, check the context)"
    local host var
    host=$(sed -n 's/^ *host: *//p' "openshift/values/$s/gossip-router.yaml")
    var="XSITE_ROUTE_HOST_$(echo "${s#site-}" | tr a-z A-Z | sed 's/^/SITE_/')"
    [[ "$host" == "${!var}" ]] || die "$s: route host '$host' in openshift/values/$s/gossip-router.yaml differs from $var='${!var}'"
    ok "$s: context $(ctx "$s"), router route host $host"
  done
  if [[ ! -f "$CERTS_DIR/truststore.p12" ]]; then
    log "No $CERTS_DIR/: creating a private CA and keystores (scripts/gen-xsite-certs.sh)"
    CERTS_DIR="$CERTS_DIR" XSITE_ROUTE_HOST_SITE_A="$XSITE_ROUTE_HOST_SITE_A" \
      XSITE_ROUTE_HOST_SITE_B="$XSITE_ROUTE_HOST_SITE_B" XSITE_TLS_PASSWORD="$XSITE_TLS_PASSWORD" \
      scripts/gen-xsite-certs.sh >/dev/null
  fi
  for f in truststore.p12 router-site-a.p12 router-site-b.p12 transport-site-a.p12 transport-site-b.p12; do
    [[ -f "$CERTS_DIR/$f" ]] || die "missing $CERTS_DIR/$f"
  done
  ok "certificates in $CERTS_DIR"
  helm repo add codecentric "$KEYCLOAKX_REPO" --force-update >/dev/null
}

secrets() {
  local s=$1
  k "$s" get namespace "$NS" >/dev/null 2>&1 || k "$s" create namespace "$NS" >/dev/null
  apply_secret() { k "$s" -n "$NS" create secret generic "$@" --dry-run=client -o yaml | k "$s" apply -f - >/dev/null; }
  apply_secret infinispan-identities \
    --from-literal=username=monitor \
    --from-literal=password="${ISPN_PASSWORD}-monitor" \
    --from-literal=identities-batch="user create ${ISPN_USERNAME} -p ${ISPN_PASSWORD} -g admin
user create monitor -p ${ISPN_PASSWORD}-monitor --users-file metrics-users.properties --groups-file metrics-groups.properties"
  apply_secret keycloak-db --from-literal=password="${KC_DB_PASSWORD}"
  apply_secret keycloak-secrets \
    --from-literal=admin-username="${KC_ADMIN_USERNAME}" \
    --from-literal=admin-password="${KC_ADMIN_PASSWORD}" \
    --from-literal=ispn-username="${ISPN_USERNAME}" \
    --from-literal=ispn-password="${ISPN_PASSWORD}"
  apply_secret xsite-tls \
    --from-file=router.p12="$CERTS_DIR/router-$s.p12" \
    --from-file=transport.p12="$CERTS_DIR/transport-$s.p12" \
    --from-file=truststore.p12="$CERTS_DIR/truststore.p12" \
    --from-literal=password="$XSITE_TLS_PASSWORD"
  ok "$s: namespace $NS and secrets (infinispan-identities, keycloak-db, keycloak-secrets, xsite-tls)"
  if [[ "${APPLY_NETWORK_POLICIES:-false}" == true ]]; then
    k "$s" -n "$NS" apply -f openshift/manifests/networkpolicy.yaml >/dev/null
    ok "$s: network policies"
  fi
}

install_router() {
  local s=$1
  # shellcheck disable=SC2046
  h "$s" upgrade --install xsite-router $(router_args "$s") -n "$NS" >/dev/null
  k "$s" -n "$NS" rollout status deployment/xsite-router --timeout=5m >/dev/null
  local admitted
  admitted=$(k "$s" -n "$NS" get route xsite-router -o jsonpath='{.status.ingress[0].conditions[?(@.type=="Admitted")].status}')
  [[ "$admitted" == True ]] || die "$s: Route xsite-router not admitted (oc -n $NS describe route xsite-router)"
  ok "$s: GossipRouter up, Route $(k "$s" -n "$NS" get route xsite-router -o jsonpath='{.spec.host}') admitted (passthrough)"
}

deploy() {
  preflight
  log "Namespace and secrets"
  for s in "${SITES[@]}"; do secrets "$s"; done

  log "GossipRouters (charts/xsite-gossip-router, passthrough Route)"
  for s in "${SITES[@]}"; do install_router "$s"; done

  log "Infinispan (official chart)"
  # (bash 3.2 compatible, no associative arrays: rev_site_a, rev_site_b)
  for s in "${SITES[@]}"; do
    printf -v "rev_${s//-/_}" '%s' "$(k "$s" -n "$NS" get statefulset infinispan -o jsonpath='{.status.updateRevision}' 2>/dev/null || true)"
    # shellcheck disable=SC2046
    h "$s" upgrade --install infinispan $(ispn_args "$s") -n "$NS" >/dev/null
    ok "$s: helm release infinispan"
  done
  for s in "${SITES[@]}"; do k "$s" -n "$NS" rollout status statefulset/infinispan --timeout=10m >/dev/null; done

  log "Waiting for the cross-site view (each site must see the other online)"
  for s in "${SITES[@]}"; do
    local p; p=$(peer "$s")
    for i in $(seq 1 60); do
      out=$(ispn_rest "$s" /rest/v2/caches/authenticationSessions/x-site/backups 2>/dev/null || true)
      [[ "$out" == *"\"$p\":{\"status\":\"online\"}"* ]] && { ok "$s: $out"; break; }
      [[ $i -eq 60 ]] && die "$s: cross-site not online after 5 min: $out (see openshift/README.md, Troubleshooting)"
      sleep 5
    done
  done

  # Keycloak registers its protobuf schema with Infinispan only when it
  # starts. If the Infinispan cluster was replaced as a whole, restart it.
  for s in "${SITES[@]}"; do
    new=$(k "$s" -n "$NS" get statefulset infinispan -o jsonpath='{.status.updateRevision}')
    old_var="rev_${s//-/_}"; old=${!old_var}
    if [[ -n "$old" && "$old" != "$new" ]] && k "$s" -n "$NS" get statefulset keycloak >/dev/null 2>&1; then
      k "$s" -n "$NS" rollout restart statefulset/keycloak >/dev/null
      ok "$s: Infinispan changed: restarting Keycloak to re-register its schema"
    fi
  done

  for s in "${SITES[@]}"; do   # site-a first: one Keycloak creates or migrates the DB schema
    log "Keycloak (codecentric/keycloakx) in $s"
    # shellcheck disable=SC2046
    h "$s" upgrade --install keycloak $(keycloak_args "$s") -n "$NS" >/dev/null
    k "$s" -n "$NS" rollout status statefulset/keycloak --timeout=15m >/dev/null
    ok "$s: Keycloak ready; health: https://$(k "$s" -n "$NS" get route keycloak-health -o jsonpath='{.spec.host}')/health/ready"
  done
  log "Done. Point the global load balancer at both clusters (README, step 6)."
}

status() {
  for s in "${SITES[@]}"; do
    log "$s ($(ctx "$s"))"
    k "$s" -n "$NS" get pods,routes
    for c in actionTokens authenticationSessions loginFailures work; do
      echo "  $c -> $(ispn_rest "$s" "/rest/v2/caches/$c/x-site/backups")"
    done
  done
}

render() {
  local out=openshift/rendered
  rm -rf "$out"; mkdir -p "$out"
  helm repo add codecentric "$KEYCLOAKX_REPO" --force-update >/dev/null
  for s in "${SITES[@]}"; do
    # shellcheck disable=SC2046
    helm template xsite-router $(router_args "$s") -n "$NS" > "$out/$s-xsite-router.yaml"
    # shellcheck disable=SC2046
    helm template infinispan $(ispn_args "$s") -n "$NS" > "$out/$s-infinispan.yaml"
    # shellcheck disable=SC2046
    helm template keycloak $(keycloak_args "$s") -n "$NS" --api-versions route.openshift.io/v1 > "$out/$s-keycloak.yaml"
    ok "$s: $out/$s-*.yaml"
  done
}

case "${1:-deploy}" in
  deploy) deploy ;;
  status) status ;;
  render) render ;;
  *) echo "usage: $0 [deploy|status|render]"; exit 1 ;;
esac
