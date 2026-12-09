# Running layout A on two OpenShift clusters

The target environment is **OpenShift**. The k3s lab is a local stand-in, and
layout A (`LAYOUT=in-cluster`) mirrors the OpenShift design as closely as
k3s allows. This document explains the design choices and what changes on
real OpenShift. **The step-by-step deployment, with values files and a
deploy script, is in [openshift/](../openshift/README.md).**

## Can the cross-site link use an OpenShift Route, or must it be a NodePort?

**A passthrough Route works, and it is the recommended option.** It is how
the Infinispan Operator does cross-site replication on OpenShift. The Keycloak
multi-site guide uses it too (`expose.type: Route`).

How it works:

1. Each cluster runs one GossipRouter pod, with TLS and **client
   certificates required** (`-tls_client_auth need`).
2. A `Route` with `tls.termination: passthrough` exposes it on the default
   ingress controller, port 443, for example
   `xsite-router-keycloak.apps.ocp-a.example.com`.
3. The OpenShift router (HAProxy) reads the **SNI** from the TLS ClientHello
   to pick the backend. It forwards the encrypted stream to the GossipRouter
   pod without terminating TLS.
4. Infinispan site masters connect to **both** routers. In each site:
   `-Djgroups.tunnel.hosts=xsite-router.keycloak.svc.cluster.local[7900],xsite-router-keycloak.apps.<peer cluster>[443]`.
   The local router is reached through its Service, and the peer's through
   the peer's Route.
5. The `transport` security realm on the cache container makes JGroups use
   TLS for the TUNNEL connections (and for the local cluster), with the
   transport certificate as the client certificate.

Why it works. Both points are confirmed:

- **The TUNNEL client sends SNI.** JGroups connects by host name, so the JDK
  puts that name in the ClientHello. This was tested with an HAProxy doing SNI
  passthrough routing, which is what the OpenShift router does. The proxy had
  no default backend, so it only forwarded connections whose SNI matched. The
  cross-site view formed, and data replicated.
- **The Operator uses exactly this.** In
  `pkg/reconcile/pipeline/infinispan/handler/configure/xsite.go`, when the
  remote site has a Route, the Operator adds `<route host>[443]` to the
  tunnel hosts. `provision/gossiprouter.go` starts the router with `-tls_*`
  options and `-tls_client_auth need`.

Two requirements follow from passthrough:

| Requirement | Why |
|---|---|
| **TLS from client to router** | A Route can only carry HTTP, HTTPS, or TLS with SNI. Plain TCP cannot be routed. So TLS is mandatory, which you want anyway, because the bridge carries session data. |
| **The router certificate covers the Route host** | The client connects to that name. `scripts/gen-xsite-certs.sh` puts the in-cluster Service names and the route host in the SANs. |

### The options compared

| Exposure | Works? | Needs | Notes |
|---|---|---|---|
| **Route, passthrough** (recommended) | ✅ | 443 from the peer cluster's egress to this cluster's ingress VIP; DNS for `*.apps` | No extra ports and no node exposure. Uses the existing ingress HA. Mandatory TLS + SNI. |
| `LoadBalancer` Service | ✅ | A cloud LB or MetalLB; a firewall rule for the port | Stable address. Restrict it with `loadBalancerSourceRanges`. TLS strongly recommended (not mandatory). |
| `NodePort` | ✅, with caveats | Peer reaches node IPs on 30000–32767 | There is no single stable address. Listing several node IPs makes TUNNEL treat them as different routers, so a member registers twice with the same one. Use one address (an external LB or VIP), or lose cross-site when that node is down. |
| Service `externalIPs` | ✅, with caveats | Cluster admin must allow it (`network.config.openshift.io/cluster` → `spec.externalIP.policy`), plus routing of the IP to a node | Rarely worth it on OpenShift. |

## Mapping the lab to OpenShift

| Lab (k3s, podman) | OpenShift |
|---|---|
| k3s cluster per site | OpenShift cluster per site |
| Traefik `IngressRouteTCP`, `HostSNI(...)`, `tls.passthrough` | `Route`, `tls.termination: passthrough` (chart: `expose.type: Route`) |
| `wan` container (forwards only 443 to the peer's ingress) | Network path or firewall rule: peer cluster egress → this cluster's ingress VIP, TCP 443 |
| Network alias `xsite-router-keycloak.apps.site-b.lab` | DNS: `*.apps.<cluster domain>` wildcard |
| `.certs/` private CA (keytool) | cert-manager, or your PKI. **Both clusters must trust the same CA.** The OpenShift service CA is per cluster, so it cannot be used for the cross-site certificates. |
| Keycloak NodePort + HAProxy | A Route per cluster with the **same global host name** (`keycloak.example.com`), plus a global load balancer (GSLB / F5 / Route 53 health checks) in front of both clusters' ingress |
| PostgreSQL container | An HA database reachable from both clusters (for example synchronous replication across zones) |

## Values to change on OpenShift

### GossipRouter (`charts/xsite-gossip-router`)

```yaml
expose:
  type: Route
  host: xsite-router-keycloak.apps.ocp-a.example.com   # this cluster's route host
  routeAnnotations:
    haproxy.router.openshift.io/timeout-tunnel: 24h    # default in the chart
```

The chart sets no `runAsUser` or `fsGroup`, so it runs under the default
`restricted-v2` SCC with a random UID. The Infinispan image supports that.

### Infinispan (official chart)

Keep `values/layout-in-cluster/infinispan.yaml`. Per site:

```yaml
deploy:
  container:
    extraJvmOpts: "-Djgroups.tunnel.hosts=xsite-router.keycloak.svc.cluster.local[7900],xsite-router-keycloak.apps.ocp-b.example.com[443]"
```

The chart is in the OpenShift Helm catalog and runs under `restricted-v2`.
Keep `deploy.expose.type: ""`, because Keycloak is the only client and it is
in the same namespace.

### Keycloak (keycloakx)

| Setting | Why |
|---|---|
| `podSecurityContext.fsGroup: null` and `securityContext.runAsUser: null` (keep `runAsNonRoot: true`) | The chart defaults to `runAsUser: 1000` / `fsGroup: 1000`, which `restricted-v2` rejects because the UID is outside the namespace's range. Helm merges maps, so `{}` would keep the defaults: `null` deletes the keys. |
| `service.type: ClusterIP`, drop the `-management` NodePort Service | The Route replaces the NodePorts. |
| A Route for `keycloak.example.com` in both clusters | The keycloakx chart's own Route (`route.enabled`) cannot carry a certificate, and the global host name is not covered by the `*.apps` default certificate. `openshift/values/keycloak.yaml` defines the Route in `extraManifests`, with an optional certificate. |
| `KC_HOSTNAME=https://keycloak.example.com` | The public URL is the global LB. |
| Health for the global LB | Expose `/health/ready` (management port 9000) through a separate Route, or have the GSLB check a page that only succeeds when the site is healthy. |

### NetworkPolicy and egress

- If the namespace has a default-deny policy, allow ingress to the router
  pod from the ingress controller. Passthrough traffic comes from the router
  pods:
  ```yaml
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              policy-group.network.openshift.io/ingress: ""
  ```
- Allow egress from the Infinispan pods to the peer's ingress VIP on 443,
  and from Keycloak to the database. With an EgressFirewall, or behind a
  corporate firewall that only allows known sources, use an `EgressIP` for
  the namespace so the peer can allow-list one address.

## With the operators instead of Helm (Data Grid + RHBK Operators)

`LAYOUT=operator` in the lab runs the upstream Infinispan and Keycloak
Operators with the same shape as layout A (see ARCHITECTURE.md). On
OpenShift, the Red Hat builds use the same APIs. The changes from the lab's
`manifests/layout-operator/`:

| Lab (`LAYOUT=operator`) | OpenShift |
|---|---|
| OLM installed from its GitHub release; Subscription to `operatorhubio-catalog` | OLM is built in. Subscribe to **Data Grid** and **Red Hat build of Keycloak** from `redhat-operators` (or the community `infinispan` / `keycloak-operator` packages from `community-operators`) |
| `Infinispan`: `sites.local.expose.type: ClusterIP` + a hand-made Traefik `IngressRouteTCP` | `expose.type: Route`: **the operator creates the passthrough Route itself**. Set `routeHostName` if you want a fixed host. |
| `locations[].url: infinispan+xsite://<peer route host>:443` | The same (no access to the peer's API server needed). Alternative: `openshift://api.<peer>:6443` + a service-account token Secret, so the operator finds the peer's Route by itself, but each cluster then needs the other's API server. |
| `endpointEncryption: {type: Secret}` (Hot Rod TLS) + Keycloak `truststores` | `endpointEncryption: {type: Service, certServiceName: service.beta.openshift.io}`. Keycloak trusts the service CA by itself, so drop `truststores` (see "Hot Rod TLS with the service CA") |
| `encryption` from the `xsite-tls` Secret (keytool CA) | The same fields. The certificates still come from a CA that both clusters trust. |
| `Cache` `v2alpha1` (operator 2.5.x) | Use the version your Data Grid Operator serves (`oc get crd caches.infinispan.org -o yaml`): the Keycloak guide uses `v2beta1`. |
| `Keycloak`: `http.httpEnabled: false` + `http.tlsSecret: keycloak-tls`, `ingress.enabled: false`, `networkPolicy.enabled: false`, NodePort Service for HAProxy | `http.tlsSecret` from the service CA (`http.annotations: {service.beta.openshift.io/serving-cert-secret-name: keycloak-tls}` in the `Keycloak` resource: the operator puts it on its Service), `ingress.enabled: true` or your own Route for the global host name, and keep the operator's NetworkPolicy on. |
| `image: quay.io/keycloak/keycloak:26.8.2` | The RHBK image the operator defaults to (leave `image` unset). |

**No embedded-cluster settings needed.** With `features.enabled:
[multi-site]`, Keycloak 26.8 turns JGroups off: its embedded caches are
local. So the operator's default cache stack (`jdbc-ping` on the shared
database) does not make the two sites' pods try to cluster. The Keycloak
multi-site guide's `Keycloak` example sets no cache stack either.

## Hot Rod TLS with the service CA

Keycloak and its Infinispan are in the same cluster, so Hot Rod does not
need the CA both sites share. OpenShift's **service CA** can issue the
Infinispan endpoint certificate:

- **Keycloak needs nothing.** With `truststore-kubernetes-enabled` (default
  `true`), Keycloak 26.8 adds
  `/var/run/secrets/kubernetes.io/serviceaccount/service-ca.crt` to its trust
  store by itself. Only `cache-remote-tls-enabled: true` stays (also the
  default).
- **With the Data Grid / Infinispan Operator this is the default**: when
  the cluster has the service CA and `endpointEncryption` sets no source, the
  operator uses `type: Service` with `certServiceName:
  service.beta.openshift.io` and the Secret `<name>-cert-secret` (operator
  source, `ApplyEndpointEncryptionSettings`). OpenShift issues and rotates
  the certificate. The Keycloak multi-site guide relies on this: its
  `Infinispan` example sets no `endpointEncryption`, and it notes that
  Keycloak's trust store already holds `service-ca.crt`. So on OpenShift,
  **remove** the lab's `endpointEncryption` block. Do not set `type: None`,
  which turns TLS off.
- **With the Helm chart**: the service CA writes `tls.crt` and `tls.key` as
  separate files. The chart's TLS setting wants a keystore, so this repo
  uses `hotrod-<site>.p12` from its own CA instead (`openshift/deploy.sh`
  creates the Secrets). If you prefer the service CA with the chart, annotate
  the Service (`service.beta.openshift.io/serving-cert-secret-name`), and
  build a keystore from the two files, for example with an init container.

Whichever CA you use, the certificate must name the Service Keycloak
connects to (`cache-remote-host`, here
`infinispan.keycloak.svc.cluster.local`). The Hot Rod client checks that
name for every connection, including those to pod IPs, so no pod names are
needed.

## An alternative to consider: Keycloak multi-cluster v2 (no external Infinispan)

Keycloak 26.8 documents a second multi-site architecture,
["Multi-cluster deployments (v2)"](https://www.keycloak.org/high-availability/multi-cluster-v2/introduction).
It **drops the external Infinispan entirely**. Sessions live in the
database, and each site's Keycloak keeps local caches, invalidated across
sites through the database (an outbox table polled every 100 ms, with the
`stateless` feature). What it removes: the Infinispan clusters, the
GossipRouters, the cross-site TLS, and the bring-online / push-state
procedures. What it requires:

- a database with **synchronous replication** and a commit latency under
  10 ms (5 ms suggested) from every site: in practice, one region;
- synchronized clocks across all nodes (skew under 10 s);
- a global load balancer that checks `/lb-check` on each site.

Tested upstream on two ROSA clusters in one AWS region with Aurora
PostgreSQL. If your two OpenShift clusters are in one region and the
database meets these numbers, v2 is much simpler than everything in this
repo. If the sites are far apart, or the database cannot replicate
synchronously, the v1 design (this repo) is the one that fits.

## Operational notes

- **Router reloads.** The OpenShift router reloads HAProxy when routes
  change. Old HAProxy processes keep their established connections, and the
  default config does not cut them off. If a connection does drop, TUNNEL
  reconnects by itself, which is a short interruption of the bridge. With an
  aggressive `takeOffline` (the lab uses `minWait: 10000`), a long
  interruption can take the peer site offline, and you then need the
  bring-online + push-state procedure. In production, raise `minWait`, or
  disable automatic take-offline and let monitoring decide, as the Keycloak
  guide does.
- **Dead-peer detection.** When a whole cluster disappears, no FIN or RST
  reaches the surviving router through the WAN and ingress. The chart
  therefore runs the router with `-expiry 30000 -reaper_interval 5000
  -suspect true`. Connections that stop sending TUNNEL heartbeats (every
  10 s) are closed, and the other members are told at once. The Operator does
  the same.
- **Supportability.** Red Hat supports and tests this setup with the
  **Red Hat build of Keycloak Operator** and the **Data Grid Operator** (both
  in OperatorHub). The Data Grid Operator creates the routers, Routes and TLS
  wiring above from an `Infinispan` CR, and finds the peer either through a
  remote-cluster service account token or a static
  `infinispan+xsite://<route host>:443` URL. The Helm approach in this repo
  produces the same runtime topology with plain charts. Use it when the
  Operators are not an option, and accept that you own the configuration.
