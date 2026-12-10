# Deploying to two OpenShift clusters

This folder deploys the same design as the k3s lab's **layout A** to two
OpenShift clusters (one per site). It uses the same Helm charts, the same
shared values, and an OpenShift overlay on top:

```
openshift/
  README.md                  this guide
  openshift.env.example      contexts, route hosts, credentials  → copy to openshift.env (gitignored)
  deploy.sh                  runs steps 3–5 below: deploy | status | render
  values/
    gossip-router.yaml       router exposed as a passthrough Route
    infinispan.yaml          cross-site TLS (password read from the Secret)
    keycloak.yaml            restricted-v2 SCC, ClusterIP, global + health Routes
    site-a/, site-b/         host names per site  ← edit these
  manifests/
    networkpolicy.yaml       optional namespace lockdown
```

For *why* it is built this way (Route vs NodePort, the SNI requirement, the
Operator alternative), see [docs/OPENSHIFT.md](../docs/OPENSHIFT.md) and
[docs/ARCHITECTURE.md](../docs/ARCHITECTURE.md#layout-a-gossiprouters-inside-the-clusters-layoutin-cluster).

> **Status.** The charts, values and cross-site mechanism are tested in the
> k3s lab (layout A), including this folder's Infinispan overlay. The
> OpenShift-only parts are rendered and checked but have not been run on a
> real OpenShift cluster: the `Route` objects, the `restricted-v2` SCC
> admission, and the NetworkPolicies. Try it in a non-production pair of
> clusters first.

## What gets deployed

```
                         users
                           │  https://keycloak.example.com
                 ┌─────────┴─────────┐   global load balancer (DNS or L7),
                 ▼                   ▼   health check: /health/ready per site
 ┌─ OpenShift A (site-a) ───────┐   ┌─ OpenShift B (site-b) ───────┐
 │ Route keycloak (reencrypt)   │   │ Route keycloak (reencrypt)   │
 │ Route keycloak-health        │   │ Route keycloak-health        │
 │   Keycloak ×2  ──Hot Rod──┐  │   │  ┌──Hot Rod──  Keycloak ×2   │
 │                Infinispan ×2 │   │ Infinispan ×2                │
 │                    │ TLS     │   │     │ TLS                    │
 │   xsite-router ◄───┤         │   │     ├───► xsite-router       │
 │   (GossipRouter)   │         │   │     │     (GossipRouter)     │
 │   Route xsite-router         │   │     │     Route xsite-router │
 │   (passthrough, 443) ◄───────┼───┼─────┘     (passthrough, 443) │
 │                    └─────────┼───┼────────────────►             │
 └──────────────┬───────────────┘   └──────────────┬───────────────┘
                └──────────► PostgreSQL ◄──────────┘   (shared, HA)
```

Per cluster, in namespace `keycloak`:

| Release | Chart | What |
|---|---|---|
| `xsite-router` | `charts/xsite-gossip-router` (this repo) | 1 GossipRouter pod, TLS with client certificates required; `Route` (passthrough) on the apps domain |
| `infinispan` | official Infinispan chart 0.9.0 | 2 servers, RELAY2 to the peer site through **both** routers, TLS transport |
| `keycloak` | codecentric/keycloakx 7.4.0 | 2 pods, multi-site feature, remote caches in the local Infinispan; Routes `keycloak` (global host) and `keycloak-health` |

Between the sites, the only traffic is **TCP 443 from each cluster to the
other's ingress** (cross-site cache replication). Both sites also reach the
database.

## 1. Prerequisites

**Clusters**
- Two OpenShift 4.x clusters, with the default ingress controller (HAProxy
  router). Any recent version works; nothing here needs a feature gate.
- On each cluster: rights to create a namespace (or an existing `keycloak`
  project you are admin of). No cluster-admin needed: everything runs under
  the default `restricted-v2` SCC.
- Images reachable from the clusters: `quay.io/infinispan/server:16.0.16`
  and `quay.io/keycloak/keycloak:26.8.2`. In a disconnected cluster, mirror
  them and set the image values.

**Network**

| From | To | Port | Why |
|---|---|---|---|
| Cluster A egress (nodes / EgressIP) | Cluster B ingress VIP (`*.apps.<B>`) | TCP 443 | site-a's Infinispan → site-b's router Route |
| Cluster B egress | Cluster A ingress VIP | TCP 443 | the reverse |
| Both clusters | PostgreSQL | TCP 5432 | shared Keycloak database |
| Global load balancer | Both ingress VIPs | TCP 443 | users, and health checks |

DNS: each cluster must resolve the **other** cluster's `*.apps` names
(usually it already does). If your firewall can only allow-list addresses,
give the `keycloak` namespace an `EgressIP` in each cluster, so the peer
sees one known source address.

**Database**: one PostgreSQL that both sites use and that survives the loss
of a site (for example synchronous replication across two zones, or a
managed multi-AZ database). Create the database and user first:
`CREATE DATABASE keycloak; CREATE USER keycloak PASSWORD '…'; GRANT ALL ON DATABASE keycloak TO keycloak;`
(PostgreSQL 15+: also `ALTER DATABASE keycloak OWNER TO keycloak;`).

**Workstation**: `oc` (or `kubectl`), `helm` 3.x, and podman or docker (only
for the certificate script). Log in to both clusters, so that you have a
kubeconfig context for each (`oc login …` twice, then
`oc config get-contexts`; rename them with `oc config rename-context` if you
like).

## 2. Configure

Pick the names first. With the default ingress and the namespace `keycloak`:

| Name | Example | Where it is set |
|---|---|---|
| site-a router Route | `xsite-router-keycloak.apps.ocp-a.example.com` | `values/site-a/gossip-router.yaml`, `values/site-b/infinispan.yaml`, `openshift.env` |
| site-b router Route | `xsite-router-keycloak.apps.ocp-b.example.com` | `values/site-b/gossip-router.yaml`, `values/site-a/infinispan.yaml`, `openshift.env` |
| Keycloak public host | `keycloak.example.com` | `values/site-{a,b}/keycloak.yaml` (`lab.hostname`, `openshift.route.host`) |
| Database host | `postgres.example.com` | `values/site-{a,b}/keycloak.yaml` (`database.hostname`) |

```sh
cp openshift/openshift.env.example openshift/openshift.env
$EDITOR openshift/openshift.env            # contexts, route hosts, passwords
$EDITOR openshift/values/site-a/*.yaml openshift/values/site-b/*.yaml
```

Each site's `infinispan.yaml` names the **other** site's router Route (and
its own router's Service). `deploy.sh` checks that the route hosts in the
values files match `openshift.env`.

The namespace `keycloak` is also in the tunnel hosts, the certificate SANs
and `lab.infinispanHost` (values/keycloak-common.yaml). To use another
namespace, change it in all of these and in `NS=` in `deploy.sh`.

## 3. Certificates

The cross-site link needs TLS (a passthrough Route routes on the TLS SNI),
and the routers require a client certificate. **Both clusters must trust the
same CA.** The OpenShift service CA is per cluster, so it cannot be used.

Each cluster gets a Secret `xsite-tls`:

| Key | Content |
|---|---|
| `router.p12` | PKCS12, alias `router`: this site's router certificate. SANs: `xsite-router`, `xsite-router.keycloak.svc`, `xsite-router.keycloak.svc.cluster.local`, **and this site's router Route host**. EKU serverAuth |
| `transport.p12` | PKCS12, alias `transport`: this site's Infinispan certificate, used for the local cluster and as the client certificate to both routers. EKU serverAuth + clientAuth |
| `truststore.p12` | PKCS12: the shared CA |
| `password` | the password of all three stores |

**Option A: the script (private CA).** `deploy.sh` runs it when `CERTS_DIR`
does not exist yet. You can also run it yourself:

```sh
set -a; source openshift/openshift.env; set +a
scripts/gen-xsite-certs.sh                 # writes $CERTS_DIR (openshift/.certs, gitignored)
```

Keep `$CERTS_DIR` somewhere safe (a vault). It holds the CA key, and you need
it to renew. Certificates are valid for 825 days.

**Option B: your PKI or cert-manager.** Issue the same certificates from a CA
that both clusters trust, convert them to PKCS12 with the aliases above
(`openssl pkcs12 -export -name router …`), and put them in `$CERTS_DIR` with
the file names `deploy.sh` expects (`router-site-a.p12`, `transport-site-a.p12`,
…, `truststore.p12`). With cert-manager, use one CA `ClusterIssuer` with
the **same CA key pair in both clusters**, and `keystores.pkcs12` on the
`Certificate`. Then either build the `xsite-tls` Secret from its output, or
point the charts at cert-manager's Secret and key names
(`tls.secretName/keystoreKey/keystoreAlias` in the router chart, the paths
and alias in `values/infinispan.yaml`). Check the alias with
`keytool -list -keystore keystore.p12`.

## 4. Deploy

```sh
openshift/deploy.sh render     # optional: writes openshift/rendered/*.yaml for review, no cluster changes
openshift/deploy.sh            # deploys to both clusters
```

What it does, in order (the same commands work by hand: run them with
`--context`/`--kube-context` for each site):

**4a. Namespace and Secrets** (both sites)

```sh
oc --context ocp-a create namespace keycloak
oc --context ocp-a -n keycloak create secret generic infinispan-identities \
  --from-literal=username=monitor --from-literal=password='<ispn-pass>-monitor' \
  --from-literal=identities-batch='user create keycloak -p <ispn-pass> -g admin
user create monitor -p <ispn-pass>-monitor --users-file metrics-users.properties --groups-file metrics-groups.properties'
oc --context ocp-a -n keycloak create secret generic keycloak-db --from-literal=password='<db-pass>'
oc --context ocp-a -n keycloak create secret generic keycloak-secrets \
  --from-literal=admin-username=admin --from-literal=admin-password='<admin-pass>' \
  --from-literal=ispn-username=keycloak --from-literal=ispn-password='<ispn-pass>'
oc --context ocp-a -n keycloak create secret generic xsite-tls \
  --from-file=router.p12=openshift/.certs/router-site-a.p12 \
  --from-file=transport.p12=openshift/.certs/transport-site-a.p12 \
  --from-file=truststore.p12=openshift/.certs/truststore.p12 \
  --from-literal=password='<xsite-tls-pass>'
# optional: oc --context ocp-a -n keycloak apply -f openshift/manifests/networkpolicy.yaml
```

**4b. GossipRouter** (both sites)

```sh
helm --kube-context ocp-a upgrade --install xsite-router charts/xsite-gossip-router -n keycloak \
  -f openshift/values/gossip-router.yaml -f openshift/values/site-a/gossip-router.yaml
oc --context ocp-a -n keycloak get route xsite-router     # HOST = the site-a route host, TERMINATION = passthrough
```

**4c. Infinispan** (both sites, then wait for the cross-site view)

```sh
CHART=https://github.com/infinispan/infinispan-helm-charts/archive/refs/tags/0.9.0.tar.gz
helm --kube-context ocp-a upgrade --install infinispan $CHART -n keycloak \
  -f values/infinispan-common.yaml -f values/site-a/infinispan.yaml \
  -f openshift/values/infinispan.yaml -f openshift/values/site-a/infinispan.yaml
```

The cross-site view forms once both sites are up. `deploy.sh` waits for
`{"site-b":{"status":"online"}}` in site-a, and the reverse in site-b.

**4d. Keycloak** (site-a first, so that one instance creates the schema)

```sh
helm repo add codecentric https://codecentric.github.io/helm-charts
helm --kube-context ocp-a upgrade --install keycloak codecentric/keycloakx --version 7.4.0 -n keycloak \
  -f values/keycloak-common.yaml -f values/site-a/keycloak.yaml \
  -f openshift/values/keycloak.yaml -f openshift/values/site-a/keycloak.yaml \
  --set database.username=keycloak
  # + --set-file openshift.route.tls.certificate=keycloak.crt --set-file openshift.route.tls.key=keycloak.key
oc --context ocp-a -n keycloak rollout status statefulset/keycloak
# then site-b
```

If you upgrade Infinispan in a way that replaces the whole cluster at once
(for example changing TLS settings), restart Keycloak afterwards
(`oc rollout restart statefulset/keycloak`). Keycloak registers its schema in
Infinispan only when it starts. `deploy.sh` does this by itself.

## 5. Verify

```sh
openshift/deploy.sh status
```

| Check | Command | Expect |
|---|---|---|
| Router TLS | `oc -n keycloak logs deploy/xsite-router \| head` | `GossipRouter started … listening on 0.0.0.0:7900 (TLSv1.3…)` |
| Both sites registered at each router | same log | `added … to group xsite` with the site-a **and** site-b site masters |
| Infinispan TLS | `oc -n keycloak logs infinispan-0 \| grep ISPN080060` | `SSL Transport using realm 'transport'` |
| Cross-site | `deploy.sh status` | every cache: `{"<peer>":{"status":"online"}}` in both sites |
| Peer route reachable | `oc -n keycloak exec infinispan-0 -- curl -skv https://<peer router route host> 2>&1 \| grep -i 'SSL connection\|alert'` | a TLS handshake with the peer router (it then fails on the missing client certificate, as it should) |
| Keycloak per site | `curl -s https://keycloak-health-keycloak.apps.<cluster>/health/ready` | `{"status":"UP",…}` |
| Login | browser: `https://keycloak.example.com/admin` (once the global LB is in place) | admin console |

To test a login that spans both sites before the global LB exists, put the
global host in your `/etc/hosts` with one cluster's ingress IP, start the
login, then switch it to the other cluster's IP and finish it. It works
because the authentication session is replicated.

## 6. Global load balancer

Both clusters serve `keycloak.example.com` (the `keycloak` Route: TLS for
the public host, re-encrypted to Keycloak with a service-CA certificate).
Choose one:

- **DNS-based (GSLB, Route 53, F5 GTM, …)**: `keycloak.example.com` resolves
  to the ingress VIP of a healthy cluster. The `keycloak` Route then needs a
  certificate for that name: set `KEYCLOAK_ROUTE_CERT/KEY` in
  `openshift.env` (or `--set-file`), or give the ingress controller a default
  certificate that covers it.
- **L7 load balancer in front (F5 LTM, a cloud LB, …)**: it terminates TLS
  for `keycloak.example.com` and forwards to both clusters. It must send
  `Host: keycloak.example.com` (so the OpenShift router matches the Route)
  and present SNI for it, or you add a second Route per cluster with the
  name the LB uses. Keycloak builds its URLs from `KC_HOSTNAME`, so the
  internal name does not leak.

Health check per site: `GET https://keycloak-health-keycloak.apps.<cluster>/health/ready`,
expect 200. Stickiness is not required: any site can continue any login.

Also take a site out of the LB when its Infinispan cannot reach the peer for
longer than a short blip (alert on the cross-site status). The Keycloak
multi-site guide does this with an alert that triggers the failover.

## 7. Operations

**Site failover and recovery.** When a site goes away, the surviving site
keeps backing up to it until the backups fail (`takeOffline`, see below),
then carries on alone. When the lost site is back and its pods are ready:

```sh
# in the surviving site, for each direction that went offline
# (HTTPS: Hot Rod TLS covers port 11222, REST included)
oc -n keycloak exec infinispan-0 -- curl -s --cacert /etc/encrypt/endpoint/ca.crt --digest -u keycloak:<ispn-pass> -X POST \
  "https://infinispan.keycloak.svc.cluster.local:11222/rest/v2/container/x-site/backups/site-a?action=bring-online"
oc -n keycloak exec infinispan-0 -- curl -s --cacert /etc/encrypt/endpoint/ca.crt --digest -u keycloak:<ispn-pass> -X POST \
  "https://infinispan.keycloak.svc.cluster.local:11222/rest/v2/container/x-site/backups/site-a?action=start-push-state"
```

Then put the site back in the global LB. (The lab's `scripts/failover.sh`
runs this whole drill on k3s.)

**`takeOffline`.** The shared values take the peer offline after 3 failures
and 10 s (`values/site-*/infinispan.yaml`), which gave about 30 s of outage
in the lab. On OpenShift, route changes reload the ingress routers, and a
dropped TUNNEL connection reconnects by itself: a short break that 10 s may
turn into an offline site and a manual state push. For production, raise
`minWait` (for example 60000), or remove `takeOffline` and let your
alerting decide, as the Keycloak guide does.

**Certificate rotation.** Issue new keystores from the same CA, update the
`xsite-tls` Secret in both clusters, then restart the routers and roll
Infinispan (`oc rollout restart deployment/xsite-router statefulset/infinispan`),
one site at a time. To change the CA, first put the old and the new CA in
`truststore.p12` in both clusters, roll, then switch the keystores.

**Upgrades.** One site at a time: take it out of the global LB, upgrade,
check the cross-site status, put it back. Stay on Infinispan 16.0.x ≥ 16.0.15
for Keycloak 26.

## 8. Before production

The values are the lab's, with the OpenShift changes on top. Review these:

- **Sizing**: `values/*-common.yaml` has small requests and limits (Keycloak
  1 GiB, Infinispan 768 MiB). Size them for your load. Add pod anti-affinity
  so the two pods of each StatefulSet land on different nodes, and
  PodDisruptionBudgets.
- **Hot Rod TLS** is on (Keycloak → Infinispan, and so Infinispan's REST
  API): `deploy.sh` makes the Secrets `infinispan-endpoint-tls` (the site's
  `hotrod-<site>.p12`) and `infinispan-ca` from `$CERTS_DIR`. With your own
  PKI, issue a server certificate for `infinispan.keycloak.svc` and
  `infinispan.keycloak.svc.cluster.local`. Alternative with no certificate
  to manage: the **service CA** (docs/OPENSHIFT.md, "Hot Rod TLS with the
  service CA").
- **Route TLS to Keycloak** is `reencrypt`. The service CA issues Keycloak's
  certificate into `keycloak-tls` (an annotation on the `keycloak-http`
  Service), Keycloak serves HTTPS only (8443, management 9000), and the
  router trusts the service CA without a `destinationCACertificate`. With
  your own PKI instead: remove the annotation, create `keycloak-tls`
  (`kubernetes.io/tls`), and set `destinationCACertificate` on both Routes.
- **`takeOffline`**: see section 7.
- **Secrets**: `deploy.sh` creates them from `openshift.env`. In production,
  use your secret manager (External Secrets, Vault, sealed secrets) and keep
  only the Helm releases in GitOps.
- **Supported alternative: the operators.** Red Hat supports this topology
  through the **Red Hat build of Keycloak Operator** and the **Data Grid
  Operator**. The Data Grid Operator creates the same router, passthrough
  Route and TLS from an `Infinispan` resource. The lab's `LAYOUT=operator`
  runs the open-source upstreams of both operators with this shape, and
  `manifests/layout-operator/` is the starting point. For what changes on
  OpenShift (`expose.type: Route`, catalogs, TLS for Keycloak), see
  docs/OPENSHIFT.md, "With the operators instead of Helm".
- **What the lab has and has not tested** for this design: docs/FINDINGS.md
  ("Not tested yet" lists what still needs a real OpenShift pair).
- **Or no external Infinispan at all**: if both clusters are in one region
  with a synchronously replicated database, Keycloak's multi-cluster v2
  design is much simpler. See docs/OPENSHIFT.md, "An alternative to consider".

## Troubleshooting

| Symptom | Check |
|---|---|
| Pod rejected: `unable to validate against any security context constraint` | A fixed `runAsUser`/`fsGroup` is still set. `deploy.sh render`, then grep the output for them. |
| Route `xsite-router` not admitted | `oc describe route xsite-router`: host already taken in another namespace, or not allowed by the ingress controller's `routeAdmission` / namespace selector. |
| Cross-site stays `offline`/missing | Router log: does the peer's site master connect? If not: firewall (443 from this cluster's egress to the peer's ingress VIP), DNS of the peer's route host, NetworkPolicy (`allow-ingress-to-xsite-router`). |
| Router log: `certificate_unknown`, `bad_certificate`, handshake errors | The client's certificate is not from the CA in the router's `truststore.p12`, or the two clusters use different CAs. |
| Infinispan log: TLS handshake errors naming the peer's route host | Check that the peer's router certificate has its route host in the SANs (`keytool -list -v`), and regenerate with the right `XSITE_ROUTE_HOST_SITE_*` if not. |
| Logins fail with HTTP 500, `ISPN028022 … is not known` | Infinispan was replaced as a whole: restart Keycloak in that site. |
| More | [docs/TROUBLESHOOTING.md](../docs/TROUBLESHOOTING.md): the same components, in the k3s lab |
