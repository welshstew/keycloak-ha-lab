# Keycloak multi-site HA across two isolated clusters (OpenShift target, k3s lab)

Active/active Keycloak across **two Kubernetes clusters that cannot reach
each other**:

- Keycloak runs in both clusters and uses **one shared PostgreSQL** database.
- An **Infinispan cluster in each site** holds the Keycloak caches, and
  replicates them synchronously to the other site (Infinispan cross-site
  replication, RELAY2 over JGroups GossipRouters).
- A **load balancer** in front sends users to either site. Any site can
  continue any login, so no stickiness is needed.

The **target is OpenShift**. The lab runs the same charts on two k3s
clusters in podman, as a local demo. There are four ways to run it:

| | Lab: external layout (default) | Lab: layout A | Lab: operators | OpenShift |
|---|---|---|---|---|
| Run with | `./lab.sh …` | `LAYOUT=in-cluster ./lab.sh …` | `LAYOUT=operator ./lab.sh …` | [`openshift/deploy.sh`](openshift/README.md) |
| Clusters | 2 × k3s in podman | 2 × k3s in podman | 2 × k3s in podman | 2 × OpenShift |
| Installed with | Helm charts | Helm charts + this repo's router chart | upstream **Infinispan Operator** (via OLM) and **Keycloak Operator** | Helm charts + router chart (operators: see docs/OPENSHIFT.md) |
| GossipRouters | 2, in compose, **outside** both clusters | 1 per site, **inside** each cluster | 1 per site, inside, created by the Infinispan Operator | 1 per site, inside each cluster |
| How the peer site reaches a router | it does not: both sites connect **out** to the shared routers | SNI passthrough on 443: Traefik `IngressRouteTCP` | SNI passthrough on 443: Traefik `IngressRouteTCP` | SNI passthrough on 443: OpenShift `Route` |
| Traffic between the sites | none | TCP 443 to the peer's ingress (the `wan` container) | the same as layout A | TCP 443 to the peer's ingress VIP |
| TLS on the cross-site path | off | on, client certificates required | on, client certificates required | on, client certificates required |
| TLS between Keycloak and Infinispan (Hot Rod) | on | on | on | on (lab CA, or the OpenShift service CA) |
| Load balancer | HAProxy container → NodePorts | HAProxy container → NodePorts | HAProxy container → NodePorts | global LB (DNS or L7) → a Route per cluster |
| TLS between the load balancer and Keycloak | on: HAProxy re-encrypts and checks the certificate | on | on | on: re-encrypt Routes, service-CA certificate |
| Tested ([details](docs/FINDINGS.md#test-results)) | full: isolation, logins, failover (29 s) | full: isolation, logins, failover (33 s) | full: isolation, logins, failover (31 s) | rendered; Infinispan overlay tested in the lab. Not yet run on OpenShift |

Layout A exists because it is the OpenShift design: it needs no third
location for the routers, only 443 between the clusters' ingresses. See
[docs/OPENSHIFT.md](docs/OPENSHIFT.md) for why a passthrough Route works
(and NodePort is not needed). The operator layout builds the same shape
with the open-source upstreams of the operators Red Hat supports on
OpenShift (Data Grid Operator, Red Hat build of Keycloak Operator).

> **Simpler, if your sites are close:** Keycloak 26.8 also documents a
> multi-site architecture **without** an external Infinispan (sessions in a
> synchronously replicated database; one region, under 10 ms commit
> latency). See "An alternative to consider" in
> [docs/OPENSHIFT.md](docs/OPENSHIFT.md).

The Helm layouts use the **upstream Helm charts**, with values files from
this repo:

| Component  | Chart | Version |
|------------|-------|---------|
| Keycloak 26.8.2 | [`codecentric/keycloakx`](https://github.com/codecentric/helm-charts/tree/master/charts/keycloakx) | 7.4.0 |
| Infinispan 16.0.16 | [`infinispan/infinispan-helm-charts`](https://github.com/infinispan/infinispan-helm-charts) (official) | 0.9.0 (git tag) |
| GossipRouter (layout A, OpenShift) | `charts/xsite-gossip-router` (in this repo: no upstream chart exists) | 0.1.0 |

The operator layout uses Infinispan Operator 2.5.19 (OperatorHub.io, through
OLM v0.46.0) and Keycloak Operator 26.8.2, with manifests from
`manifests/layout-operator/`.

## Diagrams

### Lab: external layout (`LAYOUT=external`, the default)

The routers sit in a third location that both sites can reach. Infinispan
connects **out** to them, so no connection ever goes into either cluster.

```
                         http://localhost:18080
                                   │
                         ┌─────────▼─────────┐
                         │  HAProxy (LB)     │ round robin, /health/ready checks
                         └───┬───────────┬───┘
            site-a-net       │           │        site-b-net
         (10.10.1.0/24)      │           │      (10.10.2.0/24)
   ┌─────────────────────────▼──┐     ┌──▼─────────────────────────┐
   │ k3s site-a (server + agent)│     │ k3s site-b (server + agent)│
   │  Keycloak ×2  ──HotRod──┐  │     │  ┌──HotRod── Keycloak ×2   │
   │  Infinispan ×2 ◄────────┘  │     │  └───────► Infinispan ×2   │
   └──────┬──────────────┬──────┘     └──────┬──────────────┬──────┘
          │ JDBC         │ TUNNEL (outbound) │ TUNNEL       │ JDBC
          │        ┌─────▼──────────────────▼──────┐        │
          │        │ GossipRouter 1 & 2 (RELAY2)   │        │
          │        └───────────────────────────────┘        │
          │        ┌───────────────────────────────┐        │
          └───────►│ PostgreSQL (shared database)  │◄───────┘
                   └───────────────────────────────┘
     ✘ no route between site-a-net and site-b-net (isolated podman networks)
```

### Lab: layout A (`LAYOUT=in-cluster`)

Each site runs its own router, exposed through k3s's Traefik as an SNI
passthrough route on 443 (the stand-in for an OpenShift Route). Infinispan
connects to its **own** router through a Service, and to the **peer's**
router through the peer's route. The only path between the sites is the
`wan` container, which forwards TCP 443 to the peer's nodes and nothing
else.

```
                              http://localhost:18080
                                        │
                              ┌─────────▼─────────┐
                              │   HAProxy (LB)    │
                              └───┬───────────┬───┘
  ┌───────────────────────────────▼───┐   ┌───▼───────────────────────────────┐
  │ k3s site-a                        │   │ k3s site-b                        │
  │  Keycloak ×2                      │   │                      Keycloak ×2  │
  │       │ Hot Rod                   │   │                   Hot Rod │       │
  │  Infinispan ×2 ─── TLS ───┐       │   │       ┌─── TLS ─── Infinispan ×2  │
  │       │                   ▼       │   │       ▼                   │       │
  │       │         xsite-router      │   │  xsite-router             │       │
  │       │         (GossipRouter)    │   │  (GossipRouter)           │       │
  │       │                   ▲       │   │       ▲                   │       │
  │       │         Traefik :443      │   │  Traefik :443             │       │
  │       │         SNI passthrough   │   │  SNI passthrough          │       │
  └───────┼───────────────────▲───────┘   └───────▲───────────────────┼───────┘
          │ TLS to            │                   │         TLS to    │
          │ site-b's route    │  ┌─────────────┐  │    site-a's route │
          │                   └──┤     wan     ├──┘                   │
          └─────────────────────►│ TCP 443 only│◄─────────────────────┘
                                 └─────────────┘
     PostgreSQL: shared by both sites, as in the external layout (not shown)
     ✘ everything else between site-a-net and site-b-net is blocked
```

### Lab: operators (`LAYOUT=operator`)

The same picture as layout A. What changes is who creates the pieces: the
**Infinispan Operator** creates Infinispan *and* the router from one
`Infinispan` resource, and the **Keycloak Operator** creates Keycloak from a
`Keycloak` resource. Only the Traefik route in front of the router is
hand-made, because the operator only creates Routes on OpenShift.

```
  ┌─ k3s site-a ──────────────────────────────────────────────┐
  │  OLM ──► Infinispan Operator          Keycloak Operator   │
  │            │ reconciles                  │ reconciles     │
  │            ▼                             ▼                │
  │  Infinispan "infinispan"            Keycloak "keycloak"   │
  │   ├─ StatefulSet infinispan ×2 ◄─Hot Rod─ StatefulSet ×2  │
  │   ├─ Deployment infinispan-router (TLS, client certs)     │
  │   └─ Service infinispan-site:7900                         │
  │  Cache ×4 (actionTokens, authenticationSessions, …)       │
  │  IngressRouteTCP (Traefik, SNI passthrough):              │
  │    xsite-router-keycloak.apps.site-a.lab                  │
  │      → infinispan-site:7900                               │
  └───────────────────────────────────────────────────────────┘
    site-b: the same; the sites are linked exactly as in layout A
```

### OpenShift

The same shape as layout A, with OpenShift's own pieces: a passthrough
`Route` per router, a `Route` per cluster for the global Keycloak host name,
and a global load balancer instead of the HAProxy container. The how-to is in
[openshift/README.md](openshift/README.md).

```
                                     users
                                       │  https://keycloak.example.com
                           ┌───────────┴───────────┐  global load balancer (DNS or L7)
                           │                       │  health: /health/ready per site
  ┌─ OpenShift A (site-a) ─▼──────────┐   ┌────────▼─ OpenShift B (site-b) ───┐
  │ Route keycloak (reencrypt)        │   │        Route keycloak (reencrypt) │
  │  Keycloak ×2                      │   │                      Keycloak ×2  │
  │       │ Hot Rod                   │   │                   Hot Rod │       │
  │  Infinispan ×2 ─── TLS ───┐       │   │       ┌─── TLS ─── Infinispan ×2  │
  │       │                   ▼       │   │       ▼                   │       │
  │       │         xsite-router      │   │  xsite-router             │       │
  │       │                   ▲       │   │       ▲                   │       │
  │       │   Route xsite-router      │   │  Route xsite-router       │       │
  │       │   passthrough :443        │   │  passthrough :443         │       │
  └───────┼───────────────────▲───────┘   └───────▲───────────────────┼───────┘
          │                   │                   │                   │
          │                   └───────────────────┼───────────────────┘
          └───────────────────────────────────────┘
               TLS (client certificate) to the peer's route host, port 443:
               the only traffic between the clusters
                       Both clusters ──JDBC──► PostgreSQL (shared, HA)
```

## Quick start: the lab

Requirements: podman 5 with a compose provider (`podman compose`), and a
podman machine in rootful mode with about 4 CPUs, 10 GB RAM and 10 GB free
disk. kubectl and helm are not needed on the host: they run in the `toolbox`
container.

```sh
cp .env.example .env      # optional: ports and credentials
./lab.sh up               # podman compose up + wait for both k3s clusters
./lab.sh deploy           # helm: Infinispan (both sites), then Keycloak
./lab.sh verify           # isolation, cross-site status, logins through the LB
```

Then open <http://localhost:18080/admin> (admin / admin). Each response
carries an `X-Served-By` header that names the site and node that answered.
The HAProxy stats page is at <http://localhost:18404>.

Other commands:

```sh
./lab.sh status     # pods in both sites, cross-site state, LB backends
./lab.sh failover   # stop site-a, logins keep working, then restore site-a
./lab.sh down       # stop the containers (volumes stay)
./lab.sh destroy    # remove everything, volumes included
```

### Layout A in the lab

In-cluster routers, an SNI passthrough route on 443, TLS with client
certificates:

```sh
LAYOUT=in-cluster ./lab.sh up        # also creates .certs/ (private CA, keytool)
LAYOUT=in-cluster ./lab.sh deploy
LAYOUT=in-cluster ./lab.sh verify
```

You can also put `LAYOUT=in-cluster` in `.env`. Switching layouts on a
running lab is just `up` + `deploy` with the other value. `verify` and
`failover` check whichever layout is running.

### Operators in the lab

```sh
LAYOUT=operator ./lab.sh up        # the same infrastructure as layout A
LAYOUT=operator ./lab.sh deploy    # OLM, both operators, then the Infinispan/Cache/Keycloak resources
LAYOUT=operator ./lab.sh verify
LAYOUT=operator ./lab.sh failover
```

The first `deploy` takes longer: it pulls the OperatorHub.io catalog image
and the operator images. Switching away from it removes the operator-managed
Infinispan and Keycloak. OLM and the operators stay installed but are
scaled to zero, to save memory. `LAYOUT=operator ./lab.sh deploy` scales
them back up.

## Quick start: OpenShift

Needs two OpenShift clusters that can reach each other's ingress on 443, a
PostgreSQL that both can reach, and `oc` + `helm` on your workstation. The
full guide (prerequisites, certificates, global load balancer, operations)
is [openshift/README.md](openshift/README.md).

```sh
cp openshift/openshift.env.example openshift/openshift.env   # contexts, route hosts, passwords
$EDITOR openshift/values/site-a/*.yaml openshift/values/site-b/*.yaml   # host names
openshift/deploy.sh render     # optional: review the manifests (openshift/rendered/)
openshift/deploy.sh            # deploy to both clusters
openshift/deploy.sh status     # cross-site status per cache, pods, routes
```

## Documentation

- [docs/FINDINGS.md](docs/FINDINGS.md): **what the lab has shown**. Test
  results per layout, the findings (each with how it was checked and where it
  is applied), corrections, research results, and what is not tested yet
- [docs/LOAD-AND-FAILURE-TESTS.md](docs/LOAD-AND-FAILURE-TESTS.md): **load
  and fault-injection results** per layout (capacity, partial failures, site
  loss, split between the sites, planned maintenance), and what they mean
  for a production design. Run them with `loadtest/run.sh` or
  `loadtest/suite.sh` (k6 in a container; see the scripts' headers)
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): the design, and why each
  decision was made (isolation, GossipRouters, the operator layout, cache
  configuration, chart choices)
- [docs/RUNBOOK.md](docs/RUNBOOK.md): the full process step by step, with
  what each step does, how to check it, and the failover and recovery
  procedures
- [openshift/README.md](openshift/README.md): **deploying to two OpenShift
  clusters**, step by step, with values files and `openshift/deploy.sh`
- [docs/OPENSHIFT.md](docs/OPENSHIFT.md): the OpenShift design choices.
  Route (SNI passthrough) vs NodePort vs LoadBalancer, SCCs, NetworkPolicy,
  certificates, the operators on OpenShift, and Keycloak's multi-cluster v2
  design (no external Infinispan)
- [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md): known problems and
  how to fix them

## Repository layout

```
lab.sh                        lab entry point (host): up, deploy, verify, status, failover, down, destroy
compose.yaml                  lab infrastructure: 2 k3s sites, postgres, HAProxy, toolbox,
                                external routers (profile "external"), wan (profile "in-cluster")
config/haproxy/haproxy.cfg    lab load balancer
config/wan/haproxy.cfg        layout A: the only path between the sites (TCP 443 to the peer's ingress)
charts/xsite-gossip-router/   in-cluster GossipRouter + Route / IngressRouteTCP / NodePort / LoadBalancer
manifests/layout-operator/    LAYOUT=operator: OLM Subscription, Infinispan + Cache, Keycloak resources (rendered per site)
values/                       shared by the lab and OpenShift
  infinispan-common.yaml      official Infinispan chart: server config, JGroups RELAY2, Keycloak caches
  keycloak-common.yaml        keycloakx chart: multi-site options (JGroups is off in multi-site)
  site-a/, site-b/            per site: site names, backup site, lab addresses, lab router hosts
  layout-in-cluster/          layout A: Infinispan transport TLS realm + cert mounts
openshift/                    OpenShift: guide, deploy.sh, overlays on values/, NetworkPolicies
scripts/                      lab scripts, run in the toolbox (deploy, verify, status) or on the host
                                (failover); gen-xsite-certs.sh is also used for OpenShift
docs/                         findings and results, architecture, runbook, OpenShift design notes, troubleshooting
```

> **The lab is not production.** Hot Rod between Keycloak and Infinispan is
> TLS in every layout. The cross-site path is TLS in layout A and the
> operator layout, but off in the external layout. The load balancer reaches
> Keycloak over HTTPS, but clients reach the lab's load balancer over plain
> HTTP. The credentials are
> defaults, and PostgreSQL is a single container. See "Production gaps" in
> docs/ARCHITECTURE.md, and "Before production" in openshift/README.md.
