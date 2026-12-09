#!/usr/bin/env bash
# Runs in the toolbox.
set -uo pipefail
source /work/scripts/lib.sh
LAYOUT=${LAYOUT:-external}
rc=0

log "Pods"
for s in "${SITES[@]}"; do
  not_ready=$(k "$s" -n "$NS" get pods --no-headers | awk '{split($2,a,"/"); if (a[1]!=a[2] || $3!="Running") print $1}')
  if [[ -z "$not_ready" ]]; then ok "$s: all pods Running and Ready"; else bad "$s: not ready: $not_ready"; rc=1; fi
done

log "Infinispan cross-site status (per Keycloak cache)"
for s in "${SITES[@]}"; do
  for c in actionTokens authenticationSessions loginFailures work; do
    st=$(ispn_rest "$s" "/rest/v2/caches/$c/x-site/backups")
    if echo "$st" | grep -q '"online"'; then ok "$s/$c -> $st"; else bad "$s/$c -> $st"; rc=1; fi
  done
done

if [[ "$LAYOUT" == in-cluster ]]; then
  log "Layout A: TLS on the cross-site path"
  for s in "${SITES[@]}"; do
    l=$(k "$s" -n "$NS" logs deployment/xsite-router 2>/dev/null | grep -m1 'GossipRouter started')
    if grep -q 'TLS' <<< "$l"; then ok "$s router: ${l}"; else bad "$s router not using TLS: ${l:-no start line}"; rc=1; fi
    for p in infinispan-0 infinispan-1; do
      l=$(k "$s" -n "$NS" logs "$p" -c infinispan 2>/dev/null | grep -m1 -o "ISPN080060: SSL Transport using realm.*")
      if [[ -n "$l" ]]; then ok "$s/$p: $l"; else bad "$s/$p: transport TLS realm not active"; rc=1; fi
    done
  done
fi

if [[ "$LAYOUT" == operator ]]; then
  log "LAYOUT=operator: operator-managed resources and TLS on the cross-site path"
  for s in "${SITES[@]}"; do
    st=$(k "$s" -n "$NS" get infinispan infinispan -o jsonpath='{.status.conditions[?(@.type=="WellFormed")].status}')
    [[ "$st" == True ]] && ok "$s: Infinispan WellFormed" || { bad "$s: Infinispan not WellFormed"; rc=1; }
    st=$(k "$s" -n "$NS" get keycloak keycloak -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
    [[ "$st" == True ]] && ok "$s: Keycloak Ready" || { bad "$s: Keycloak not Ready"; rc=1; }
    l=$(k "$s" -n "$NS" logs deployment/infinispan-router 2>/dev/null | grep -m1 'GossipRouter started')
    if grep -q 'TLS' <<< "$l"; then ok "$s router (operator): ${l}"; else bad "$s router not using TLS: ${l:-no start line}"; rc=1; fi
    a=$(k "$s" -n "$NS" get deployment infinispan-router -o jsonpath='{.spec.template.spec.containers[0].args}')
    grep -q '"-tls_client_auth","need"' <<< "$a" && ok "$s router: client certificates required" || { bad "$s router: client auth not 'need'"; rc=1; }
  done
fi

log "Infinispan replication: write in site-a, read in site-b"
key="verify-$(date +%s)"
k site-a -n "$NS" exec infinispan-0 -c infinispan -- curl -s -o /dev/null --digest -u "${ISPN_USERNAME}:${ISPN_PASSWORD}" \
  -X PUT -H 'Content-Type: text/plain' -d "written-in-site-a" "http://localhost:11222/rest/v2/caches/work/${key}"
got=$(k site-b -n "$NS" exec infinispan-0 -c infinispan -- curl -s --digest -u "${ISPN_USERNAME}:${ISPN_PASSWORD}" \
  -H 'Accept: text/plain' "http://localhost:11222/rest/v2/caches/work/${key}")
if [[ "$got" == "written-in-site-a" ]]; then ok "site-b read '$got'"; else bad "site-b read '$got'"; rc=1; fi
k site-a -n "$NS" exec infinispan-0 -c infinispan -- curl -s -o /dev/null --digest -u "${ISPN_USERNAME}:${ISPN_PASSWORD}" \
  -X DELETE "http://localhost:11222/rest/v2/caches/work/${key}"

log "HAProxy backends"
curl -s "http://10.10.1.5:8404/;csv" | awk -F, '$1=="keycloak" && $2!="BACKEND" && $2!="FRONTEND" {printf "  %-14s %s\n", $2, $18}'

log "Logins through the load balancer (round robin, no stickiness)"
/work/scripts/login-test.sh 10 || rc=1

exit $rc
