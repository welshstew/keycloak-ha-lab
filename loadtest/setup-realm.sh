#!/usr/bin/env bash
# Runs in the toolbox. Creates (idempotently) what loadtest/login.js needs,
# through the load balancer and the admin REST API:
#   realm   loadtest
#   client  loadtest-app   public, standard flow, PKCE S256, redirect /callback
#   users   user001..userNNN, password $LOADTEST_PASSWORD, profile complete
#           (Keycloak 26 asks for missing first/last name and email on login)
# Usage: setup-realm.sh [users]   (default 100)
set -euo pipefail
N=${1:-100}
PASS=${LOADTEST_PASSWORD:-loadtest-pass}
LB="localhost:${LAB_HOST_PORT:-18080}"
C=(curl -s -m 30 --connect-to "$LB:10.10.1.5:8080")
BASE="http://$LB"

token() {
  "${C[@]}" -d grant_type=password -d client_id=admin-cli \
    --data-urlencode "username=${KC_ADMIN_USERNAME}" --data-urlencode "password=${KC_ADMIN_PASSWORD}" \
    "$BASE/realms/master/protocol/openid-connect/token" | jq -r .access_token
}
T=$(token)
[[ -n "$T" && "$T" != null ]] || { echo "setup-realm: no admin token" >&2; exit 1; }
api() { local m=$1 p=$2; shift 2; "${C[@]}" -o /dev/null -w '%{http_code}' -X "$m" -H "Authorization: Bearer $T" -H 'Content-Type: application/json' "$BASE/admin/realms$p" "$@"; }

code=$(api GET /loadtest)
if [[ "$code" != 200 ]]; then
  api POST "" -d '{"realm":"loadtest","enabled":true}' >/dev/null
  echo "  realm loadtest created"
fi
if [[ -z "$("${C[@]}" -H "Authorization: Bearer $T" "$BASE/admin/realms/loadtest/clients?clientId=loadtest-app" | jq -r '.[0].id // empty')" ]]; then
  api POST /loadtest/clients -d "{
    \"clientId\":\"loadtest-app\",\"publicClient\":true,\"standardFlowEnabled\":true,
    \"directAccessGrantsEnabled\":false,\"redirectUris\":[\"http://$LB/callback\"],
    \"attributes\":{\"pkce.code.challenge.method\":\"S256\"}}" >/dev/null
  echo "  client loadtest-app created"
fi
made=0
for i in $(seq 1 "$N"); do
  u=$(printf 'user%03d' "$i")
  (( i % 50 == 0 )) && T=$(token)   # admin tokens expire after 60 s
  c=$(api POST /loadtest/users -d "{\"username\":\"$u\",\"enabled\":true,\"emailVerified\":true,
    \"email\":\"$u@loadtest.invalid\",\"firstName\":\"Load\",\"lastName\":\"$u\",
    \"credentials\":[{\"type\":\"password\",\"value\":\"$PASS\",\"temporary\":false}]}")
  [[ "$c" == 201 ]] && made=$((made+1))
done
echo "  users: $made created, $N expected (user001..$(printf 'user%03d' "$N"))"
