# Runbook

The whole process, step by step: what each step does, and how to check it.
`./lab.sh` wraps the steps. The commands it runs are shown so you can do each
step by hand.

- [0. Prerequisites](#0-prerequisites)
- [1. Start the infrastructure](#1-start-the-infrastructure-labsh-up)
- [2. Deploy Infinispan](#2-deploy-infinispan-in-both-sites)
- [3. Deploy Keycloak](#3-deploy-keycloak-site-a-first-then-site-b)
- [4. Verify](#4-verify-labsh-verify)
- [5. Failover drill](#5-failover-drill-labsh-failover)
- [5b. Layout A (in-cluster routers)](#5b-layout-a-in-cluster-routers-layoutin-cluster)
- [5c. Operators (`LAYOUT=operator`)](#5c-operators-layoutoperator)
- [6. Day-2 operations](#6-day-2-operations)
- [7. Tear down](#7-tear-down)

Working with one site from the toolbox:

```sh
podman compose exec toolbox bash
source scripts/lib.sh
k site-a -n keycloak get pods        # kubectl for site-a
h site-b -n keycloak list            # helm for site-b
```

---

## 0. Prerequisites

| Need | Check |
|---|---|
| podman 5.x | `podman --version` |
| compose provider | `podman compose version` (docker-compose v2 or podman-compose) |
| rootful podman machine (k3s needs privileged containers + cgroups v2) | `podman machine inspect --format '{{.Rootful}}'` → `true`. Fix: `podman machine stop; podman machine set --rootful; podman machine start` |
| ~4 CPU / 10 GB RAM | `podman machine list` |
| ≥ 10 GB free disk **in the VM** | `podman machine ssh df -h /` (see TROUBLESHOOTING: disk pressure) |
| free host ports 18080 / 18404 | change them in `.env` (`LB_HTTP_PORT`, `LB_STATS_PORT`) |

Optional: `cp .env.example .env` and change the credentials and ports.

## 1. Start the infrastructure (`./lab.sh up`)

```sh
mkdir -p .kube/site-a .kube/site-b
COMPOSE_PROFILES=$LAYOUT podman compose up -d    # lab.sh sets the profile from LAYOUT
```

`up` runs `scripts/gen-xsite-certs.sh` in every layout. It creates the
missing files in `.certs/`: the lab CA, the Hot Rod keystores, and the
cross-site keystores. It also removes the containers of the other layouts. This starts:

| Container | Networks | Purpose |
|---|---|---|
| `k3s-site-a-server`, `k3s-site-a-agent` | site-a-net | site-a cluster (pods 10.42/16, services 10.43/16) |
| `k3s-site-b-server`, `k3s-site-b-agent` | site-b-net | site-b cluster (pods 10.52/16, services 10.53/16) |
| `postgres` | both | shared Keycloak database `keycloak` |
| `gossip-router-1`, `gossip-router-2` | both | **external layout only**: Infinispan cross-site relay, port 7900 |
| `wan` | both | **layout A only**: forwards TCP 443 to the peer site's nodes (its ingress). Nothing else crosses |
| `haproxy` | both | load balancer, host ports 18080 / 18404 |
| `toolbox` | both | kubectl + helm |

k3s's bundled Traefik and ServiceLB are enabled on every node (:80/:443).
Only layout A uses them.

Each k3s server writes its kubeconfig to `.kube/<site>/kubeconfig.yaml`.
`scripts/kubeconfig.sh` (run in the toolbox) rewrites the server address from
`127.0.0.1` to the node's IP, saves it as `.kube/<site>/config`, and waits
for both nodes to be `Ready`:

```sh
podman compose exec toolbox scripts/kubeconfig.sh
```

**Check:**

```
NAME            STATUS   ROLES           VERSION
site-a-agent    Ready    <none>          v1.37.2+k3s1
site-a-server   Ready    control-plane   v1.37.2+k3s1
```

## 2. Deploy Infinispan in both sites

`./lab.sh deploy` runs `scripts/deploy.sh` in the toolbox. It does steps 2 and 3.

### 2a. Namespace and secrets (per site)

The secrets come from environment variables, so no password is in git:

| Secret | Keys | Used by |
|---|---|---|
| `infinispan-identities` | `identities-batch` (Infinispan CLI batch: creates the `keycloak` user in group `admin` and the chart's `monitor` metrics user), `username`, `password` | Infinispan chart (`deploy.security.secretName`) |
| `keycloak-db` | `password` | keycloakx (`database.existingSecret`) |
| `keycloak-secrets` | `admin-username`, `admin-password`, `ispn-username`, `ispn-password` | keycloakx `extraEnv` |
| `infinispan-endpoint-tls` | `keystore.p12` (the site's `hotrod-<site>.p12`), `alias` (`server`), `password`, `ca.crt` | Infinispan: `deploy.ssl.endpointSecretName` (chart) or `endpointEncryption.certSecretName` (operator). Hot Rod TLS |
| `infinispan-ca` | `ca.crt` | Keycloak's trust store (`KC_TRUSTSTORE_PATHS`, or `truststores` in the operator layout) |
| `keycloak-tls` (`kubernetes.io/tls`) | `tls.crt` (the site's certificate chain), `tls.key` | Keycloak's HTTPS (`KC_HTTPS_CERTIFICATE_FILE/KEY_FILE`, or the operator's `http.tlsSecret`). HAProxy checks it with the lab CA |
| `xsite-tls` (**layout A**) | `router.p12`, `transport.p12`, `truststore.p12`, `password` | the GossipRouter chart and the Infinispan transport realm (§5b) |

### 2b. Helm install (official chart, from its git tag)

```sh
CHART=https://github.com/infinispan/infinispan-helm-charts/archive/refs/tags/0.9.0.tar.gz
helm --kubeconfig .kube/site-a/config upgrade --install infinispan $CHART -n keycloak \
  -f values/infinispan-common.yaml -f values/site-a/infinispan.yaml
helm --kubeconfig .kube/site-b/config upgrade --install infinispan $CHART -n keycloak \
  -f values/infinispan-common.yaml -f values/site-b/infinispan.yaml
```

What the values do (details in ARCHITECTURE.md):

- `images.server: quay.io/infinispan/server:16.0.16`. The Keycloak guide
  requires 16.0.15 or later.
- JGroups stack `xsite-kubernetes`: DNS_PING inside the site, RELAY2 for
  cross-site, and the `tunnel` stack for the bridge.
- `extraJvmOpts: -Djgroups.tunnel.hosts=10.10.X.21[7900],10.10.X.22[7900]`:
  the GossipRouters as reached from that site's network.
- The 4 Keycloak caches, each with a SYNC backup to the other site.

### 2c. Wait for the cross-site view

Both sites must report the other as `online`:

```sh
k site-a -n keycloak exec infinispan-0 -- curl -s --cacert /etc/encrypt/endpoint/ca.crt --digest -u keycloak:ispn-pass \
  https://infinispan.keycloak.svc.cluster.local:11222/rest/v2/caches/work/x-site/backups
# {"site-b":{"status":"online"}}
```

In the Infinispan logs:

```
[o.j.p.r.RELAY2] ...:site-a: joined bridge cluster 'xsite'
[o.i.XSITE] ISPN000703: Received new cross-site event, site(s) joining: site-b
```

The GossipRouter logs show each site master registering:

```sh
podman compose logs gossip-router-1
# added _infinispan-0-12345 (10.10.1.100:41234) to group xsite
```

The address shows a node IP, not a pod IP, because pod traffic to the routers
is NATed through the k3s node.

## 3. Deploy Keycloak (site-a first, then site-b)

```sh
helm repo add codecentric https://codecentric.github.io/helm-charts
helm --kubeconfig .kube/site-a/config upgrade --install keycloak codecentric/keycloakx \
  --version 7.4.0 -n keycloak \
  -f values/keycloak-common.yaml -f values/site-a/keycloak.yaml \
  --set lab.hostname=http://localhost:18080 --set database.username=keycloak
kubectl --kubeconfig .kube/site-a/config -n keycloak rollout status statefulset/keycloak
# then the same for site-b
```

Site-a goes first so that a single Keycloak creates (or migrates) the shared
database schema. Keycloak takes a database lock, so starting both at once
would also work, just more slowly.

Before this step, `deploy.sh` compares each site's Infinispan StatefulSet
revision from before and after the Infinispan upgrade. If it changed and
Keycloak is already installed, it runs
`kubectl rollout restart statefulset/keycloak` in that site. Keycloak
registers its protobuf schema with Infinispan only when Keycloak starts, and
a fully replaced Infinispan cluster no longer has it.

**Check** the Keycloak log for the remote Infinispan connection:

```
ISPN004006: Server sent new topology view ... containing 2 addresses: [10.42.0.11:11222, 10.42.0.13:11222]
Keycloak 26.8.2 on JVM ... started in 10.6s. Listening on: http://0.0.0.0:8080. Management interface listening on http://0.0.0.0:9000.
```

Expected warnings (harmless):

- `Deprecated features ... multi-site:v1`: Keycloak marks the v1 feature as
  deprecated, but it is still the documented way to set `cache-remote-host`.
- `ISPN004116: Client cannot marshall the server's key media type ('application/x-java-object')`
- `The option shouldAttachRoute is deprecated`

## 4. Verify (`./lab.sh verify`)

`scripts/verify-isolation.sh` and `scripts/verify.sh` check:

1. **Isolation**: a busybox pod in each site can reach postgres and both
   routers, and cannot reach the other site's nodes, NodePorts or API server.
2. **Pods**: all Running and Ready.
3. **Cross-site status** of all 4 caches, in both sites: `online`.
4. **Replication**: a REST write in site-a's Infinispan can be read from
   site-b's.
5. **HAProxy**: all 4 backends `UP`.
6. **Logins**: 10 authorization-code + PKCE logins through HAProxy
   (`scripts/login-test.sh`). Round robin spreads each login's three requests
   across sites. A login passes only if the authentication session and code
   created in one site can be used in the other.

Real output from this lab:

```
==> Logins through the load balancer (round robin, no stickiness)
  #1  ✔ form=site-a-server login=site-a-agent  token=site-b-agent  (cross-site)
  #2  ✔ form=site-b-server login=site-a-server token=site-a-agent  (cross-site)
  ...
  logins ok: 10/10  (spanning both sites: 10)
```

`form`, `login` and `token` name the HAProxy backend (k3s node) that answered
each request. The NodePort may forward to a Keycloak pod on the other node,
but always within the same site.

By hand in a browser: open <http://localhost:18080/admin> and log in as
admin / admin. Developer tools show `X-Served-By` alternating between sites
while the session stays valid.

## 5. Failover drill (`./lab.sh failover`)

`scripts/failover.sh`:

1. **Baseline**: 4 logins across both sites.
2. **Lose site-a**: `podman compose stop k3s-site-a-server k3s-site-a-agent`.
   This loses Keycloak, Infinispan and the control plane of site-a at once.
3. **Measure recovery**: repeat a login until one succeeds. Two things must
   happen:
   - HAProxy marks the site-a backends DOWN (2 failed checks × 3 s).
   - site-b's Infinispan stops trying to back up to site-a. When the site-a
     site masters drop off the GossipRouters, the bridge view changes and
     RELAY2 reports site-a as unreachable. The backups then fail fast instead
     of waiting for the timeout, and `takeOffline` marks site-a offline.
4. **Restore site-a**: `podman compose start ...`, then wait for its pods.
5. **Bring site-a back online in site-b**, then **push state** from site-b to
   site-a. This is the Keycloak guide's "bring site online" procedure:

   ```sh
   # in a site-b Infinispan pod
   # (LAYOUT=operator: the CA is at /etc/encrypt/keystore/ca.crt)
   curl --cacert /etc/encrypt/endpoint/ca.crt --digest -u keycloak:ispn-pass -X POST \
     'https://infinispan.keycloak.svc.cluster.local:11222/rest/v2/container/x-site/backups/site-a?action=bring-online'
   curl --cacert /etc/encrypt/endpoint/ca.crt --digest -u keycloak:ispn-pass -X POST \
     'https://infinispan.keycloak.svc.cluster.local:11222/rest/v2/container/x-site/backups/site-a?action=start-push-state'
   ```

6. **Baseline again** across both sites.

See the results section at the end of this file for measured numbers.

### Planned maintenance on one site

To take a site out cleanly, without errors for users:

1. Drain it from the LB. Using the HAProxy runtime API:
   ```sh
   podman compose exec haproxy sh -c 'echo "set server keycloak-sites/site-a-server state maint" | socat stdio /tmp/haproxy.sock'
   ```
   (repeat for `site-a-agent`), or comment the servers out and reload.
2. Take the backup offline in the **other** site's Infinispan:
   `...x-site/backups/site-a?action=take-offline`.
3. Do the maintenance.
4. Bring it back: `action=bring-online`, then `action=start-push-state`, then
   `state ready` in HAProxy.

## 5b. Layout A (in-cluster routers, `LAYOUT=in-cluster`)

The OpenShift-shaped variant: see ARCHITECTURE.md ("Layout A") and
OPENSHIFT.md.

```sh
LAYOUT=in-cluster ./lab.sh up       # starts `wan`, removes the external routers (certificates: as in every layout)
LAYOUT=in-cluster ./lab.sh deploy   # + TLS Secret, xsite-router chart, Infinispan TLS overlay
LAYOUT=in-cluster ./lab.sh verify
LAYOUT=in-cluster ./lab.sh failover
```

What `deploy` adds, per site:

1. Waits for k3s's bundled **Traefik** (the stand-in for the OpenShift
   router) to be rolled out. k3s installs it through HelmChart jobs after
   start-up.
2. Secret `xsite-tls`: `router.p12`, `transport.p12`, `truststore.p12` (from
   `.certs/`) and `password`.
3. `helm upgrade --install xsite-router charts/xsite-gossip-router -f values/<site>/gossip-router.yaml`.
   This creates the router Deployment (1 replica, TLS, client auth
   required), a ClusterIP Service on 7900, and an `IngressRouteTCP`
   `HostSNI(xsite-router-keycloak.apps.<site>.lab)` with TLS passthrough.
   On OpenShift, `expose.type: Route` creates a passthrough Route instead.
4. Infinispan with two extra values files:
   `values/layout-in-cluster/infinispan.yaml` (transport TLS realm, cert
   mount) and `values/<site>/infinispan-in-cluster.yaml` (tunnel hosts: the
   local Service and the peer's route host on 443).
5. If the Infinispan revision changed, Keycloak in that site restarts, so it
   registers its protobuf schema again (see TROUBLESHOOTING.md).

**Check:**

```
==> site-a: network reachability from a pod [layout: in-cluster]
  ✔ open    site-b route host (WAN path -> site-b ingress) (xsite-router-keycloak.apps.site-b.lab:443)
  ✔ blocked site-b server node :443 directly (10.10.2.100:443)
  ✔ blocked site-b API server (10.10.2.100:6443)
==> Layout A: TLS on the cross-site path
  ✔ site-a router: GossipRouter started in 1418 ms listening on 0.0.0.0:7900 (TLSv1.3/SunJSSE version 25)
  ✔ site-a/infinispan-0: ISPN080060: SSL Transport using realm 'transport'
```

Measured: all checks pass; 10/10 logins spanning both sites. After losing
site-a, logins worked again in **33 s**: routers close silent connections
after 30 s (`-expiry`), then `takeOffline` waits 10 s. Recovery: 6/6 logins
across both sites.

Switching back: `LAYOUT=external ./lab.sh up && LAYOUT=external ./lab.sh deploy`.
This removes the `wan` container and the in-cluster routers, starts the
external routers again, and deploys Infinispan without the cross-site TLS
(Hot Rod TLS stays on). Because
Infinispan is replaced as a whole, Keycloak restarts.

## 5c. Operators (`LAYOUT=operator`)

Layout A's shape, built by the upstream Infinispan and Keycloak Operators
(ARCHITECTURE.md, "LAYOUT=operator").

```sh
LAYOUT=operator ./lab.sh up        # the same containers as layout A (wan, no external routers)
LAYOUT=operator ./lab.sh deploy    # scripts/deploy-operator.sh
LAYOUT=operator ./lab.sh verify
LAYOUT=operator ./lab.sh failover
```

What `deploy` does, per site:

1. Secrets: the usual ones, plus `infinispan-operator-identities`
   (`identities.yaml`: the user Keycloak connects as), `keycloak-bootstrap-admin`
   (`username`/`password`), `keycloak-db` (now with `username`), and
   `xsite-tls`.
2. Removes the Helm releases `keycloak`, `xsite-router` and `infinispan`, if
   present, and waits until their StatefulSets are gone (same names).
3. **OLM** `v0.46.0` (`crds.yaml`, `olm.yaml` from the GitHub release). Then
   a `Subscription` to `infinispan` (channel `stable`) with `startingCSV:
   infinispan-operator.v2.5.19` and `installPlanApproval: Manual`. The script
   approves only that CSV's InstallPlan. Then it **deletes the OperatorHub.io
   `CatalogSource`**: its `opm` pod needs about 500 MiB per cluster, and the
   podman machine OOM-killed it. The installed operator keeps running.
4. **Keycloak Operator** 26.8.2: its four CRDs (it will not start if one it
   watches is missing) and `kubernetes.yml` in the `keycloak` namespace.
5. `Infinispan` + `IngressRouteTCP` → wait for `WellFormed` and the
   `infinispan-router` Deployment.
6. 4 × `Cache` → wait for `Ready`.
7. Wait until each site sees the other `online`.
8. `Keycloak` (site-a, then site-b) → wait for `Ready`. Plus the
   `keycloak-lb` NodePort Service for HAProxy.

**Check:**

```
==> LAYOUT=operator: operator-managed resources and TLS on the cross-site path
  ✔ site-a: Infinispan WellFormed
  ✔ site-a: Keycloak Ready
  ✔ site-a router (operator): GossipRouter started in 1337 ms listening on 0.0.0.0:7900 (TLSv1.3/SunJSSE version 25)
  ✔ site-a router: client certificates required
```

Measured: all checks pass, 10/10 logins across both sites, and failover
recovery in 31 s.

Inspect: `k site-a -n keycloak get infinispan,cache,keycloak`,
`k site-a -n operators get csv`, `k site-a -n keycloak logs deploy/infinispan-router`.

## 6. Day-2 operations

| Task | How |
|---|---|
| Scale Keycloak | `--set replicas=3` on the keycloakx release (per site) |
| Scale Infinispan | `--set deploy.replicas=3` on the infinispan release. Caches use `owners: 2`. |
| Upgrade Keycloak | Change `image.tag` (and the keycloakx chart version) in `values/keycloak-common.yaml`, then run `./lab.sh deploy`. Upgrade one site at a time. For a minor version, the Keycloak guide recommends taking the site out of the LB while it upgrades. |
| Upgrade Infinispan | Change `images.server`. Stay on 16.0.x ≥ 16.0.15, the stream Keycloak supports. A rolling upgrade keeps Keycloak's protobuf schema. Anything that replaces the whole cluster at once (for example switching TLS) loses it, and `./lab.sh deploy` then restarts Keycloak in that site (see TROUBLESHOOTING.md). |
| Switch layout | `LAYOUT=<external\|in-cluster> ./lab.sh up && LAYOUT=... ./lab.sh deploy` (or set `LAYOUT` in `.env`) |
| Status | `./lab.sh status` |
| Logs | `k site-a -n keycloak logs statefulset/keycloak`, `podman compose logs haproxy`. Routers: `podman compose logs gossip-router-1` (external) or `k site-a -n keycloak logs deploy/xsite-router` (layout A) |
| Infinispan CLI | `k site-a -n keycloak exec -it infinispan-0 -- /opt/infinispan/bin/cli.sh -c https://keycloak:ispn-pass@infinispan.keycloak.svc.cluster.local:11222 --trustall` (HTTPS since Hot Rod TLS; `--trustall` is acceptable for this in-pod call, use `-t <truststore>` elsewhere) then `site status --all-caches`, `describe` |

## 7. Tear down

```sh
./lab.sh down       # containers removed, volumes kept (k3s state, database)
./lab.sh up         # comes back with the same state
./lab.sh destroy    # everything removed, including volumes and .kube/
```

## Measured results (this lab, Apple-silicon Mac, podman machine 4 CPU / 11 GB)

All layouts side by side, and what each result means: [FINDINGS.md](FINDINGS.md).

| Step | Result |
|---|---|
| `./lab.sh up` | both clusters Ready in about 30 s (images cached) |
| `./lab.sh deploy` | about 6 min on the first run (image pulls), about 3 min after that |
| Isolation | each site reaches postgres and both routers; the other site's API server, nodes and NodePorts are blocked |
| Logins through the LB | 10/10; all 10 spanned both sites |
| Hot Rod TLS | every Keycloak connection `TLSv1.3` (4/4 per site, all layouts); plain HTTP to 11222 refused |
| Site-a lost, time to detect | GossipRouters drop site-a's members within 1 s; site-b's Infinispan logs `site(s) leaving: site-a` 1 s later; HAProxy marks site-a DOWN after about 6 s |
| Site-a lost, logins working again | **29 s** with `takeOffline.minWait: 10000`; **145 s** with `minWait: 60000`. Layout A: **33 s**. Operators: **31 s**. With Hot Rod TLS: **27 s** (external), **32 s** (operators). With Hot Rod TLS + HTTPS to Keycloak: **33 s** (external), **40 s** (operators) |
| During the outage | 5/5 logins served by site-b alone |
| Recovery | `bring-online` + `start-push-state` both HTTP 200; then 6/6 logins across both sites |

Notes:

- Most of the outage is the take-offline window. Until site-b takes site-a
  offline, the SYNC backup with `failurePolicy: FAIL` fails the write, so the
  login fails. Lowering `minWait` shortens the outage. The cost: a short
  network blip between the sites then also needs the manual bring-online +
  push-state procedure.
- Take-offline is tracked **per cache**. A cache that nothing wrote to during
  the outage (for example `work`) can still say `online`. The container-level
  `bring-online` call in step 5 covers every cache.
