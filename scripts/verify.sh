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

log "Hot Rod TLS between Keycloak and Infinispan"
for s in "${SITES[@]}"; do
  # 1. The server: port 11222 (Hot Rod + REST) is a TLS connector.
  # (grep -c, not -q: -q stops reading early, kubectl gets SIGPIPE, and
  # pipefail turns that into a false failure)
  if [[ $(k "$s" -n "$NS" logs infinispan-0 -c infinispan | grep -c 'ISPN080018: Connector SinglePort \[binding=default, address=https://0.0.0.0:11222, TLS') -gt 0 ]]; then
    ok "$s: Infinispan 11222 is TLS (Hot Rod + REST)"
  else bad "$s: Infinispan 11222 is not a TLS connector"; rc=1; fi
  # 2. Plain HTTP is refused.
  code=$(k "$s" -n "$NS" exec infinispan-0 -c infinispan -- curl -s -o /dev/null -w '%{http_code}' http://localhost:11222/rest/v2/container/health/status 2>/dev/null || true)
  if [[ "$code" == 000 ]]; then ok "$s: plain HTTP to 11222 refused"; else bad "$s: plain HTTP to 11222 answered $code"; rc=1; fi
  # 3. Keycloak's Hot Rod connections, as the servers see them: every one
  #    from a Keycloak pod must be TLS.
  ips=$(k "$s" -n "$NS" get pods -l 'app.kubernetes.io/name in (keycloak,keycloakx)' -o jsonpath='{.items[*].status.podIP}' 2>/dev/null)
  [[ -z "$ips" ]] && ips=$(k "$s" -n "$NS" get pods -l app=keycloak -o jsonpath='{.items[*].status.podIP}')
  conns=$(ispn_curl "$s" "/rest/v2/server/connections?global=true" \
    | jq -c --arg ips " $ips " '[.[] | select((.["remote-address"] | sub("^/";"") | sub(":[0-9]+$";"")) as $ip | $ips | contains(" " + $ip + " "))]')
  total=$(jq length <<<"$conns"); tls=$(jq '[.[] | select(.["ssl-protocol"] // "" | startswith("TLSv1."))] | length' <<<"$conns")
  proto=$(jq -r '[.[] | .["ssl-protocol"] + " " + .["ssl-cipher-suite"]] | unique | join(", ")' <<<"$conns")
  if [[ $total -gt 0 && $tls -eq $total ]]; then ok "$s: $tls/$total Keycloak connections use TLS ($proto)"
  else bad "$s: $tls/$total Keycloak connections use TLS"; rc=1; fi
done

log "HTTPS between the load balancer and Keycloak"
# From the toolbox (on both site networks), as HAProxy connects: to each
# node's NodePorts, checking the certificate against the lab CA and the name
# keycloak.keycloak.svc.
KC_NAME=keycloak.keycloak.svc
for ip in 10.10.1.100 10.10.1.101 10.10.2.100 10.10.2.101; do
  tls=$(curl -s -o /dev/null -w '%{http_code}' -m 5 --cacert /work/.certs/ca.crt \
    --resolve "$KC_NAME:30443:$ip" "https://$KC_NAME:30443/realms/master" || true)
  mgmt=$(curl -s -o /dev/null -w '%{http_code}' -m 5 --cacert /work/.certs/ca.crt \
    --resolve "$KC_NAME:30090:$ip" "https://$KC_NAME:30090/health/ready" || true)
  plain=$(curl -s -o /dev/null -w '%{http_code}' -m 5 "http://$ip:30080/realms/master" || true)
  if [[ "$tls" == 200 && "$mgmt" == 200 && "$plain" == 000 ]]; then
    ok "$ip: HTTPS 30443 -> $tls, management HTTPS 30090 -> $mgmt (certificate checked), plain HTTP 30080 refused"
  else bad "$ip: HTTPS 30443 -> $tls, management 30090 -> $mgmt, plain HTTP 30080 -> $plain (want 200/200/000)"; rc=1; fi
done
# HAProxy's own view: every backend UP, with its TLS health check passing
# (check_status L7OK; a certificate it rejects shows L6RSP/L6TOUT instead).
while IFS=, read -r name st chk; do
  if [[ "$st" == UP && "$chk" == L7OK ]]; then ok "HAProxy -> $name: $st ($chk over TLS, certificate verified)"
  else bad "HAProxy -> $name: $st ($chk)"; rc=1; fi
done < <(curl -s "http://10.10.1.5:8404/;csv" | awk -F, '$1=="keycloak-sites" && $2!="BACKEND" && $2!="FRONTEND" {print $2","$18","$37}')

log "Infinispan replication: write in site-a, read in site-b"
key="verify-$(date +%s)"
ispn_curl site-a "/rest/v2/caches/work/${key}" -o /dev/null \
  -X PUT -H 'Content-Type: text/plain' -d "written-in-site-a"
got=$(ispn_curl site-b "/rest/v2/caches/work/${key}" -H 'Accept: text/plain')
if [[ "$got" == "written-in-site-a" ]]; then ok "site-b read '$got'"; else bad "site-b read '$got'"; rc=1; fi
ispn_curl site-a "/rest/v2/caches/work/${key}" -o /dev/null -X DELETE

log "HAProxy backends"
curl -s "http://10.10.1.5:8404/;csv" | awk -F, '$1=="keycloak-sites" && $2!="BACKEND" && $2!="FRONTEND" {printf "  %-14s %s\n", $2, $18}'

log "Logins through the load balancer (round robin, no stickiness)"
/work/scripts/login-test.sh 10 || rc=1

exit $rc
