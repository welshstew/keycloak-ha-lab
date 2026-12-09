#!/usr/bin/env bash
# Runs in the toolbox. From a throwaway pod in each site, checks that:
#   - the shared services (postgres, both GossipRouters) are reachable
#   - NOTHING in the other site is reachable (its nodes and API server)
set -uo pipefail
source /work/scripts/lib.sh
rc=0

declare -A NET=([site-a]=10.10.1 [site-b]=10.10.2)
declare -A PEER=([site-a]=site-b [site-b]=site-a)

for s in "${SITES[@]}"; do
  log "$s: network reachability from a pod"
  n=${NET[$s]}; p=${NET[${PEER[$s]}]}
  script="
    t() { if nc -z -w 2 \$1 \$2 2>/dev/null; then echo \"open    \$3\"; else echo \"blocked \$3\"; fi; }
    t $n.10 5432  'postgres ($n.10:5432)'
    t $n.21 7900  'gossip-router-1 ($n.21:7900)'
    t $n.22 7900  'gossip-router-2 ($n.22:7900)'
    t $p.100 6443 '${PEER[$s]} API server ($p.100:6443)'
    t $p.100 30080 '${PEER[$s]} server node Keycloak NodePort ($p.100:30080)'
    t $p.101 30080 '${PEER[$s]} agent node Keycloak NodePort ($p.101:30080)'
    t $p.10 5432  'postgres via the ${PEER[$s]} network ($p.10:5432)'
  "
  out=$(k "$s" run "isolation-check-$RANDOM" -n default --rm -i --restart=Never --quiet \
        --image=docker.io/library/busybox:1.37 -- sh -c "$script" 2>&1)
  while IFS= read -r line; do
    case "$line" in
      "open    postgres ("*|"open    gossip"*)  ok  "$line" ;;
      "blocked ${PEER[$s]}"*|"blocked postgres via"*) ok  "$line" ;;
      *) bad "$line"; rc=1 ;;
    esac
  done <<< "$out"
done
exit $rc
