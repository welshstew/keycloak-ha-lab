#!/usr/bin/env bash
# Host-side. Creates a private CA plus PKCS12 keystores for cross-site TLS
# (layout A, operators), for Hot Rod TLS between Keycloak and Infinispan, and
# for HTTPS between the load balancer and Keycloak (all layouts), using
# keytool and java from the Infinispan image. The host needs no JDK or
# openssl.
#
#   .certs/ca.crt                 CA certificate (PEM)
#   .certs/truststore.p12         CA only; used by routers and servers to verify peers
#   .certs/router-site-X.p12      GossipRouter identity for site X (server cert)
#   .certs/transport-site-X.p12   Infinispan transport identity for site X
#                                 (client cert to the routers + local cluster TLS)
#   .certs/hotrod-site-X.p12      Infinispan endpoint identity for site X (Hot Rod
#                                 and REST on 11222), alias "server". Keycloak
#                                 checks it against cache-remote-host, so it
#                                 covers the infinispan Service names.
#   .certs/keycloak-site-X.crt    Keycloak HTTPS identity for site X, PEM
#   .certs/keycloak-site-X.key    (certificate chain + PKCS#8 key: the
#                                 kubernetes.io/tls format that both the
#                                 keycloakx values and the Keycloak Operator
#                                 read). Names: keycloak.keycloak.svc (what
#                                 the load balancer checks) and the chart's
#                                 and operator's Service names.
#
# The router certificate must cover the route host, since the client
# connects to that name. On OpenShift, both clusters must trust the same CA,
# so the per-cluster service CA cannot be used: use this script, your PKI or
# cert-manager (see openshift/README.md).
#
# Usage: scripts/gen-xsite-certs.sh   (idempotent: creates only missing files;
#        delete the output dir to rotate everything)
#
# Environment (all optional; defaults are the k3s lab's):
#   CERTS_DIR                  output directory              (.certs)
#   XSITE_ROUTE_HOST_SITE_A    site-a router's route host    (xsite-router-keycloak.apps.site-a.lab)
#   XSITE_ROUTE_HOST_SITE_B    site-b router's route host    (xsite-router-keycloak.apps.site-b.lab)
#   XSITE_TLS_PASSWORD         keystore password             (changeit)
#   CONTAINER_ENGINE           podman or docker              (podman)
set -euo pipefail
cd "$(dirname "$0")/.."

# The lab's .env (if any) only applies to the lab's default output dir.
[[ -z "${CERTS_DIR:-}" && -f .env ]] && set -a && source .env && set +a
CERTS_DIR=${CERTS_DIR:-.certs}
PASS=${XSITE_TLS_PASSWORD:-changeit}
NS=keycloak
HOST_A=${XSITE_ROUTE_HOST_SITE_A:-xsite-router-$NS.apps.site-a.lab}
HOST_B=${XSITE_ROUTE_HOST_SITE_B:-xsite-router-$NS.apps.site-b.lab}
IMAGE=${INFINISPAN_IMAGE:-quay.io/infinispan/server:16.0.16}
ENGINE=${CONTAINER_ENGINE:-podman}

if [[ -f "$CERTS_DIR/keycloak-site-b.key" ]]; then
  echo "==> $CERTS_DIR/ is complete (delete it to regenerate)"; exit 0
fi
mkdir -p "$CERTS_DIR"
CERTS_ABS=$(cd "$CERTS_DIR" && pwd)

"$ENGINE" run --rm -i --user 0 -v "$CERTS_ABS:/certs:Z" -e PASS="$PASS" -e NS="$NS" \
  -e HOST_site_a="$HOST_A" -e HOST_site_b="$HOST_B" \
  --entrypoint /bin/bash "$IMAGE" -s <<'EOS'
set -euo pipefail
KT=/usr/lib/jvm/default-java/bin/keytool
cd /certs

# Only what is missing: an existing CA is kept, so certificates issued
# earlier stay valid.
if [[ ! -f ca.p12 ]]; then
  $KT -genkeypair -keystore ca.p12 -storetype PKCS12 -storepass "$PASS" -alias ca \
      -dname "CN=keycloak-xsite-lab-ca" -keyalg RSA -keysize 3072 -validity 3650 \
      -ext bc:c -ext KU=keyCertSign,cRLSign
  $KT -exportcert -keystore ca.p12 -storepass "$PASS" -alias ca -rfc -file ca.crt
  $KT -importcert -keystore truststore.p12 -storetype PKCS12 -storepass "$PASS" \
      -alias ca -file ca.crt -noprompt
fi

issue() {   # issue <keystore-name> <alias> <CN> <SAN list>
  local ks=$1 alias=$2 cn=$3 san=$4
  [[ -f "$ks.p12" ]] && return 0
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
  host_var="HOST_${s//-/_}"
  issue "router-$s" router "xsite-router.$s" \
    "dns:xsite-router,dns:xsite-router.$NS.svc,dns:xsite-router.$NS.svc.cluster.local,dns:infinispan-site,dns:infinispan-site.$NS.svc,dns:infinispan-site.$NS.svc.cluster.local,dns:${!host_var}"
  issue "transport-$s" transport "infinispan.$s" \
    "dns:infinispan.$NS.svc.cluster.local,dns:*.infinispan-ping.$NS.svc.cluster.local"
  issue "hotrod-$s" server "infinispan.$NS.svc" \
    "dns:infinispan,dns:infinispan.$NS,dns:infinispan.$NS.svc,dns:infinispan.$NS.svc.cluster.local"
  san=""
  for svc in keycloak keycloak-http keycloak-service; do
    san+="dns:$svc,dns:$svc.$NS,dns:$svc.$NS.svc,dns:$svc.$NS.svc.cluster.local,"
  done
  issue "keycloak-$s" server "keycloak.$NS.svc" "${san%,}"
done

# PEM for Keycloak (kubernetes.io/tls): keytool cannot write a private key,
# so a few lines of Java (the image has a JDK) export it.
cat > /tmp/P12ToPem.java <<'JAVA'
import java.io.*; import java.security.*; import java.security.cert.Certificate; import java.util.Base64;
public class P12ToPem {
  public static void main(String[] a) throws Exception {   // <p12> <password> <alias> <out.crt> <out.key>
    KeyStore ks = KeyStore.getInstance("PKCS12");
    try (InputStream in = new FileInputStream(a[0])) { ks.load(in, a[1].toCharArray()); }
    Base64.Encoder b64 = Base64.getMimeEncoder(64, "\n".getBytes());
    StringBuilder crt = new StringBuilder();
    for (Certificate c : ks.getCertificateChain(a[2]))
      crt.append("-----BEGIN CERTIFICATE-----\n").append(b64.encodeToString(c.getEncoded())).append("\n-----END CERTIFICATE-----\n");
    try (Writer w = new FileWriter(a[3])) { w.write(crt.toString()); }
    Key k = ks.getKey(a[2], a[1].toCharArray());
    try (Writer w = new FileWriter(a[4])) {
      w.write("-----BEGIN PRIVATE KEY-----\n" + b64.encodeToString(k.getEncoded()) + "\n-----END PRIVATE KEY-----\n");
    }
  }
}
JAVA
for s in site-a site-b; do
  [[ -f "keycloak-$s.key" ]] && continue
  /usr/lib/jvm/default-java/bin/java /tmp/P12ToPem.java "keycloak-$s.p12" "$PASS" server "keycloak-$s.crt" "keycloak-$s.key"
done
chmod 644 /certs/*
EOS
ls -1 "$CERTS_DIR"
