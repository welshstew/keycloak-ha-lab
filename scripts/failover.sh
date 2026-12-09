#!/usr/bin/env bash
# Host-side failover drill.
#   1. Baseline: logins through the load balancer work across both sites
#   2. Site loss: stop BOTH k3s nodes of site-a (Keycloak and Infinispan go
#      with them). Measure how long until logins work again (site-b only).
#   3. Recovery: start site-a. When its pods are Ready, bring the site-a
#      backup online again in site-b's Infinispan, and push site-b's cache
#      state to site-a (the Keycloak multi-site "bring site online" procedure).
#   4. Baseline again, across both sites.
set -euo pipefail
cd "$(dirname "$0")/.."

[[ -f .env ]] && { set -a; source .env; set +a; }
export LAYOUT=${LAYOUT:-external} COMPOSE_PROFILES=${LAYOUT:-external}
COMPOSE=(podman compose)
tb() { "${COMPOSE[@]}" exec -T -e LAYOUT="$LAYOUT" toolbox "$@" 2>&1 | grep -v 'external compose provider' || return "${PIPESTATUS[0]}"; }
say() { printf '\n\033[1;35m### %s\033[0m\n' "$*"; }

echo "layout: $LAYOUT"
say "1/4 Baseline"
tb scripts/login-test.sh 4

say "2/4 Stopping site-a (both k3s nodes)"
"${COMPOSE[@]}" stop k3s-site-a-server k3s-site-a-agent 2>/dev/null
start=$(date +%s)
until tb scripts/login-test.sh 1 >/dev/null; do
  if (( $(date +%s) - start > 300 )); then echo "logins did not recover within 300s"; exit 1; fi
  sleep 2
done
echo "  logins working again after $(( $(date +%s) - start ))s (site-b only)"
tb scripts/login-test.sh 5
tb bash -c 'source scripts/lib.sh; echo "  site-b x-site status: $(ispn_rest site-b /rest/v2/caches/work/x-site/backups)"'

say "3/4 Restoring site-a"
"${COMPOSE[@]}" start k3s-site-a-server k3s-site-a-agent 2>/dev/null
tb bash -c '
  source scripts/lib.sh
  for i in $(seq 1 60); do k site-a get nodes >/dev/null 2>&1 && break; sleep 5; done
  # The k3s containers restarted, so every pod restarts IN PLACE. "rollout
  # status" returns at once then (no new revision), so instead wait until
  # all site-a pods have been Ready for 3 checks in a row.
  stable=0
  for i in $(seq 1 120); do
    notready=$(k site-a -n keycloak get pods --no-headers 2>/dev/null | awk "{split(\$2,a,\"/\"); if (a[1]!=a[2] || \$3!=\"Running\") print \$1}")
    n=$(k site-a -n keycloak get pods --no-headers 2>/dev/null | wc -l)
    if [[ -z "$notready" && $n -gt 0 ]]; then stable=$((stable+1)); else stable=0; fi
    [[ $stable -ge 3 ]] && break
    sleep 5
  done
  echo "  site-a: all pods Ready"
  # Wait until site-a has rejoined the bridge (it sees site-b in its view).
  for i in $(seq 1 60); do
    ispn_rest site-a /rest/v2/container/x-site/backups | grep -q "\"online\"" && break; sleep 5
  done
  # site-b took site-a offline while it was down. Bring it online again and
  # push the current state from site-b to site-a. Retry if a backup goes
  # offline again (a write that hit site-a while it was still settling).
  for attempt in 1 2 3; do
    for action in bring-online start-push-state; do
      k site-b -n keycloak exec infinispan-0 -c infinispan -- curl -s -o /dev/null -w "  site-b: $action -> HTTP %{http_code}\n" \
        --digest -u "${ISPN_USERNAME}:${ISPN_PASSWORD}" -X POST \
        "http://localhost:11222/rest/v2/container/x-site/backups/site-a?action=$action"
    done
    sleep 20
    st=$(ispn_rest site-b /rest/v2/container/x-site/backups)
    if [[ "$st" == *"\"status\":\"online\""* ]]; then echo "  site-b x-site status (all caches): $st"; break; fi
    echo "  site-b x-site status: $st (attempt $attempt, retrying)"
  done
'

say "4/4 Baseline again (both sites)"
sleep 10   # let HAProxy see site-a healthy again (rise 2 x inter 3s)
tb scripts/login-test.sh 6
