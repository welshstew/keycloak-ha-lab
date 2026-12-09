#!/usr/bin/env bash
# Runs in the toolbox. Installs the charts into both sites.
#   0. (LAYOUT=in-cluster) the TLS Secret and the in-cluster GossipRouter
#   1. Infinispan in both sites, then wait until the cross-site view forms
#   2. Keycloak in site-a (it creates or migrates the shared DB schema),
#      then Keycloak in site-b
set -euo pipefail
source /work/scripts/lib.sh
LAYOUT=${LAYOUT:-external}

helm repo add codecentric "$KEYCLOAKX_REPO" --force-update >/dev/null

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
    --from-literal=password="${KC_DB_PASSWORD}" \
    --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
  k "$s" -n "$NS" create secret generic keycloak-secrets \
    --from-literal=admin-username="${KC_ADMIN_USERNAME}" \
    --from-literal=admin-password="${KC_ADMIN_PASSWORD}" \
    --from-literal=ispn-username="${ISPN_USERNAME}" \
    --from-literal=ispn-password="${ISPN_PASSWORD}" \
    --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
  ok "$s: namespace and secrets"
}

install_infinispan() {
  local s=$1
  local layout_values=()
  if [[ "$LAYOUT" == in-cluster ]]; then
    layout_values=(-f /work/values/layout-in-cluster/infinispan.yaml -f "/work/values/$s/infinispan-in-cluster.yaml")
  fi
  h "$s" upgrade --install infinispan "$INFINISPAN_CHART" -n "$NS" \
    -f /work/values/infinispan-common.yaml -f "/work/values/$s/infinispan.yaml" "${layout_values[@]}"
}

# Layout A: wait for k3s's bundled Traefik (the stand-in for the OpenShift
# router). k3s installs it through HelmChart jobs after start-up; the first
# attempt can fail until the CRD chart is in and then retries.
wait_ingress() {
  local s=$1
  for i in $(seq 1 60); do
    k "$s" -n kube-system get deployment traefik >/dev/null 2>&1 && break
    [[ $i -eq 60 ]] && { bad "$s: Traefik not installed after 5 min"; exit 1; }
    sleep 5
  done
  k "$s" -n kube-system rollout status deployment/traefik --timeout=5m >/dev/null
  ok "$s: ingress (Traefik, :443 on every node) ready"
}

# Layout A: one GossipRouter per site, in the cluster, TLS with client certs.
install_router() {
  local s=$1
  wait_ingress "$s"
  [[ -f /work/.certs/truststore.p12 ]] || { bad "no .certs/ - run ./lab.sh up (it runs scripts/gen-xsite-certs.sh)"; exit 1; }
  k "$s" -n "$NS" create secret generic xsite-tls \
    --from-file=router.p12="/work/.certs/router-$s.p12" \
    --from-file=transport.p12="/work/.certs/transport-$s.p12" \
    --from-file=truststore.p12=/work/.certs/truststore.p12 \
    --from-literal=password=changeit \
    --dry-run=client -o yaml | k "$s" apply -f - >/dev/null
  h "$s" upgrade --install xsite-router /work/charts/xsite-gossip-router -n "$NS" \
    -f "/work/values/$s/gossip-router.yaml" >/dev/null
  k "$s" -n "$NS" rollout status deployment/xsite-router --timeout=5m >/dev/null
  ok "$s: GossipRouter (TLS, client auth) exposed as $(k "$s" -n "$NS" get ingressroutetcp xsite-router -o jsonpath='{.spec.routes[0].match}')"
}

install_keycloak() {
  local s=$1
  h "$s" upgrade --install keycloak codecentric/keycloakx --version "$KEYCLOAKX_VERSION" -n "$NS" \
    -f /work/values/keycloak-common.yaml -f "/work/values/$s/keycloak.yaml" \
    --set lab.hostname="http://localhost:${LAB_HOST_PORT}" \
    --set database.username="${KC_DB_USERNAME}"
}

log "Namespaces and secrets"
for s in "${SITES[@]}"; do secrets "$s"; done

if [[ "$LAYOUT" == in-cluster ]]; then
  log "Layout A: in-cluster GossipRouters (charts/xsite-gossip-router)"
  for s in "${SITES[@]}"; do install_router "$s"; done
else
  # Switching back from layout A: remove the in-cluster routers.
  for s in "${SITES[@]}"; do
    h "$s" status xsite-router -n "$NS" >/dev/null 2>&1 && h "$s" uninstall xsite-router -n "$NS" >/dev/null && ok "$s: removed in-cluster router"
  done
fi

log "Infinispan (official chart) in both sites [layout: $LAYOUT]"
declare -A ISPN_REV
for s in "${SITES[@]}"; do
  ISPN_REV[$s]=$(k "$s" -n "$NS" get statefulset infinispan -o jsonpath='{.status.updateRevision}' 2>/dev/null || true)
  install_infinispan "$s" >/dev/null; ok "$s: helm release infinispan"
done
for s in "${SITES[@]}"; do
  k "$s" -n "$NS" rollout status statefulset/infinispan --timeout=10m
done

log "Waiting for the Infinispan cross-site view (each site must see the other online)"
for s in "${SITES[@]}"; do
  for i in $(seq 1 60); do
    out=$(ispn_rest "$s" /rest/v2/caches/work/x-site/backups 2>/dev/null || true)
    if echo "$out" | grep -q '"online"'; then ok "$s: $out"; break; fi
    [[ $i -eq 60 ]] && { bad "$s: cross-site view not formed: $out"; exit 1; }
    sleep 5
  done
done

# Keycloak registers its protobuf schema with Infinispan when Keycloak
# starts, and Infinispan keeps it in an internal replicated cache. If the
# Infinispan cluster was replaced as a whole (e.g. switching transport TLS on
# or off, which cannot be done as a rolling change), the schema is gone and
# Keycloak fails with "ISPN028022: The declared indexed type ... is not
# known". Restart Keycloak in any site whose Infinispan revision changed.
for s in "${SITES[@]}"; do
  new=$(k "$s" -n "$NS" get statefulset infinispan -o jsonpath='{.status.updateRevision}')
  if [[ -n "${ISPN_REV[$s]}" && "${ISPN_REV[$s]}" != "$new" ]] && k "$s" -n "$NS" get statefulset keycloak >/dev/null 2>&1; then
    k "$s" -n "$NS" rollout restart statefulset/keycloak >/dev/null
    ok "$s: Infinispan changed (${ISPN_REV[$s]} -> $new): restarting Keycloak to re-register its schema"
  fi
done

log "Keycloak (codecentric/keycloakx) in site-a"
install_keycloak site-a >/dev/null
k site-a -n "$NS" rollout status statefulset/keycloak --timeout=15m

log "Keycloak (codecentric/keycloakx) in site-b"
install_keycloak site-b >/dev/null
k site-b -n "$NS" rollout status statefulset/keycloak --timeout=15m

log "Done. Keycloak through the load balancer: http://localhost:${LAB_HOST_PORT} (admin console: /admin)"
