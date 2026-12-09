#!/usr/bin/env bash
# Runs in the toolbox. From a throwaway pod in each site, checks what the
# site can and cannot reach.
#
#   layout external   : postgres and both external GossipRouters open;
#                       NOTHING of the other site reachable.
#   layout in-cluster : postgres open; the peer's route host on 443 open
#                       (through the WAN path only); everything else of the
#                       other site blocked, including 443 on its nodes directly.
#   layout operator   : the same as in-cluster.
set -uo pipefail
source /work/scripts/lib.sh
LAYOUT=${LAYOUT:-external}
rc=0

declare -A NET=([site-a]=10.10.1 [site-b]=10.10.2)
declare -A PEER=([site-a]=site-b [site-b]=site-a)

for s in "${SITES[@]}"; do
  log "$s: network reachability from a pod [layout: $LAYOUT]"
  n=${NET[$s]}; peer=${PEER[$s]}; p=${NET[$peer]}
  # expect host port description   (expect = open | blocked)
  checks=(
    "open    $n.10 5432 postgres"
    "blocked $p.100 6443 $peer API server"
    "blocked $p.100 30443 $peer server node: Keycloak NodePort (HTTPS)"
    "blocked $p.101 30443 $peer agent node: Keycloak NodePort (HTTPS)"
    "blocked $p.10 5432 postgres via the $peer network"
  )
  if [[ "$LAYOUT" != external ]]; then
    checks+=(
      "open    xsite-router-keycloak.apps.$peer.lab 443 $peer route host (WAN path -> $peer ingress)"
      "blocked $p.100 443 $peer server node :443 directly"
      "blocked $p.101 443 $peer agent node :443 directly"
      "blocked $n.21 7900 external gossip-router-1 (not used in this layout)"
    )
  else
    checks+=(
      "open    $n.21 7900 gossip-router-1"
      "open    $n.22 7900 gossip-router-2"
    )
  fi

  script='t() { if nc -z -w 2 "$1" "$2" 2>/dev/null; then echo "open|$3"; else echo "blocked|$3"; fi; }'
  for c in "${checks[@]}"; do
    read -r _ host port desc <<< "$c"
    script+=$'\n'"t $host $port '$desc ($host:$port)'"
  done
  out=$(k "$s" run "isolation-check-$RANDOM" -n default --rm -i --restart=Never --quiet \
        --image=docker.io/library/busybox:1.37 -- sh -c "$script" 2>&1)

  i=0
  for c in "${checks[@]}"; do
    expect=$(awk '{print $1}' <<< "$c")
    line=$(sed -n "$((i+1))p" <<< "$out"); i=$((i+1))
    got=${line%%|*}; desc=${line#*|}
    if [[ "$got" == "$expect" ]]; then ok "$(printf '%-7s %s' "$got" "$desc")"; else bad "$(printf '%-7s %s (expected %s)' "$got" "$desc" "$expect")"; rc=1; fi
  done
done
exit $rc
