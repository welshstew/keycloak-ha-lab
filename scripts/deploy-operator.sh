#!/usr/bin/env bash
# Runs in the toolbox (./lab.sh deploy with LAYOUT=operator).
#   0. OLM, then the Infinispan Operator (OperatorHub.io, via OLM) and the
#      Keycloak Operator (plain manifests) in both sites
#   1. Infinispan resources (operator-managed GossipRouter with TLS, behind a
#      Traefik SNI passthrough route) and the four Cache resources
#   2. wait until each site sees the other online
#   3. Keycloak resources, site-a first (it creates or migrates the schema)
# The manifests are manifests/layout-operator/*.yaml, rendered per site.
set -euo pipefail
source /work/scripts/lib.sh
M=/work/manifests/layout-operator
OLM_URL=https://github.com/operator-framework/operator-lifecycle-manager/releases/download/$OLM_VERSION
KC_OP_URL=https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/$KEYCLOAK_OPERATOR_VERSION/kubernetes

peer()    { [[ $1 == site-a ]] && echo site-b || echo site-a; }
db_host() { [[ $1 == site-a ]] && echo 10.10.1.10 || echo 10.10.2.10; }   # postgres, as reached from each site
render() {  # render <file> <site>: fill in the __PLACEHOLDERS__
  local p; p=$(peer "$2")
  sed -e "s|__SITE__|$2|g" -e "s|__PEER__|$p|g" \
      -e "s|__PEER_ROUTE_HOST__|xsite-router-keycloak.apps.$p.lab|g" \
      -e "s|__ROUTE_HOST__|xsite-router-keycloak.apps.$2.lab|g" \
      -e "s|__DB_HOST__|$(db_host "$2")|g" \
      -e "s|__HOSTNAME__|http://localhost:${LAB_HOST_PORT}|g" \
      -e "s|__ISPN_OPERATOR_CSV__|${ISPN_OPERATOR_CSV}|g" "$M/$1"
}

install_olm() {
  local s=$1
  # Already installed (and the catalog removed, see below): nothing to do.
  if k "$s" -n operators get csv "$ISPN_OPERATOR_CSV" >/dev/null 2>&1; then
    ok "$s: OLM $OLM_VERSION (operator already installed)"; return
  fi
  if ! k "$s" -n olm get deployment olm-operator >/dev/null 2>&1; then
    k "$s" apply --server-side -f "$OLM_URL/crds.yaml" >/dev/null
    k "$s" wait --for=condition=Established -f "$OLM_URL/crds.yaml" --timeout=2m >/dev/null
    k "$s" apply --server-side -f "$OLM_URL/olm.yaml" >/dev/null
  fi
  k "$s" -n olm rollout status deployment/olm-operator --timeout=5m >/dev/null
  k "$s" -n olm rollout status deployment/catalog-operator --timeout=5m >/dev/null
  for i in $(seq 1 120); do   # the OperatorHub.io catalog image is large: first pull takes a while
    [[ "$(k "$s" -n olm get catalogsource operatorhubio-catalog -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null)" == READY ]] && break
    [[ $i -eq 120 ]] && { bad "$s: OperatorHub.io catalog not READY after 10 min"; exit 1; }
    sleep 5
  done
  ok "$s: OLM $OLM_VERSION, OperatorHub.io catalog READY"
}

install_infinispan_operator() {
  local s=$1 ip
  render olm-subscription.yaml "$s" | k "$s" apply -f - >/dev/null
  # installPlanApproval: Manual, so approve the plan for the pinned CSV (only that one).
  for i in $(seq 1 120); do
    [[ "$(k "$s" -n operators get csv "$ISPN_OPERATOR_CSV" -o jsonpath='{.status.phase}' 2>/dev/null)" == Succeeded ]] && break
    ip=$(k "$s" -n operators get installplan -o json | jq -r --arg c "$ISPN_OPERATOR_CSV" \
      '.items[] | select(.spec.approved==false and (.spec.clusterServiceVersionNames|index($c))) | .metadata.name' | head -1)
    [[ -n "$ip" ]] && k "$s" -n operators patch installplan "$ip" --type merge -p '{"spec":{"approved":true}}' >/dev/null
    [[ $i -eq 120 ]] && { bad "$s: $ISPN_OPERATOR_CSV not Succeeded after 10 min"; exit 1; }
    sleep 5
  done
  k "$s" -n operators rollout status deployment/infinispan-operator-controller-manager --timeout=5m >/dev/null
  ok "$s: Infinispan Operator ($ISPN_OPERATOR_CSV) Succeeded"
  # Lab memory: the OperatorHub.io catalog server (opm) needs ~500 MiB per
  # cluster and the podman machine OOM-killed it. It is only needed to
  # resolve and install; OLM keeps the installed CSV running without it.
  # Re-create the CatalogSource (from olm.yaml) to upgrade the operator.
  k "$s" -n olm delete catalogsource operatorhubio-catalog --ignore-not-found >/dev/null
  ok "$s: OperatorHub.io CatalogSource removed (lab memory; operator stays installed)"
}

install_keycloak_operator() {
  local s=$1
  # All CRDs of the release: the operator refuses to start if one it watches is missing.
  local crd
  for crd in keycloaks keycloakrealmimports keycloakoidcclients keycloaksamlclients; do
    k "$s" apply --server-side -f "$KC_OP_URL/$crd.k8s.keycloak.org-v1.yml" >/dev/null
  done
  k "$s" -n "$NS" apply -f "$KC_OP_URL/kubernetes.yml" >/dev/null   # watches its own namespace
  k "$s" -n "$NS" rollout status deployment/keycloak-operator --timeout=5m >/dev/null
  ok "$s: Keycloak Operator $KEYCLOAK_OPERATOR_VERSION"
}

log "Namespaces and secrets [layout: operator]"
for s in "${SITES[@]}"; do secrets "$s"; xsite_tls_secret "$s"; done

log "Switching from a Helm layout? Remove its releases first"
for s in "${SITES[@]}"; do remove_helm_workloads "$s"; done

log "Operators (OLM + Infinispan Operator, Keycloak Operator)"
# (a Helm layout scaled them to 0: see operators_idle in lib.sh)
for s in "${SITES[@]}"; do operators_active "$s"; install_olm "$s"; done
for s in "${SITES[@]}"; do install_infinispan_operator "$s"; install_keycloak_operator "$s"; done

log "Infinispan resources (operator-managed GossipRouter, TLS, SNI passthrough via Traefik)"
for s in "${SITES[@]}"; do
  render infinispan.yaml "$s" | k "$s" apply -f - >/dev/null
  ok "$s: Infinispan + IngressRouteTCP HostSNI(xsite-router-keycloak.apps.$s.lab)"
done
for s in "${SITES[@]}"; do
  # (Infinispan has no status.observedGeneration: WellFormed + the
  # StatefulSet rollout below cover a changed spec.)
  k "$s" -n "$NS" wait infinispan/infinispan --for=condition=WellFormed --timeout=15m >/dev/null
  k "$s" -n "$NS" rollout status statefulset/infinispan --timeout=15m >/dev/null
  k "$s" -n "$NS" rollout status deployment/infinispan-router --timeout=5m >/dev/null
  ok "$s: Infinispan WellFormed, router up"
done

log "Cache resources"
for s in "${SITES[@]}"; do
  render caches.yaml "$s" | k "$s" apply -f - >/dev/null
done
for s in "${SITES[@]}"; do
  k "$s" -n "$NS" wait cache --all --for=condition=Ready --timeout=5m >/dev/null
  ok "$s: caches $(k "$s" -n "$NS" get cache -o jsonpath='{.items[*].spec.name}')"
done

log "Waiting for the Infinispan cross-site view (each site must see the other online)"
wait_xsite_online

for s in "${SITES[@]}"; do
  log "Keycloak (Keycloak Operator) in $s"
  render keycloak.yaml "$s" | k "$s" apply -f - >/dev/null
  wait_observed "$s" keycloak/keycloak
  k "$s" -n "$NS" wait keycloak/keycloak --for=condition=Ready --timeout=15m >/dev/null
  k "$s" -n "$NS" rollout status statefulset/keycloak --timeout=15m >/dev/null
  ok "$s: Keycloak Ready"
done

log "Done. Keycloak through the load balancer: http://localhost:${LAB_HOST_PORT} (admin console: /admin)"
