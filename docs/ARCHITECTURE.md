# Architecture and design decisions

## Goals

1. Keycloak is highly available across **two Kubernetes clusters (sites)**.
   Either site can be lost completely while users still log in.
2. The two clusters **cannot see each other**: no pod, node or API server in
   one site can open a connection to the other.
3. Keycloak uses an **external PostgreSQL** database.
4. **Infinispan spans both sites**, and Keycloak uses it for its caches.
5. An **external load balancer** spreads traffic across both sites.
6. The infrastructure runs on **podman compose**, and the components are
   deployed with **Helm charts**.

This is the topology of the official
[Keycloak multi-site guide](https://www.keycloak.org/high-availability/multi-cluster/concepts),
which supports exactly two sites. The difference: the guide uses the Infinispan
Operator, and this lab uses Helm charts plus GossipRouters, so that the
clusters never need to reach each other.

## Components

| Component | Where | What it does |
|---|---|---|
| k3s site-a / site-b | `compose.yaml`: server + agent per site | Two independent Kubernetes clusters. Each site has its own podman network and its own pod/service CIDRs (`10.42/10.43` and `10.52/10.53`). k3s's bundled Traefik and ServiceLB are enabled: Traefik listens on :443 of every node and plays the OpenShift router in layout A. |
| PostgreSQL 17 | compose | The single source of truth for realms, users, clients and (with persistent user sessions, the default in Keycloak 26) user sessions. Both sites use it. |
| GossipRouter ×2 (**external layout**) | compose (profile `external`), image `quay.io/infinispan/server`, class `org.jgroups.stack.GossipRouter` | Relays Infinispan cross-site (RELAY2 bridge) traffic between the sites. Two routers, so losing one does not cut the link. |
| GossipRouter ×1 per site (**layout A**) | k3s, `charts/xsite-gossip-router` | The same relay, inside each cluster, with TLS and client certificates required. Exposed to the peer site through an SNI passthrough route on 443. |
| `wan` (**layout A**) | compose (profile `in-cluster`), HAProxy in TCP mode | The only path between the sites: TCP 443 to the peer's ingress. Its network aliases play the DNS records of the route hosts. |
| HAProxy 3.2 | compose | External load balancer. Round robin across the four k3s nodes' Keycloak HTTPS NodePort (30443), with health checks on `/health/ready` via the management NodePort (30090, HTTPS). Re-encrypts: it checks Keycloak's certificate. |
| toolbox | compose, `alpine/k8s` | Has kubectl and helm, and can reach both API servers. It plays the operator's workstation. |
| Infinispan 16.0.16 ×2 per site | k3s, official chart | Remote cache store for Keycloak, with cross-site backup to the other site. |
| Keycloak 26.8.2 ×2 per site | k3s, keycloakx chart | Runs with `--features=multi-site` and `cache-remote-*` pointing at the site-local Infinispan. |

## Network isolation

Shown for the external layout. In layout A, the two `gossip-router`
containers are replaced by `wan` (`.30` on both networks), which forwards
only 443 to the peer's nodes. See "Layout A" below.

```
site-a-net 10.10.1.0/24  (isolate=true)        site-b-net 10.10.2.0/24  (isolate=true)
  k3s-site-a-server .100                         k3s-site-b-server .100
  k3s-site-a-agent  .101                         k3s-site-b-agent  .101
  postgres .10  ─────────── same container ─────────── postgres .10
  gossip-router-1 .21 ──────── same container ────────── gossip-router-1 .21
  gossip-router-2 .22 ──────── same container ────────── gossip-router-2 .22
  haproxy .5 ───────────────── same container ────────────────── haproxy .5
  toolbox .250 ─────────────── same container ────────────────── toolbox .250
```

- Each k3s node is attached to **one** network only.
- The shared services are attached to both networks. That is the "WAN"
  both sites can reach, in the same way two data centres can both reach a
  managed database or a cloud load balancer.
- Both networks are created with the netavark option `isolate=true`, so the
  podman host does not forward packets between them. A container with two
  interfaces does not route either.
- `./lab.sh verify` proves this from inside a pod in each site. External
  layout: postgres and both GossipRouters are reachable, and the other
  site's nodes, NodePorts and API server are not. Layout A: postgres and the
  peer's route host on 443 are reachable. The peer's nodes are not, not even
  on 443 directly, and neither are its NodePorts or API server.

## Cross-site Infinispan without cross-cluster connectivity

Infinispan cross-site replication uses JGroups **RELAY2**. In each site, one
or more nodes act as *site masters*. They join a second JGroups cluster, the
*bridge* (`xsite`), and forward updates for the backup site over it.

Usually the bridge needs the site masters of each site to reach each other
directly. The Infinispan Operator does this by exposing a GossipRouter per
site through a LoadBalancer, NodePort or Route, and the *other* cluster
connects into it. That requires cross-cluster connectivity, which this lab
must not have.

Instead, the bridge uses Infinispan's built-in **`tunnel` stack** (JGroups
`TUNNEL` + `PING`):

- Every bridge member opens an **outbound** TCP connection to each
  GossipRouter in `-Djgroups.tunnel.hosts`.
- The routers forward bridge messages between the members. No member needs
  to be reachable by any other member, so neither k3s cluster accepts a
  connection from outside.
- With two routers, losing either one does not break the link.

The relevant part of `values/infinispan-common.yaml`:

```yaml
jgroups:
  stacks:
    xsite-kubernetes:
      stack:
        extends: kubernetes        # local cluster: DNS_PING on <release>-ping
        relay.RELAY2:
          site: <site>             # set per site
          maxSiteMasters: "128"    # every node may relay (Keycloak guide value)
        remoteSites:
          defaultStack: tunnel     # bridge goes through the GossipRouters
          cluster: xsite
          remoteSite:
            name: <site>           # only the local site; peers are discovered
cacheContainer:
  transport:
    stack: xsite-kubernetes
```

> **YAML quirk.** The Infinispan YAML parser accepts only one `remoteSite`
> entry, written as a map. A list fails with `Unexpected element 'stacks'`,
> and a repeated key is not valid YAML for Helm. Listing only the local site
> is enough: the server discovers the other sites through the bridge. The
> image's `conf/infinispan-xsite.xml` example does the same.

### Keycloak caches in Infinispan

The four caches the
[Keycloak multi-site guide](https://www.keycloak.org/high-availability/multi-cluster/deploy-infinispan-kubernetes-crossdc)
requires are defined in the server configuration. They exist before
Keycloak starts:

| Cache | Indexed entity |
|---|---|
| `actionTokens` | none |
| `authenticationSessions` | `keycloak.RootAuthenticationSessionEntity` |
| `loginFailures` | `keycloak.LoginFailureEntity` |
| `work` | none |

They all share these settings (taken from the guide):

- `distributedCache`, `mode: SYNC`, `owners: 2`, `remoteTimeout: 5000`
- `encoding: application/x-protostream`
- `transaction: NON_DURABLE_XA`, `locking: PESSIMISTIC`, `acquireTimeout: 4000`
- `backups.<peer>`: `strategy: SYNC`, `timeout: 4500` (must be greater than
  the lock acquire timeout), `failurePolicy: FAIL`
- **Lab addition:** `takeOffline: afterFailures 3, minWait 10000`. The guide
  relies on an operator or alert to take a failed site offline. This setting
  lets Infinispan do it on its own, so `./lab.sh failover` recovers without
  manual steps.

With persistent user sessions (the default in Keycloak 26), user and client
sessions live in the database, not in these caches.

## Layout A: GossipRouters inside the clusters (`LAYOUT=in-cluster`)

The layout above keeps the sites fully separate: no packet goes between them.
That needs a third location for the routers. **Layout A** drops the third
location. It needs exactly one path between the sites, **TCP 443 to the
peer's ingress**, and that is the usual situation between two OpenShift
clusters.

```
 site-a (k3s / OpenShift)                                   site-b (k3s / OpenShift)
 ┌──────────────────────────────────┐                ┌──────────────────────────────────┐
 │ infinispan-0/1 ──┐               │                │               ┌── infinispan-0/1 │
 │   (TLS client)   │ ClusterIP     │                │     ClusterIP │   (TLS client)   │
 │                  ▼ :7900         │                │         :7900 ▼                  │
 │        xsite-router (GossipRouter│                │GossipRouter) xsite-router        │
 │        TLS, client cert required)│                │                 ▲                │
 │                  ▲               │   WAN: 443     │                 │                │
 │  ingress :443 ───┘ SNI pass-     │◄───only────────┼─ site-b masters │                │
 │  (Traefik / OpenShift router)    │                │  ingress :443 ──┘ SNI passthrough│
 │   ▲                              │────only───────►│                                  │
 │   └─ site-b masters connect to   │      443       │  site-a masters connect to       │
 │      xsite-router-keycloak.apps.site-a.lab:443    │  xsite-router-keycloak.apps.site-b.lab:443
 └──────────────────────────────────┘                └──────────────────────────────────┘
```

- **Every site master connects to BOTH routers**:
  `jgroups.tunnel.hosts=xsite-router.keycloak.svc.cluster.local[7900],xsite-router-keycloak.apps.<peer>.lab[443]`.
  Routers do not forward to each other, so two members can only talk if
  they share a router. Connecting to both keeps the bridge up while either
  router is up.
- **One router per Service.** Never scale a router Deployment past 1 replica
  behind one Service. Connections would spread across replicas that do not
  share state, and messages would be dropped. The chart pins `replicas: 1`.
- **Exposure = SNI passthrough.** The ingress reads the SNI from the TLS
  ClientHello and forwards the encrypted stream to the router. In k3s:
  Traefik `IngressRouteTCP` with `HostSNI(...)` and `tls.passthrough: true`.
  On OpenShift: a `Route` with `tls.termination: passthrough`. Both are the
  same chart (`charts/xsite-gossip-router`, `expose.type`). The JGroups
  TUNNEL client sends SNI because it connects by host name; this lab tests
  that.
- **TLS is mandatory, not optional.** A passthrough route needs TLS to read
  the SNI. The routers use `-tls_client_auth need`, so only holders of a
  certificate from the shared CA can join the bridge.
  `values/layout-in-cluster/infinispan.yaml` adds a `transport` security
  realm and sets it on the cache container's transport. Infinispan then uses
  TLS for the local JGroups cluster and for the TUNNEL connections, with the
  transport certificate as the client certificate. YAML quirk: the key must
  be the full namespace URI,
  `"urn:infinispan:server:16.0:security-realm": transport`.
- **Dead-peer detection.** When a site disappears, no FIN or RST reaches the
  surviving router through the WAN and ingress. The routers run with
  `-expiry 30000 -reaper_interval 5000 -suspect true`. TUNNEL clients
  heartbeat every 10 s, so a silent connection is closed after 30 s and the
  other members are told at once.
- **Certificates.** `scripts/gen-xsite-certs.sh` creates a private CA and,
  per site, a router certificate (SANs: the Service names and the route
  host) and a transport certificate. On OpenShift, both clusters must trust
  the same CA, so use cert-manager or your PKI, not the per-cluster service CA.
- **The lab's WAN.** The `wan` container is on both networks and forwards
  only `10.10.1.30:443 → site-b nodes:443` and `10.10.2.30:443 → site-a
  nodes:443`. Its network aliases play the DNS records of the route hosts:
  k3s CoreDNS forwards to podman's DNS server. `./lab.sh verify` checks that
  443 to the peer works only through this path, and that everything else
  stays blocked.

See [OPENSHIFT.md](OPENSHIFT.md) for the OpenShift details: Route vs
NodePort vs LoadBalancer, SCCs, NetworkPolicy, and what the Data Grid
Operator would do instead.

## LAYOUT=operator: the same shape, managed by the upstream operators

Layout A built with Helm charts and this repo's router chart. `LAYOUT=operator`
builds **the same runtime topology** with the open-source upstreams of the
operators Red Hat supports on OpenShift:

| Upstream (used here) | Red Hat build (OpenShift) | Installed in the lab by |
|---|---|---|
| Infinispan Operator 2.5.19 | Data Grid Operator | OLM (`olm.yaml` v0.46.0), Subscription to the OperatorHub.io catalog, `installPlanApproval: Manual`, pinned `startingCSV` |
| Keycloak Operator 26.8.2 | Red Hat build of Keycloak Operator | The release's plain manifests (4 CRDs + `kubernetes.yml`), watching the `keycloak` namespace |

Per site (`manifests/layout-operator/`, rendered by `scripts/deploy-operator.sh`):

- **`Infinispan`** (`infinispan.org/v1`): 2 servers, version 16.0.16, and
  `service.sites`:
  - `local.discovery.launchGossipRouter: true`. The operator runs the router
    (Deployment `infinispan-router`, Service `infinispan-site:7900`), with
    `suspectEvents` and heartbeats 10 s / 30 s: the same dead-peer detection
    as the router chart.
  - `local.encryption`: TLSv1.3. The transport, router and trust stores all
    come from the `xsite-tls` Secret that layout A uses. The router is
    started with `-tls_client_auth need`.
  - `local.expose.type: ClusterIP`, and `locations[0].url:
    infinispan+xsite://xsite-router-keycloak.apps.<peer>.lab:443`. A static
    URL: the operator never needs the peer's API server. The operator points
    the site masters at `infinispan-site:7900` and at the peer's host on 443.
- **`IngressRouteTCP`** (Traefik, SNI passthrough → `infinispan-site:7900`).
  This is the one object the operator would create itself on OpenShift
  (`expose.type: Route`). The operator has no Ingress or Traefik option.
- **4 × `Cache`** (`infinispan.org/v2alpha1`; newer operators also serve
  `v2beta1`, which the Keycloak guide uses): the same settings as the Helm
  values, including `takeOffline`.
- **`Keycloak`** (`k8s.keycloak.org/v2beta1`): 2 instances, `multi-site`,
  `cache-remote-*` in `additionalOptions`, `cache-remote-backup-sites`, the
  DB and the bootstrap admin from Secrets, HTTPS only (`http.httpEnabled: false`,
  `http.tlsSecret: keycloak-tls`), `proxy.headers: xforwarded`. Ingress and
  the operator's NetworkPolicy are off. A NodePort Service `keycloak-lb`
  (30443/30090) gives the lab's HAProxy the same ports as the Helm layouts.

Differences from layout A worth knowing:

- The operator encrypts only the **cross-site** path (site masters and
  routers). Layout A's `transport` realm also encrypts the local Infinispan
  cluster.
- `Infinispan` and `Cache` resources are the interface. Server settings the
  CR does not model need `spec.configMapName` (a custom server config).
- The operators create objects with the same names as the Helm layouts
  (`infinispan`, `keycloak`). `deploy.sh` and `deploy-operator.sh` remove the
  other layout's workloads first. OLM and the operators stay installed, but a Helm
  deploy scales them to zero (about 0.3 GiB per cluster; `operators_idle`
  in `scripts/lib.sh`), and the operator deploy scales them back up.

## Keycloak

All settings are in `values/keycloak-common.yaml`, plus a small file per site.

| Setting | Why |
|---|---|
| `KC_FEATURES=multi-site` | Needed for `cache-remote-host`. Keycloak then keeps the replicated caches in the external Infinispan. |
| `KC_CACHE_REMOTE_HOST=infinispan.keycloak.svc.cluster.local`, port 11222 | The **site-local** Infinispan. Keycloak never talks to the other site's Infinispan. Infinispan replicates. |
| `KC_CACHE_REMOTE_USERNAME/PASSWORD` | Hot Rod credentials, from Secret `keycloak-secrets`. |
| `KC_CACHE_REMOTE_TLS_ENABLED=true`, `KC_TRUSTSTORE_PATHS=…/infinispan-ca/ca.crt` | Hot Rod over TLS (see "Hot Rod TLS" below). |
| `KC_CACHE_REMOTE_BACKUP_SITES=<peer>` | Tells Keycloak which site the external Infinispan backs up to. |
| `cache.stack: custom`, no `KC_CACHE_STACK` | With `multi-site`, Keycloak 26.8 **turns JGroups off**: its embedded caches (realms, users, keys) are local to each pod, and everything that must be shared lives in the external Infinispan. Invalidations go through the replicated `work` cache. So there is no embedded cluster, no discovery to configure, and the shared database (the default `jdbc-ping` stack) cannot pull pods of the two sites into one cluster. `custom` just stops the chart from adding its own discovery settings. (An earlier version of this lab set the `kubernetes` stack with DNS_PING here. That was unnecessary.) |
| `KC_HOSTNAME=http://localhost:18080` | The public URL is the load balancer, so URLs are the same whichever site answers. |
| `proxy.mode: xforwarded` | HAProxy sets `X-Forwarded-For/Proto/Port`. |
| `KC_HTTPS_CERTIFICATE_FILE/KEY_FILE` from Secret `keycloak-tls`, `proxy.http.enabled: false`, `http.internalScheme: HTTPS` | HTTPS only, on 8443. The management port (9000) inherits HTTPS (`http-management-scheme=inherited`, the default), so the probes use HTTPS. See "HTTPS between the load balancer and Keycloak". |
| `service.type: NodePort` (HTTPS 30443; 30080 leads to the closed HTTP port) + extra Service for management (30090) | The external LB reaches every node. The management NodePort exists so HAProxy can check `/health/ready`. keycloakx gives that port a random NodePort, so the values add a fixed one through `extraManifests`. |

Deployment order matters only on the very first start: site-a's Keycloak
creates the database schema, then site-b starts. `scripts/deploy.sh` does
this.

## HTTPS between the load balancer and Keycloak (all layouts)

The load balancer **re-encrypts**: it connects to Keycloak over TLS and
checks Keycloak's certificate. Keycloak has no plain HTTP port.

| Piece | Lab (all layouts) | OpenShift (`openshift/`) |
|---|---|---|
| Certificate | `.certs/keycloak-<site>.{crt,key}` (PEM), from the lab CA. Names: `keycloak.keycloak.svc` (what HAProxy checks), plus `keycloak-http…` (chart Service) and `keycloak-service…` (operator Service) | The **service CA** issues it for `keycloak-http.keycloak.svc` (annotation on the Service). OpenShift rotates it |
| Secret | `keycloak-tls` (`kubernetes.io/tls`), made by `scripts/lib.sh` | `keycloak-tls`, written by the service CA |
| Keycloak | Helm: `KC_HTTPS_CERTIFICATE_FILE/KEY_FILE`, HTTP off. Operator: `http.tlsSecret`, `httpEnabled: false` | the same Helm values |
| Load balancer | HAProxy: `ssl verify required ca-file ca.crt verifyhost keycloak.keycloak.svc`, SNI `keycloak.keycloak.svc`, to NodePort 30443. Health checks to 30090 over TLS too | Routes with `termination: reencrypt`. The router trusts the service CA by itself |

The PEM files: the Keycloak Operator's `tlsSecret` needs a PEM certificate
and key, and `keytool` cannot write a private key. So
`scripts/gen-xsite-certs.sh` exports it with a few lines of Java in the
Infinispan image, and the host still needs no JDK or `openssl`.

Why the LB checks a fixed name: HAProxy connects to node IPs (NodePorts), so
no host name comes from the connection. `verifyhost` gives the name to check,
and `sni` sends it.

The client side of the lab's LB (`http://localhost:18080`) is still plain
HTTP. Clients reaching it over HTTPS would need a certificate for the public
host and `KC_HOSTNAME=https://…`. On OpenShift, the Route serves the public
host over TLS.

## Load balancing

`config/haproxy/haproxy.cfg` uses **plain round robin with no stickiness**.
This is deliberate: a single browser login (login page → credentials → code
exchange) usually touches both sites. It succeeds only if the authentication
session written in one site can be read in the other. That makes
`scripts/login-test.sh` a direct test of cross-site replication.

For production, consider:

- **Stickiness** (cookie or source hash) to cut cross-site round trips. Every
  write is already SYNC-replicated, so stickiness improves latency, not
  correctness.
- **Active/passive**: put the second site behind `backup` servers in HAProxy.
  This removes nearly all cross-site write contention.
- **Health beyond pods**: the Keycloak guide also recommends taking a site out
  of the LB when its Infinispan loses the bridge, for example via alerts.

## Why these Helm charts

| Option | Verdict |
|---|---|
| **codecentric/keycloakx** (used) | Maintained, tracks Keycloak releases (7.4.0 ships 26.8.2), uses the official image. Its `extraEnv` (templated) and `cache.stack: custom` give full control over multi-site options and discovery. |
| Bitnami keycloak | Stuck at Keycloak 26.3.3. Bitnami images moved to a paid catalogue, and the free ones are an unmaintained legacy registry. |
| Keycloak Operator | Official, but installed with kubectl/OLM, not Helm. Used by `LAYOUT=operator`. |
| **Official Infinispan chart** (used) | Maintained by the Infinispan team. `deploy.infinispan` holds the whole server config, so JGroups RELAY2 and the caches go in values. `extraJvmOpts` carries the tunnel hosts. It is not on a plain Helm repo (the OpenShift repo only has 0.3.0), so it is installed from the GitHub tag archive URL. |
| **charts/xsite-gossip-router** (in this repo, layout A) | No upstream chart deploys a standalone GossipRouter. It is a small chart: a 1-replica Deployment, a Service, and `expose.type` = `Route` (OpenShift), `IngressRouteTCP` (Traefik), `NodePort` or `LoadBalancer`. It runs under OpenShift's `restricted-v2` SCC (no fixed UID). |
| Infinispan Operator | Its cross-site setup needs each cluster to reach the other's exposed GossipRouter, which the external layout rules out. It fits layout A's shape: `LAYOUT=operator` runs it (with a static peer URL, so no access to the peer's API server). On OpenShift it is the Red Hat supported way (Data Grid Operator); see OPENSHIFT.md. |

## Hot Rod TLS between Keycloak and Infinispan (all layouts)

Keycloak reaches its site's Infinispan on port 11222 over TLS in every
layout. That port serves Hot Rod **and** REST, so the REST API (the
scripts, the probes, the CLI) is HTTPS too.

| Piece | Helm layouts | `LAYOUT=operator` |
|---|---|---|
| Server certificate | `.certs/hotrod-<site>.p12` (alias `server`), from the lab CA. SANs: `infinispan`, `infinispan.keycloak`, `infinispan.keycloak.svc`, `infinispan.keycloak.svc.cluster.local` | the same |
| In Infinispan | Secret `infinispan-endpoint-tls` → `deploy.ssl.endpointSecretName` (mounted at `/etc/encrypt/endpoint`), plus `serverIdentities.ssl` on the `default` realm. The chart switches its probes to HTTPS. | the same Secret → `security.endpointEncryption: {type: Secret, certSecretName}` (keys `keystore.p12`, `alias`, `password`; mounted at `/etc/encrypt/keystore`) |
| In Keycloak | `KC_CACHE_REMOTE_TLS_ENABLED=true`; Secret `infinispan-ca` mounted, `KC_TRUSTSTORE_PATHS` points at it | `cache-remote-tls-enabled: true`; `spec.truststores` → Secret `infinispan-ca` |

How Keycloak checks the server (Keycloak 26.8.2 and its Hot Rod client
16.0.15, from the source):

- It sends `cache-remote-host` as the **SNI** name, and the client's host
  name check is on by default. The check runs against that SNI name, **also
  when the client connects to the pods' IPs** from the cluster topology. So
  one certificate with the Service names covers every pod. No pod IPs or pod
  names are needed in the SANs.
- Trust comes from Keycloak's system trust store: the JDK's CAs, plus
  `truststore-paths`, plus (when the files exist) the Kubernetes CA and the
  **OpenShift service CA**. On OpenShift, a service-CA certificate on the
  Infinispan Service is therefore trusted with no Keycloak settings at all
  (see docs/OPENSHIFT.md).
- Keycloak still authenticates with a password (no client certificate).

## Production gaps (lab simplifications)

- **TLS everywhere**: Hot Rod between Keycloak and Infinispan is TLS in all
  layouts. Layout A and the operator layout also encrypt the cross-site path
  (and layout A the local Infinispan cluster), with client certificates on
  the routers. The load balancer reaches Keycloak over HTTPS (re-encrypt).
  Still off: HTTPS between clients and the lab's HAProxy, and the external
  layout's cross-site path.
- **Certificates**: layout A uses a private CA made with keytool, and the
  keystore password `changeit` is in the values. In production, use
  cert-manager or your PKI with a CA that both sites trust, and keep the
  passwords in a credential store or Secret.
- **PostgreSQL HA**: a single container here. In production, use a database
  that survives a site loss (for example synchronous replication across two
  zones, or Aurora multi-AZ as in the Keycloak guide).
- **GossipRouter placement**: the routers are the only path between the sites.
  External layout: run at least two, in a third location. Layout A: one per
  site, and every site master connects to both, so the bridge survives while
  either router is up.
- **k3s control plane**: one server per site. Use three servers (embedded
  etcd) for a highly available control plane.
- **Secrets**: plain Kubernetes Secrets created from env vars. Use a secret
  manager or sealed secrets.
- **Site failure detection**: see the load-balancing notes above.
