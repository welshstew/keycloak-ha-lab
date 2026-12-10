#!/usr/bin/env bash
# Runs in the toolbox. Brings the lab back to a healthy baseline after a
# fault, and says what it had to do. Used between load/fault scenarios.
#   1. both sites' nodes Ready
#   2. every pod Ready, stable for 3 checks in a row
#   3. Infinispan cross-site online in both directions (bring-online +
#      push-state where a backup was taken offline: wait_xsite_online)
#   4. a login test through the load balancer; if it fails, restart Keycloak
#      (schema re-registration after an Infinispan cluster restart) and retry
# Exit 0 = healthy.
set -uo pipefail
source /work/scripts/lib.sh
t0=$(date +%s)
actions=()

for s in "${SITES[@]}"; do
  for i in $(seq 1 90); do
    nr=$(k "$s" get nodes --no-headers 2>/dev/null | awk '$2!="Ready"' | wc -l)
    n=$(k "$s" get nodes --no-headers 2>/dev/null | wc -l)
    [[ $n -gt 0 && $nr -eq 0 ]] && break
    sleep 5
  done
done

pods_stable() {
  local s=$1 stable=0 i nr n
  for i in $(seq 1 120); do
    nr=$(k "$s" -n "$NS" get pods --no-headers 2>/dev/null | awk '{split($2,a,"/"); if (a[1]!=a[2] || $3!="Running") print $1}' | wc -l)
    n=$(k "$s" -n "$NS" get pods --no-headers 2>/dev/null | wc -l)
    if [[ $n -gt 0 && $nr -eq 0 ]]; then stable=$((stable+1)); else stable=0; fi
    [[ $stable -ge 3 ]] && return 0
    sleep 5
  done
  return 1
}
for s in "${SITES[@]}"; do pods_stable "$s" || actions+=("$s: pods not stable after 10 min"); done

out=$(wait_xsite_online 2>&1) || actions+=("x-site not online: $out")
grep -q 'bring-online' <<<"$out" && actions+=("bring-online + push-state: $(grep -o 'site-[ab]: backups to site-[ab]' <<<"$out" | sort -u | tr '\n' ' ')")

if ! /work/scripts/login-test.sh 6 >/dev/null 2>&1; then
  sleep 20
  if ! /work/scripts/login-test.sh 6 >/dev/null 2>&1; then
    actions+=("logins failing after recovery: restarted Keycloak in both sites")
    for s in "${SITES[@]}"; do k "$s" -n "$NS" rollout restart statefulset/keycloak >/dev/null; done
    for s in "${SITES[@]}"; do k "$s" -n "$NS" rollout status statefulset/keycloak --timeout=10m >/dev/null; pods_stable "$s"; done
    /work/scripts/login-test.sh 6 >/dev/null 2>&1 || { echo "HEAL FAILED after $(( $(date +%s) - t0 ))s: ${actions[*]}"; exit 1; }
  fi
fi
echo "healthy after $(( $(date +%s) - t0 ))s${actions:+; actions: ${actions[*]}}"
