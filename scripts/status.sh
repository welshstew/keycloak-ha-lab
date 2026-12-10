#!/usr/bin/env bash
# Runs in the toolbox.
set -euo pipefail
source /work/scripts/lib.sh
for s in "${SITES[@]}"; do
  log "$s"
  k "$s" -n "$NS" get pods -o wide 2>/dev/null || echo "  (unreachable)"
  echo "  x-site: $(ispn_rest "$s" /rest/v2/caches/work/x-site/backups 2>/dev/null || echo unavailable)"
done
log "HAProxy backends"
curl -s "http://10.10.1.5:8404/;csv" | awk -F, '$1=="keycloak-sites" && $2!="BACKEND" && $2!="FRONTEND" {printf "  %-14s %s\n", $2, $18}'
