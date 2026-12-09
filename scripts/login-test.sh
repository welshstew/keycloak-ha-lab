#!/usr/bin/env bash
# Runs in the toolbox. Does N browser-style logins (authorization code + PKCE)
# through the external load balancer, with no stickiness. A login has 3 steps:
#   1. GET  /auth             -> login form; auth session created on site X
#   2. POST credentials       -> needs that auth session; may hit site Y
#   3. POST /token (the code) -> needs the code / client session; may hit site Z
# Round robin spreads the steps across sites. A login passes only if the
# authenticationSessions / actionTokens / work caches replicate across sites.
#
# Usage: login-test.sh [iterations]   (exit 0 only if every login succeeds)
set -uo pipefail
N=${1:-10}
LB_IP=10.10.1.5
BASE="http://localhost:${LAB_HOST_PORT:-18080}"
# The browser-facing hostname is localhost:<port> (KC_HOSTNAME). From the
# toolbox, send those requests to HAProxy's address instead.
CURL=(curl -s --connect-to "localhost:${LAB_HOST_PORT:-18080}:${LB_IP}:8080" -m 15)
REDIRECT="${BASE}/realms/master/account/"

pass=0; cross=0
for i in $(seq 1 "$N"); do
  jar=$(mktemp); hdr=$(mktemp)
  verifier=$(head -c 48 /dev/urandom | base64 | tr -d '=+/\n' | cut -c1-64)
  challenge=$(printf '%s' "$verifier" | python3 -c 'import sys,hashlib,base64;print(base64.urlsafe_b64encode(hashlib.sha256(sys.stdin.read().encode()).digest()).decode().rstrip("="))')
  enc_redirect=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$REDIRECT")

  # 1. login page
  page=$("${CURL[@]}" -c "$jar" -b "$jar" -D "$hdr" \
    "${BASE}/realms/master/protocol/openid-connect/auth?client_id=account-console&response_type=code&scope=openid&redirect_uri=${enc_redirect}&state=s$i&code_challenge=${challenge}&code_challenge_method=S256")
  s1=$(grep -i '^x-served-by:' "$hdr" | tr -d '\r' | awk '{print $2}')
  action=$(printf '%s' "$page" | grep -o 'action="[^"]*login-actions/authenticate[^"]*"' | head -1 | sed -e 's/^action="//' -e 's/"$//' -e 's/&amp;/\&/g')
  if [[ -z "$action" ]]; then echo "  #$i ✘ no login form (served by ${s1:-?})"; rm -f "$jar" "$hdr"; continue; fi

  # 2. submit credentials
  "${CURL[@]}" -c "$jar" -b "$jar" -D "$hdr" -o /dev/null \
    --data-urlencode "username=${KC_ADMIN_USERNAME}" --data-urlencode "password=${KC_ADMIN_PASSWORD}" \
    "$action"
  s2=$(grep -i '^x-served-by:' "$hdr" | tr -d '\r' | awk '{print $2}')
  location=$(grep -i '^location:' "$hdr" | tr -d '\r' | awk '{print $2}')
  code=$(printf '%s' "$location" | sed -n 's/.*[?&]code=\([^&]*\).*/\1/p')
  if [[ -z "$code" ]]; then echo "  #$i ✘ no code after login (form: $s1, post: $s2)"; rm -f "$jar" "$hdr"; continue; fi

  # 3. exchange the code
  token=$("${CURL[@]}" -D "$hdr" \
    -d grant_type=authorization_code -d client_id=account-console \
    --data-urlencode "code=${code}" --data-urlencode "redirect_uri=${REDIRECT}" \
    --data-urlencode "code_verifier=${verifier}" \
    "${BASE}/realms/master/protocol/openid-connect/token")
  s3=$(grep -i '^x-served-by:' "$hdr" | tr -d '\r' | awk '{print $2}')
  rm -f "$jar" "$hdr"

  sites=$(printf '%s\n%s\n%s\n' "$s1" "$s2" "$s3" | cut -d- -f1-2 | sort -u | tr '\n' ' ')
  if printf '%s' "$token" | grep -q '"access_token"'; then
    pass=$((pass+1))
    [[ $(echo "$sites" | wc -w) -gt 1 ]] && { cross=$((cross+1)); tag="cross-site"; } || tag="single site"
    printf '  #%-2s ✔ form=%-13s login=%-13s token=%-13s (%s)\n' "$i" "$s1" "$s2" "$s3" "$tag"
  else
    printf '  #%-2s ✘ token exchange failed (form=%s login=%s token=%s): %s\n' "$i" "$s1" "$s2" "$s3" "$(printf '%s' "$token" | head -c 200)"
  fi
done

echo "  logins ok: ${pass}/${N}  (spanning both sites: ${cross})"
[[ $pass -eq $N ]]
