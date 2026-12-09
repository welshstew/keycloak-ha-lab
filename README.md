# Keycloak multi-site HA lab (2 × k3s, cross-site Infinispan, podman compose)

This lab runs an active/active Keycloak deployment across **two k3s clusters
that cannot reach each other**:

- Keycloak runs in both clusters and uses **one external PostgreSQL** database.
- An **Infinispan cluster in each site** holds the Keycloak caches. It
  replicates them synchronously to the other site (Infinispan cross-site
  replication).
- The cross-site link goes through **external JGroups GossipRouters**. The
  Infinispan pods open outbound connections to the routers, so neither cluster
  ever connects into the other.
- An **external HAProxy** load-balances users across all four k3s nodes, in
  both sites.

The **target is OpenShift**; k3s is the local demo. There are two
**layouts** for the cross-site link, chosen with `LAYOUT`:

| | `LAYOUT=external` (default) | `LAYOUT=in-cluster` ("layout A") |
|---|---|---|
| GossipRouters | 2, in compose, outside both clusters | 1 per site, **inside** each cluster |
| Exposure to the peer site | none needed (outbound only) | **SNI passthrough route on 443**: Traefik `IngressRouteTCP` in k3s, an OpenShift passthrough `Route` in production |
| What crosses between sites | nothing | TCP 443 to the peer's ingress, and nothing else (the `wan` container) |
| TLS on the cross-site path | off (lab) | **on**, with client certificates required |
| OpenShift guidance | n/a | [docs/OPENSHIFT.md](docs/OPENSHIFT.md) |

The deployments use the **upstream Helm charts**, with values files from this
repo only:

| Component  | Chart | Version |
|------------|-------|---------|
| Keycloak 26.8.2 | [`codecentric/keycloakx`](https://github.com/codecentric/helm-charts/tree/master/charts/keycloakx) | 7.4.0 |
| Infinispan 16.0.16 | [`infinispan/infinispan-helm-charts`](https://github.com/infinispan/infinispan-helm-charts) (official) | 0.9.0 (git tag) |
| GossipRouter (layout A only) | `charts/xsite-gossip-router` (in this repo: no upstream chart exists) | 0.1.0 |

The default (external) layout:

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

In layout A, the GossipRouter box moves into each cluster (one per site),
and the only link between the networks is TCP 443 to the peer's ingress.
See the diagram in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#layout-a-gossiprouters-inside-the-clusters-layoutin-cluster).

## Quick start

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

Layout A (in-cluster routers, SNI route on 443, mTLS):

```sh
LAYOUT=in-cluster ./lab.sh up        # also creates .certs/ (private CA, keytool)
LAYOUT=in-cluster ./lab.sh deploy
LAYOUT=in-cluster ./lab.sh verify
```

You can also put `LAYOUT=in-cluster` in `.env`. Switching layouts on a
running lab is just `up` + `deploy` with the other value.

## Documentation

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): the design, and why each
  decision was made (isolation, GossipRouters, cache configuration, discovery,
  chart choices)
- [docs/RUNBOOK.md](docs/RUNBOOK.md): the full process step by step, with
  what each step does, how to check it, and the failover and recovery
  procedures
- [openshift/README.md](openshift/README.md): **deploying to two OpenShift
  clusters**, step by step, with values files and `openshift/deploy.sh`
- [docs/OPENSHIFT.md](docs/OPENSHIFT.md): running layout A on two OpenShift
  clusters. Route (SNI passthrough) vs NodePort, the values to change, SCCs,
  NetworkPolicy, certificates
- [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md): known problems and
  how to fix them

## Repository layout

```
compose.yaml                  infrastructure: 2 k3s sites, postgres, gossip routers, HAProxy, toolbox
config/haproxy/haproxy.cfg    external load balancer
config/wan/haproxy.cfg        layout A: the only path between the sites (TCP 443 to the peer's ingress)
charts/xsite-gossip-router/   layout A: in-cluster GossipRouter + Route / IngressRouteTCP / NodePort / LoadBalancer
values/layout-in-cluster/     layout A: Infinispan transport TLS realm + cert mounts
values/
  infinispan-common.yaml      official Infinispan chart: server config, JGroups RELAY2, Keycloak caches
  keycloak-common.yaml        keycloakx chart: multi-site options, site-local discovery, NodePorts
  site-a/, site-b/            the per-site differences (site names, backup site, addresses, router hosts)
scripts/                      run in the toolbox (deploy, verify, status) or on the host (failover)
lab.sh                        host entry point
```

> **Lab only.** In the external layout, TLS is off everywhere. In layout A,
> TLS is on for the cross-site path and the Infinispan cluster, but still off
> for Hot Rod and HTTP. The credentials are
> defaults, and PostgreSQL is a single container. See "Production gaps" in
> docs/ARCHITECTURE.md.
