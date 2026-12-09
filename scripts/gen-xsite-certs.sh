#!/usr/bin/env bash
# Host-side. Creates a private CA plus PKCS12 keystores for cross-site TLS
# (layout A), using keytool from the Infinispan image. The host needs no JDK
# or openssl.
#
#   .certs/ca.crt                 CA certificate (PEM)
#   .certs/truststore.p12         CA only; used by routers and servers to verify peers
#   .certs/router-site-X.p12      GossipRouter identity for site X (server cert)
#   .certs/transport-site-X.p12   Infinispan transport identity for site X
#                                 (client cert to the routers + local cluster TLS)
#
# On OpenShift, use your own CA, cert-manager or the service-CA instead. The
# router certificate must cover the Route host, since the client connects to
# that name.
#
# Usage: scripts/gen-xsite-certs.sh   (idempotent; delete .certs/ to rotate)
set -euo pipefail
cd "$(dirname "$0")/.."

[[ -f .env ]] && set -a && source .env && set +a
PASS=${XSITE_TLS_PASSWORD:-changeit}
APPS_DOMAIN=${APPS_DOMAIN_SUFFIX:-lab}       # route host: xsite-router-keycloak.apps.<site>.<suffix>
NS=keycloak
IMAGE=${INFINISPAN_IMAGE:-quay.io/infinispan/server:16.0.16}

if [[ -f .certs/truststore.p12 ]]; then
  echo "==> .certs/ already exists (delete it to regenerate)"; exit 0
fi
mkdir -p .certs

podman run --rm -i --user 0 -v "$PWD/.certs:/certs:Z" -e PASS="$PASS" -e NS="$NS" -e APPS="$APPS_DOMAIN" \
  --entrypoint /bin/bash "$IMAGE" -s <<'EOS'
set -euo pipefail
KT=/usr/lib/jvm/default-java/bin/keytool
cd /certs

$KT -genkeypair -keystore ca.p12 -storetype PKCS12 -storepass "$PASS" -alias ca \
    -dname "CN=keycloak-xsite-lab-ca" -keyalg RSA -keysize 3072 -validity 3650 \
    -ext bc:c -ext KU=keyCertSign,cRLSign
$KT -exportcert -keystore ca.p12 -storepass "$PASS" -alias ca -rfc -file ca.crt
$KT -importcert -keystore truststore.p12 -storetype PKCS12 -storepass "$PASS" \
    -alias ca -file ca.crt -noprompt

issue() {   # issue <keystore-name> <alias> <CN> <SAN list>
  local ks=$1 alias=$2 cn=$3 san=$4
  $KT -genkeypair -keystore "$ks.p12" -storetype PKCS12 -storepass "$PASS" -alias "$alias" \
      -dname "CN=$cn" -keyalg RSA -keysize 2048 -validity 825
  $KT -certreq -keystore "$ks.p12" -storepass "$PASS" -alias "$alias" \
  | $KT -gencert -keystore ca.p12 -storepass "$PASS" -alias ca -rfc -validity 825 \
      -ext "SAN=$san" -ext KU=digitalSignature,keyEncipherment -ext EKU=serverAuth,clientAuth \
      > "$ks.crt"
  $KT -importcert -keystore "$ks.p12" -storepass "$PASS" -alias ca -file ca.crt -noprompt
  $KT -importcert -keystore "$ks.p12" -storepass "$PASS" -alias "$alias" -file "$ks.crt"
}

for s in site-a site-b; do
  issue "router-$s" router "xsite-router.$s" \
    "dns:xsite-router,dns:xsite-router.$NS.svc,dns:xsite-router.$NS.svc.cluster.local,dns:xsite-router-$NS.apps.$s.$APPS"
  issue "transport-$s" transport "infinispan.$s" \
    "dns:infinispan.$NS.svc.cluster.local,dns:*.infinispan-ping.$NS.svc.cluster.local"
done
chmod 644 /certs/*
EOS
ls -1 .certs
