#!/usr/bin/env bash
# Runs in the toolbox. Installs the charts into both sites.
#   0. (LAYOUT=in-cluster) the TLS Secret and the in-cluster GossipRouter
#   1. Infinispan in both sites, then wait until the cross-site view forms
#   2. Keycloak in site-a (it creates or migrates the shared DB schema),
#      then Keycloak in site-b
set -euo pipefail
source /work/scripts/lib.sh
LAYOUT=${LAYOUT:-external}
[[ "$LAYOUT" == operator ]] && exec /work/scripts/deploy-operator.sh

helm repo add codecentric "$KEYCLOAKX_REPO" --force-update >/dev/null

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
  xsite_tls_secret "$s"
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

# Switching back from LAYOUT=operator: remove its Infinispan and Keycloak.
for s in "${SITES[@]}"; do remove_operator_workloads "$s"; operators_idle "$s"; done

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
wait_xsite_online

# Keycloak registers its protobuf schema with Infinispan when Keycloak
# starts, and Infinispan keeps it in an internal replicated cache. If the
# Infinispan cluster was replaced as a whole (e.g. switching transport TLS on
# or off, which cannot be done as a rolling change), the schema is gone and
# Keycloak fails with "ISPN028022: The declared indexed type ... is not
# known". So Keycloak must (re)start after such a change.
#
# Order matters: upgrade Keycloak FIRST, and restart it only if the upgrade
# did not roll it anyway. A restart before the upgrade starts pods with the
# OLD settings. If those cannot work with the new Infinispan (e.g. TLS just
# switched on), the pod crash-loops, and a StatefulSet does not replace a
# broken pod during a rolling update: the new settings never arrive.
for s in site-a site-b; do   # site-a first: one Keycloak creates or migrates the DB schema
  log "Keycloak (codecentric/keycloakx) in $s"
  kc_old=$(k "$s" -n "$NS" get statefulset keycloak -o jsonpath='{.status.updateRevision}' 2>/dev/null || true)
  install_keycloak "$s" >/dev/null
  kc_new=$(k "$s" -n "$NS" get statefulset keycloak -o jsonpath='{.metadata.generation}/{.status.updateRevision}')
  ispn_new=$(k "$s" -n "$NS" get statefulset infinispan -o jsonpath='{.status.updateRevision}')
  if [[ -n "$kc_old" && -n "${ISPN_REV[$s]}" && "${ISPN_REV[$s]}" != "$ispn_new" ]]; then
    # Wait for the controller to publish the revision of the new spec.
    for i in $(seq 1 12); do
      [[ "$(k "$s" -n "$NS" get statefulset keycloak -o jsonpath='{.status.observedGeneration}')" == "${kc_new%%/*}" ]] && break; sleep 1
    done
    if [[ "$(k "$s" -n "$NS" get statefulset keycloak -o jsonpath='{.status.updateRevision}')" == "$kc_old" ]]; then
      k "$s" -n "$NS" rollout restart statefulset/keycloak >/dev/null
      ok "$s: Infinispan changed (${ISPN_REV[$s]} -> $ispn_new): restarting Keycloak to re-register its schema"
    else
      ok "$s: Infinispan changed: Keycloak rolls with its new settings (schema registered on start)"
    fi
  fi
  k "$s" -n "$NS" rollout status statefulset/keycloak --timeout=15m
done

log "Done. Keycloak through the load balancer: http://localhost:${LAB_HOST_PORT} (admin console: /admin)"
