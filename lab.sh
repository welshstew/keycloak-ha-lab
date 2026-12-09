#!/usr/bin/env bash
# Host-side entry point. The host needs only podman and a compose provider
# (`podman compose` runs docker-compose or podman-compose). Every kubectl and
# helm command runs inside the toolbox container.
set -euo pipefail
cd "$(dirname "$0")"

# LAYOUT selects where the Infinispan cross-site GossipRouters run:
#   external    (default) routers in compose, outside both clusters. The
#               sites share NO network path at all.
#   in-cluster  "layout A": one router per site, inside the cluster, exposed
#               to the peer through an SNI passthrough route on 443 (Traefik
#               here, an OpenShift Route in production). Only 443 crosses
#               between the sites (the `wan` container).
#   operator    the same shape as layout A, but Infinispan (with its
#               GossipRouter) and Keycloak are managed by the upstream
#               Infinispan and Keycloak Operators instead of Helm charts.
# Set it in .env or the environment. Switching: ./lab.sh up && ./lab.sh deploy
[[ -f .env ]] && { set -a; source .env; set +a; }
export LAYOUT=${LAYOUT:-external}
case "$LAYOUT" in external|in-cluster|operator) ;; *) echo "LAYOUT must be external, in-cluster or operator" >&2; exit 1 ;; esac
export COMPOSE_PROFILES=$LAYOUT

COMPOSE=(podman compose)
tb() { "${COMPOSE[@]}" exec -T -e LAYOUT="$LAYOUT" toolbox "$@"; }

usage() {
  cat <<USAGE
Usage: [LAYOUT=external|in-cluster|operator] ./lab.sh <command>

  up        Start postgres, gossip routers, HAProxy, toolbox and both k3s sites
  deploy    Install Infinispan, then Keycloak, into site-a and site-b
            (Helm charts; LAYOUT=operator: OLM + the Infinispan and Keycloak Operators)
  verify    Check isolation, the cross-site view, and logins through the LB
  status    Show the pods in both sites and the HAProxy backend state
  failover  Stop site-a, prove logins still work, then start site-a again
  down      Stop and remove the containers (volumes stay)
  destroy   down, then delete all volumes and kubeconfigs
USAGE
}

wait_kubeconfig() {
  local site=$1
  echo "==> waiting for the ${site} API server to write its kubeconfig"
  for _ in $(seq 1 90); do
    [[ -s .kube/${site}/kubeconfig.yaml ]] && return 0
    sleep 2
  done
  echo "timeout waiting for .kube/${site}/kubeconfig.yaml" >&2
  exit 1
}

cmd=${1:-}
case "$cmd" in
  up)
    echo "==> layout: $LAYOUT"
    mkdir -p .kube/site-a .kube/site-b
    # Certificates: Hot Rod TLS in every layout, cross-site TLS in the others.
    scripts/gen-xsite-certs.sh
    if [[ "$LAYOUT" != external ]]; then
      COMPOSE_PROFILES=external "${COMPOSE[@]}" rm -sf gossip-router-1 gossip-router-2 2>/dev/null || true
    else
      COMPOSE_PROFILES=in-cluster,operator "${COMPOSE[@]}" rm -sf wan 2>/dev/null || true
    fi
    "${COMPOSE[@]}" up -d
    wait_kubeconfig site-a
    wait_kubeconfig site-b
    tb scripts/kubeconfig.sh
    ;;
  deploy)   tb scripts/deploy.sh "${@:2}" ;;
  verify)   tb scripts/verify-isolation.sh; tb scripts/verify.sh ;;
  status)   tb scripts/status.sh ;;
  failover) scripts/failover.sh ;;
  down)     COMPOSE_PROFILES=external,in-cluster,operator "${COMPOSE[@]}" down ;;
  destroy)  COMPOSE_PROFILES=external,in-cluster,operator "${COMPOSE[@]}" down -v; rm -rf .kube .certs ;;
  *)
    usage
    [[ -z "$cmd" || "$cmd" == "-h" || "$cmd" == "help" ]] || exit 1
    ;;
esac
