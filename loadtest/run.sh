#!/usr/bin/env bash
# Host-side. Load and fault-injection tests against the running lab layout.
#
#   loadtest/run.sh capacity [rates...]     step load: 2 min at each rate (logins/s)
#   loadtest/run.sh fault <scenario>...     constant load, inject a fault, restore, heal
#   loadtest/run.sh all                     capacity, then every fault scenario
#
# Fault scenarios (site-a is the one hurt; site-b stays healthy):
#   kc-pod        force-delete one Keycloak pod (crash)
#   ispn-pod      force-delete one Infinispan pod (crash)
#   node          stop one k3s node (the agent) for $FAULT seconds
#   router        lose a GossipRouter: external = stop gossip-router-1;
#                 layout A = scale site-a's router to 0; operator = kill
#                 site-a's router pod (the operator recreates it)
#   link          cut the link between the sites while both stay up:
#                 external = stop both GossipRouters; layout A/operator = stop wan
#   site          lose site-a entirely (both k3s nodes) for $FAULT seconds
#   link-fenced   link cut, then site-a fenced in HAProxy after 15 s; on
#                 restore: bring-online + push-state, then site-a back in
#   site-rejoin   site lost; on restore site-a is held out of HAProxy until
#                 bring-online + push-state are done
#   site-planned  planned maintenance: drain site-a in HAProxy and take it
#                 offline in site-b's Infinispan first, then stop it
#
# Each fault run: k6 at $RATE logins/s for PRE+FAULT+POST seconds; fault at
# PRE, restore at PRE+FAULT; then loadtest/heal.sh. Results per scenario in
# $RESULTS/<layout>/<scenario>/: k6 csv + summary, events, timeline, result.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -f .env ]] && { set -a; source .env; set +a; }
export LAYOUT=${LAYOUT:-external} COMPOSE_PROFILES=${LAYOUT:-external}
COMPOSE=(podman compose)
tb() { "${COMPOSE[@]}" exec -T -e LAYOUT="$LAYOUT" toolbox "$@" 2>&1 | grep -v 'external compose provider' || return "${PIPESTATUS[0]}"; }
hap() { "${COMPOSE[@]}" exec -T haproxy sh -c "echo '$1' | socat stdio /tmp/haproxy.sock" 2>&1 | grep -v 'external compose provider' || true; }

RESULTS=${RESULTS:-results/$(date +%Y%m%d)}
RATE=${RATE:-3}
PRE=${PRE:-60} FAULT=${FAULT:-180} POST=${POST:-120}
K6_IMAGE=${K6_IMAGE:-docker.io/grafana/k6:2.4.0}
NET=$(podman network ls --format '{{.Name}}' | grep -m1 'site-a-net$')
LG=kc-ha-lab-loadgen
now() { date +%s; }
ev() { echo "$(now) $*" >> "$OUT/events.txt"; echo "  [$(date +%H:%M:%S)] $*"; }

k6_run() {   # k6_run <outdir> <rate> <duration-seconds>
  local out=$1 rate=$2 dur=$3
  mkdir -p "$out"; chmod 777 "$out"
  local abs; abs=$(cd "$out" && pwd)   # must be under /Users (shared with the podman machine)
  podman rm -f "$LG" >/dev/null 2>&1 || true
  podman run -d --name "$LG" --network "$NET" \
    -v "$PWD/loadtest:/scripts:ro" -v "$abs:/out" \
    -e RATE="$rate" -e DURATION="${dur}s" -e OUT=/out \
    "$K6_IMAGE" run -q --out csv=/out/k6.csv.gz /scripts/login.js >/dev/null
}
k6_wait() {
  local out=$1
  podman wait "$LG" >/dev/null 2>&1 || true
  podman logs "$LG" > "$out/k6.log" 2>&1 || true
  podman rm -f "$LG" >/dev/null 2>&1 || true
}

# ---- faults: inject_<name> / restore_<name>
inject_kc-pod()   { tb bash -c 'source scripts/lib.sh; k site-a -n keycloak delete pod keycloak-0 --grace-period=0 --force' >/dev/null; ev "killed site-a keycloak-0"; }
restore_kc-pod()  { ev "nothing to restore (StatefulSet recreates the pod)"; }
inject_ispn-pod() { tb bash -c 'source scripts/lib.sh; k site-a -n keycloak delete pod infinispan-0 --grace-period=0 --force' >/dev/null; ev "killed site-a infinispan-0"; }
restore_ispn-pod(){ ev "nothing to restore (StatefulSet recreates the pod)"; }
inject_node()     { "${COMPOSE[@]}" stop k3s-site-a-agent >/dev/null 2>&1; ev "stopped k3s-site-a-agent"; }
restore_node()    { "${COMPOSE[@]}" start k3s-site-a-agent >/dev/null 2>&1; ev "started k3s-site-a-agent"; }
inject_router() {
  case "$LAYOUT" in
    external)   "${COMPOSE[@]}" stop gossip-router-1 >/dev/null 2>&1; ev "stopped gossip-router-1 (of 2 shared routers)" ;;
    in-cluster) tb bash -c 'source scripts/lib.sh; k site-a -n keycloak scale deployment xsite-router --replicas=0' >/dev/null; ev "scaled site-a xsite-router to 0" ;;
    operator)   tb bash -c 'source scripts/lib.sh; for p in $(k site-a -n keycloak get pods -o name | grep infinispan-router); do k site-a -n keycloak delete "$p" --grace-period=0 --force; done' >/dev/null; ev "killed site-a's operator-managed router pod" ;;
  esac
}
restore_router() {
  case "$LAYOUT" in
    external)   "${COMPOSE[@]}" start gossip-router-1 >/dev/null 2>&1; ev "started gossip-router-1" ;;
    in-cluster) tb bash -c 'source scripts/lib.sh; k site-a -n keycloak scale deployment xsite-router --replicas=1' >/dev/null; ev "scaled site-a xsite-router to 1" ;;
    operator)   ev "nothing to restore (the operator recreated the router)" ;;
  esac
}
inject_link() {
  if [[ "$LAYOUT" == external ]]; then "${COMPOSE[@]}" stop gossip-router-1 gossip-router-2 >/dev/null 2>&1; ev "stopped both GossipRouters (sites cannot replicate)"
  else "${COMPOSE[@]}" stop wan >/dev/null 2>&1; ev "stopped wan (no 443 between the sites)"; fi
}
restore_link() {
  if [[ "$LAYOUT" == external ]]; then "${COMPOSE[@]}" start gossip-router-1 gossip-router-2 >/dev/null 2>&1; ev "started both GossipRouters"
  else "${COMPOSE[@]}" start wan >/dev/null 2>&1; ev "started wan"; fi
}
inject_site()  { "${COMPOSE[@]}" stop k3s-site-a-server k3s-site-a-agent >/dev/null 2>&1; ev "stopped site-a (both k3s nodes)"; }
restore_site() { "${COMPOSE[@]}" start k3s-site-a-server k3s-site-a-agent >/dev/null 2>&1; ev "started site-a"; }
inject_site-planned() {
  for sv in site-a-server site-a-agent; do hap "set server keycloak-sites/$sv state drain"; done
  ev "HAProxy: site-a draining (no new requests)"
  sleep 15
  tb bash -c 'source scripts/lib.sh; ispn_curl site-b "/rest/v2/container/x-site/backups/site-a?action=take-offline" -o /dev/null -X POST' >/dev/null
  ev "site-b Infinispan: site-a taken offline (all caches)"
  "${COMPOSE[@]}" stop k3s-site-a-server k3s-site-a-agent >/dev/null 2>&1; ev "stopped site-a (both k3s nodes)"
}
restore_site-planned() {
  "${COMPOSE[@]}" start k3s-site-a-server k3s-site-a-agent >/dev/null 2>&1; ev "started site-a (still drained in HAProxy)"
  tb loadtest/heal.sh > "$OUT/heal-before-ready.txt" 2>&1 || true
  ev "site-a healthy, bring-online + push-state done: $(tail -1 "$OUT/heal-before-ready.txt")"
  for sv in site-a-server site-a-agent; do hap "set server keycloak-sites/$sv state ready"; done
  ev "HAProxy: site-a back in rotation"
}

# The two "-fenced/-rejoin" scenarios follow the multi-site practice: when the
# sites cannot replicate, take one out of the load balancer (fence it); let a
# site serve again only after bring-online + push-state.
fence_a()   { for sv in site-a-server site-a-agent; do hap "set server keycloak-sites/$sv state maint"; done; }
unfence_a() { for sv in site-a-server site-a-agent; do hap "set server keycloak-sites/$sv state ready"; done; }
inject_link-fenced() {
  inject_link; sleep 15; fence_a; ev "HAProxy: site-a fenced (maint) 15 s after the cut"
}
restore_link-fenced() {
  restore_link
  tb loadtest/heal.sh > "$OUT/heal-before-ready.txt" 2>&1 || true
  ev "bring-online + push-state done: $(sed 's/\x1b\[[0-9;]*m//g' "$OUT/heal-before-ready.txt" | grep -v '^\s*$' | tail -1)"
  unfence_a; ev "HAProxy: site-a back in rotation"
}
inject_site-rejoin()  { inject_site; }
restore_site-rejoin() {
  fence_a; ev "HAProxy: site-a held out (maint) before it starts"
  restore_site
  tb loadtest/heal.sh > "$OUT/heal-before-ready.txt" 2>&1 || true
  ev "site-a healthy, bring-online + push-state done: $(sed 's/\x1b\[[0-9;]*m//g' "$OUT/heal-before-ready.txt" | grep -v '^\s*$' | tail -1)"
  unfence_a; ev "HAProxy: site-a back in rotation"
}

heal() {
  "${COMPOSE[@]}" up -d --no-recreate >/dev/null 2>&1 || true
  for sv in site-a-server site-a-agent site-b-server site-b-agent; do hap "set server keycloak-sites/$sv state ready" >/dev/null; done
  [[ "$LAYOUT" == in-cluster ]] && tb bash -c 'source scripts/lib.sh; k site-a -n keycloak scale deployment xsite-router --replicas=1' >/dev/null 2>&1 || true
  local r; r=$(tb loadtest/heal.sh 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -v '^\s*$' | tail -1)
  echo "$r"
}

fault() {
  local sc=$1
  OUT="$RESULTS/$LAYOUT/$sc"; rm -rf "$OUT"; mkdir -p "$OUT"
  echo "==> [$LAYOUT] $sc: $RATE logins/s, fault at ${PRE}s for ${FAULT}s, then ${POST}s"
  local h; h=$(heal); echo "  pre-check: $h"; echo "$h" > "$OUT/heal-pre.txt"
  [[ "$h" == healthy* ]] || { echo "  SKIPPED: lab not healthy before the run"; echo "skipped: $h" > "$OUT/result.txt"; return 0; }
  echo "$(now) k6 start rate=$RATE" > "$OUT/events.txt"
  k6_run "$OUT" "$RATE" $((PRE + FAULT + POST))
  sleep "$PRE"; "inject_$sc"
  sleep "$FAULT"; "restore_$sc"
  k6_wait "$OUT"; ev "k6 done"
  local t0; t0=$(now)
  h=$(heal); ev "heal: $h"
  echo "$h" > "$OUT/heal-post.txt"
  python3 loadtest/analyze.py "$OUT" | tee "$OUT/result.txt"
}

capacity() {
  local rates=("$@"); [[ ${#rates[@]} -eq 0 ]] && rates=(2 4 8 12)
  for r in "${rates[@]}"; do
    OUT="$RESULTS/$LAYOUT/capacity-$r"; rm -rf "$OUT"; mkdir -p "$OUT"
    echo "==> [$LAYOUT] capacity: $r logins/s for 120s"
    local h; h=$(heal); [[ "$h" == healthy* ]] || { echo "  SKIPPED: $h"; continue; }
    echo "$(now) k6 start rate=$r" > "$OUT/events.txt"
    k6_run "$OUT" "$r" 120; k6_wait "$OUT"
    python3 loadtest/analyze.py "$OUT" | tee "$OUT/result.txt"
  done
}

tb loadtest/setup-realm.sh 100
case "${1:-}" in
  capacity) shift; capacity "$@" ;;
  fault)    shift; for sc in "$@"; do fault "$sc"; done ;;
  all)      capacity; for sc in kc-pod ispn-pod node router link link-fenced site site-rejoin site-planned; do fault "$sc"; done ;;
  *) sed -n '2,25p' "$0"; exit 1 ;;
esac
