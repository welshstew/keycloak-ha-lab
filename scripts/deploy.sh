#!/usr/bin/env bash
# Runs in the toolbox. Installs the upstream charts into both sites.
#   1. Infinispan in both sites, then wait until the cross-site view forms
#   2. Keycloak in site-a (it creates or migrates the shared DB schema),
#      then Keycloak in site-b
set -euo pipefail
source /work/scripts/lib.sh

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
  h "$s" upgrade --install infinispan "$INFINISPAN_CHART" -n "$NS" \
    -f /work/values/infinispan-common.yaml -f "/work/values/$s/infinispan.yaml"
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

log "Infinispan (official chart) in both sites"
for s in "${SITES[@]}"; do install_infinispan "$s" >/dev/null; ok "$s: helm release infinispan"; done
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

log "Keycloak (codecentric/keycloakx) in site-a"
install_keycloak site-a >/dev/null
k site-a -n "$NS" rollout status statefulset/keycloak --timeout=15m

log "Keycloak (codecentric/keycloakx) in site-b"
install_keycloak site-b >/dev/null
k site-b -n "$NS" rollout status statefulset/keycloak --timeout=15m

log "Done. Keycloak through the load balancer: http://localhost:${LAB_HOST_PORT} (admin console: /admin)"
