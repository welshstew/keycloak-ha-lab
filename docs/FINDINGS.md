# Findings and test results

What this lab has shown, how each point was checked, and where it is
applied in the repo. Recorded 2026-12-09.

**Environment:** Apple-silicon Mac, podman machine (rootful) with 4 CPUs,
11 GiB RAM and 93 GiB disk. k3s v1.37.2, Keycloak 26.8.2, Infinispan 16.0.16,
Infinispan Helm chart 0.9.0, keycloakx chart 7.4.0, Infinispan Operator
2.5.19, Keycloak Operator 26.8.2, OLM v0.46.0.

- [Test results](#test-results)
- [Findings](#findings)
- [Corrections to earlier versions of this lab](#corrections-to-earlier-versions-of-this-lab)
- [Research results](#research-results)
- [Not tested yet](#not-tested-yet)

## Test results

`./lab.sh verify` runs the isolation checks, the per-cache cross-site
status, the layout-specific TLS checks, the Hot Rod TLS checks (the 11222
connector is TLS, plain HTTP is refused, and every connection from a Keycloak
pod uses TLS, as Infinispan's connection list reports it), the HTTPS checks
between the load balancer and Keycloak (each node's 30443 and 30090 answer
over TLS with the certificate checked, 30080 refuses plain HTTP, and
HAProxy's TLS health checks pass for all 4 backends), a REST write in site-a read back in
site-b, and 10 browser-style logins (authorization code + PKCE) through the
round-robin load balancer. `./lab.sh failover` stops both k3s nodes of
site-a, measures the time until logins work again, restores site-a, and runs
6 more logins.

| | External layout | Layout A (`in-cluster`) | Operators (`operator`) | OpenShift (`openshift/`) |
|---|---|---|---|---|
| Isolation | the other site's API server, nodes, NodePorts and postgres address blocked; both external routers open | the peer's route host on 443 open **only through `wan`**; the peer's nodes (even on 443), API server and NodePorts blocked | the same as layout A | not run |
| Cross-site status | 4/4 caches `online`, both directions | 4/4 `online` | 4/4 `online` | not run |
| TLS on the cross-site path | off | routers `TLSv1.3`, client certificates required; `ISPN080060` (transport TLS) in all 4 Infinispan pods | operator-created routers `TLSv1.3`, `-tls_client_auth need` | Infinispan overlay (password from `${env.XSITE_TLS_PASSWORD}`) tested on k3s: `ISPN080060` in all 4 pods, 10/10 logins |
| Logins through the LB | 10/10, all spanning both sites | 10/10, all spanning both sites | 10/10, all spanning both sites | not run |
| TLS between Keycloak and Infinispan (Hot Rod) | `ISPN080018 … https://0.0.0.0:11222, TLS`; plain HTTP refused; 4/4 Keycloak connections per site `TLSv1.3` `TLS_AES_256_GCM_SHA384` | the same, together with transport TLS | the same (operator `endpointEncryption: Secret`) | Secrets and values updated; not run |
| TLS between the load balancer and Keycloak | HAProxy re-encrypts: 4/4 backends `UP`, `L7OK` over TLS with the certificate verified; 30443/30090 HTTPS 200 on all 4 nodes; 30080 refused | the same | the same (operator `http.tlsSecret`) | Service-CA certificate + re-encrypt Routes rendered; not run |
| Site-a lost, logins working again | **29 s** (`takeOffline.minWait: 10000`), **145 s** (`minWait: 60000`); **27 s** with Hot Rod TLS; **33 s** with Hot Rod TLS + HTTPS | **33 s** | **31 s**; **32 s** with Hot Rod TLS; **40 s** with Hot Rod TLS + HTTPS | not run |
| During the outage | 5/5 logins, site-b alone | 5/5 | 5/5 | not run |
| After restoring site-a | bring-online + push-state HTTP 200, 6/6 logins | 6/6 | 6/6 | not run |
| Switching layouts | each switch (external → in-cluster → operator → external) followed by a full verify: pass | | | |
| Rendered manifests | | | | `openshift/deploy.sh render` for both sites: Routes, no fixed UID/fsGroup, peer route hosts in the tunnel hosts |

Detection timing (external layout): the GossipRouters dropped site-a's
members within 1 s; site-b's Infinispan logged `site(s) leaving: site-a` 1 s
later; HAProxy marked site-a DOWN after about 6 s. Most of the outage is the
`takeOffline` window: until site-b takes site-a offline, every SYNC backup
with `failurePolicy: FAIL` fails, and so does the login.

## Findings

### Cross-site link

1. **An OpenShift passthrough Route works for the cross-site link; NodePort
   is not needed.** The JGroups TUNNEL client connects by host name, so the
   JDK sends SNI, and an SNI-routing proxy can pick the router.
   *Checked:* a standalone podman test with an HAProxy that routes on SNI
   only (no default backend): the cross-site view formed and data
   replicated. Then layout A and `LAYOUT=operator` with Traefik
   `IngressRouteTCP` passthrough. The Infinispan Operator source does the same
   (`xsite.go` adds `<route host>[443]` to the tunnel hosts).
   *Applied:* `charts/xsite-gossip-router` (`expose.type: Route`),
   docs/OPENSHIFT.md.
2. **TLS is mandatory with a passthrough Route,** because the router reads
   the SNI from the TLS ClientHello. The router certificate must cover every
   name clients use: the Route host, and the Service names (`xsite-router…`
   for the chart, `infinispan-site…` for the operator).
   *Applied:* `scripts/gen-xsite-certs.sh` SANs.
3. **Routers do not federate.** Two site masters can only talk through a
   router they both use. So every site master connects to both routers, and
   a router Service must have exactly one replica.
   *Applied:* tunnel hosts list both routers; the chart pins `replicas: 1`.
4. **Dead-peer detection needs router settings.** When a whole site
   disappears behind a WAN path and an ingress, no FIN or RST reaches the
   surviving router. `-expiry 30000 -reaper_interval 5000 -suspect true`
   (TUNNEL heartbeats every 10 s) closes silent connections and tells the
   other members. The operator sets the same through `heartbeats` and
   `suspectEvents`.
5. **`takeOffline.minWait` sets the outage length.** 60000 gave 145 s of
   failed logins, 10000 gave 29 s. The cost of a short value: a brief network
   blip also takes the peer offline, and someone must run bring-online +
   push-state. Take-offline is tracked **per cache**, so check the
   container-level status (`/rest/v2/container/x-site/backups`), not one
   cache.
6. **A backup taken offline never comes back by itself.** Deploys now bring
   offline backups online once the bridge is up (`wait_xsite_online` in
   `scripts/lib.sh`).
7. **Bringing a site online too early undoes itself.** After a node restart,
   `kubectl rollout status` returns at once (the pods restart in place, so
   there is no new revision). A bring-online while site-a's pods were still
   restarting made a write fail, `takeOffline` took
   `authenticationSessions` offline again, and 4 of 10 logins failed with
   `expired_code`. `scripts/failover.sh` now waits until all pods have been
   Ready for 3 checks in a row, checks the status of all caches, and retries.

### Keycloak

8. **With the `multi-site` feature, Keycloak 26.8 does not cluster at all.**
   It turns JGroups off; its embedded caches (realms, users, keys) are local
   to each pod, and invalidations go through the external Infinispan's
   replicated `work` cache. *Checked:* Keycloak source
   (`DefaultCacheEmbeddedConfigProviderFactory.configureMultiSite`: "Disable
   JGroups, not required when the data is stored in the Remote Cache"), and
   no `ISPN000078` (JGroups channel start) in the Keycloak logs of the
   external layout after the settings were removed. All three lab layouts
   pass verify and failover without them. So no discovery settings are needed, and the shared
   database cannot pull the sites' pods into one cluster.
9. **Without `multi-site`, a shared database across unreachable sites
   breaks.** The default `jdbc-ping` stack discovers peers through the
   database. With one cluster name, the other site looks like a split brain
   and nodes in the "losing" partition are told not to serve; with two names,
   Keycloak reports `MULTIPLE_CLUSTERS` unless the v2 `stateless` feature is
   on (source: `KEYCLOAK_JDBC_PING2`). Relevant only if `multi-site` is ever
   turned off by mistake (TROUBLESHOOTING.md).
10. **Replacing a whole Infinispan cluster loses Keycloak's protobuf
    schema.** Keycloak registers it only when it starts. After a non-rolling
    change (for example switching transport TLS), logins fail with
    `ISPN028022: The declared indexed type … is not known` until Keycloak
    restarts. *Applied:* the deploy scripts restart Keycloak when the
    Infinispan StatefulSet revision changes.

### Infinispan configuration

11. **YAML quirks of the Infinispan server config** (all found by failed
    starts):
    - the transport's security realm must be written with the full
      namespace URI: `"urn:infinispan:server:16.0:security-realm": transport`
      (`securityRealm` and `server:securityRealm` are rejected);
    - JGroups stacks need the map form `stacks: <name>: stack: {…}`;
    - `remoteSites.remoteSite` must be a single map (a list fails);
    - Helm replaces lists, so overriding `securityRealms` must repeat the
      chart's default realms.
12. **The server config expands `${env.VAR}`.** *Checked:* a standalone
    16.0.16 container with `cacheContainer.name: "${env.CC_NAME}"` (the
    REST API showed the value), then the OpenShift overlay on k3s with the
    keystore passwords as `${env.XSITE_TLS_PASSWORD}` from the Secret.
    *Applied:* `openshift/values/infinispan.yaml` keeps passwords out of the
    values.
13. **Infinispan 16.0.15 or later** is required by Keycloak 26.8's
    multi-site guide. The REST API wants DIGEST auth with the chart's default
    realm (BASIC returns 403).

### Helm charts on OpenShift

14. **`{}` does not remove chart defaults; `null` does.** Helm merges maps,
    so `podSecurityContext: {}` keeps keycloakx's `fsGroup: 1000` and
    `runAsUser: 1000`, which `restricted-v2` rejects. `fsGroup: null` and
    `runAsUser: null` delete them. *Checked:* `helm template`.
15. **The keycloakx chart's Route cannot carry a certificate,** and a global
    host name is not covered by the `*.apps` default certificate. *Applied:*
    a Route in `extraManifests` with an optional certificate.

### Operators (`LAYOUT=operator`)

16. **Keycloak Operator 26.8.2 needs all four CRDs** of its release
    (`keycloaks`, `keycloakrealmimports`, `keycloakoidcclients`,
    `keycloaksamlclients`). With only the first two it crash-loops
    (`listSyncAndWatch failed … keycloakoidcclients … Not Found`).
17. **Infinispan Operator 2.5.19 serves `Cache` as `v2alpha1` only.** The
    Keycloak guide's `v2beta1` needs a newer operator.
18. **The Infinispan Operator works with a static peer URL and a ClusterIP
    router.** `expose.type: ClusterIP` + `locations[].url:
    infinispan+xsite://<peer route host>:443` gives site masters
    `infinispan-site:7900` and the peer's host on 443, without access to the
    peer's API server. It has no Ingress option (only ClusterIP, NodePort,
    LoadBalancer and, on OpenShift, Route), so the lab adds the Traefik route
    by hand. One Secret can hold all three stores (per-store `filename` and
    `alias`, shared `password` key).
19. **Of the JGroups traffic, the operator encrypts only the cross-site
    path.** Layout A's `transport` realm also encrypts the local Infinispan
    cluster. (Hot Rod TLS is separate: see findings 26–31.)
20. **Waiting on operator resources needs care.** Right after an apply,
    `kubectl wait --for=condition=Ready` on `Keycloak` can see the previous
    version's status; wait for `status.observedGeneration ==
    metadata.generation` first. `Infinispan` has no `observedGeneration`, so
    wait for `WellFormed` and the StatefulSet rollout.
21. **OLM's `installPlanApproval: Manual` also applies to the first
    install.** The script approves only the pinned CSV's InstallPlan.
22. **The OperatorHub.io catalog server is memory-heavy.** Its `opm` pod
    used about 500 MiB per cluster. The podman machine OOM-killed it, and
    site-a's control plane went `NotReady` for a while. The installed
    operator does not need it, so the lab deletes the `CatalogSource` after
    install (re-create it to upgrade).

### Lab infrastructure

23. **k3s's Traefik is installed asynchronously.** Right after start-up,
    `IngressRouteTCP` may not exist yet ("no matches for kind"). The deploy
    waits for the Traefik Deployment.
24. **HAProxy (as non-root) cannot bind 443** without
    `net.ipv4.ip_unprivileged_port_start=0` (the `wan` container).
25. **k3s nodes need a persistent `/etc/rancher/node`.** A recreated agent
    otherwise gets "Node password rejected". Kubelet `eviction-hard` at 1 GiB
    avoids early DiskPressure evictions on the podman machine's disk.

### Hot Rod TLS (Keycloak → Infinispan)

26. **One certificate with the Service names covers every pod.** Keycloak
    26.8.2 sends `cache-remote-host` as the SNI name, and the Hot Rod client
    (16.0.15) checks host names by default. It checks the **SNI name**, also
    for the direct connections to pod IPs that it learns from the cluster
    topology: the TLS engine is created with the SNI name as its peer host.
    *Checked:* the sources (`DefaultCacheRemoteConfigProviderFactory`,
    `SslConfigurationBuilder`, `ChannelInitializer`), then 4/4 TLS
    connections per site with a certificate that names only
    `infinispan[.keycloak[.svc[.cluster.local]]]`.
27. **TLS on 11222 covers REST too.** Hot Rod and REST share the single-port
    connector, so the scripts, the probes and the CLI need HTTPS. The chart
    switches its probes to HTTPS by itself when the `default` realm has a
    server identity. Metrics (11223) stay plain HTTP.
28. **Keycloak trusts the OpenShift service CA by itself**
    (`truststore-kubernetes-enabled`, default `true`, adds
    `service-ca.crt`). And on OpenShift, the Infinispan Operator uses the
    service CA for the endpoint **by default** when `endpointEncryption` sets
    no source. So the lab manifest's earlier `endpointEncryption: {type:
    None}` would have turned off TLS that OpenShift gives for free. Checked
    in the operator source (`ApplyEndpointEncryptionSettings`) and the
    Keycloak guide.
29. **Restarting Keycloak before upgrading it can block the rollout.** The
    deploy restarted Keycloak (to re-register its schema) before the Helm
    upgrade. The restarted pod still had TLS off, could not connect to the
    now-TLS Infinispan, and crash-looped. A StatefulSet does not replace a
    broken pod during a rolling update, so site-b never got the new
    settings. Now the deploy upgrades first and restarts only if the
    upgrade did not roll Keycloak.
30. **A backup can go offline while TLS is switched on.** During the
    Infinispan rollout, writes from Keycloak still on the old setting fail,
    and `takeOffline` took `work` offline. The deploy's `wait_xsite_online`
    brought it back.
31. **The lab is short of memory.** With two clusters of Keycloak and
    Infinispan, plus other workloads in the same podman machine, a Keycloak
    pod failed its startup probe and was restarted (exit 143), with about
    700 MiB free. The idle OLM and operators used about 0.3 GiB per cluster.
    Helm deploys now scale them to zero (`operators_idle`).

### HTTPS between the load balancer and Keycloak

32. **HAProxy needs `check-ssl` when the health check uses another port.**
    With `ssl` on the server and `check port 30090`, HAProxy sent the check
    as plain HTTP to Keycloak's (now HTTPS) management port. All 4 backends
    went `DOWN` with `Socket error`, and every request got 503, although
    Keycloak served HTTPS correctly. *Checked:* a separate debug HAProxy with
    `option log-health-checks`. `ssl` alone fails, `ssl … check-ssl` passes,
    and traffic through that server returns 200 with the certificate
    verified.
33. **The management port follows HTTPS by default**
    (`http-management-scheme=inherited`), so probes and LB health checks
    must use HTTPS too. The keycloakx chart does this with
    `http.internalScheme: HTTPS`; the Keycloak Operator does it by itself.
34. **One `kubernetes.io/tls` Secret works for every installer.** keycloakx
    (`KC_HTTPS_CERTIFICATE_FILE/KEY_FILE`), the Keycloak Operator
    (`http.tlsSecret`), and the OpenShift service CA (which writes that
    format) all use it. The operator also takes `http.annotations` for its
    Service, so the service-CA annotation needs no change to a resource it
    owns. `keytool` cannot write a PEM key, so the lab exports it with a
    few lines of Java in the Infinispan image (no `openssl` needed).
35. **A load balancer that connects to IPs must be told the name to check.**
    HAProxy reaches NodePorts by IP, so `verifyhost keycloak.keycloak.svc`
    (and the same name as SNI) gives it a name to check, and the certificate
    carries it.

### Load and failure tests

Details, numbers and the runs: [LOAD-AND-FAILURE-TESTS.md](LOAD-AND-FAILURE-TESTS.md).

36. **Infinispan takes a site offline by itself, but never brings it back.**
    With `takeOffline: afterFailures 3, minWait 10000`, any x-site
    interruption longer than about 10 s left a backup offline (fully or for
    some caches: status `mixed`) until a bring-online + push-state. It
    happened after a link cut, a site loss, an Infinispan pod crash
    (operator layout, twice) and overload.
37. **A split + per-request round-robin = no logins.** A login uses both
    sites; with `authenticationSessions` not replicated, the second site
    does not know the session and shows the form again (HTTP 200, not 302).
    Link cut: >99% failed in every layout, also for 120 s after the link was
    back. Fencing site-a in HAProxy 15 s after the cut: failures only in
    those 15–23 s.
38. **A returning site must not serve before bring-online + push-state.**
    Back by itself, site-a re-entered HAProxy when `/health/ready` passed
    (about 80 s), and about half of all logins failed. Held out until the
    state push: no failures. Planned maintenance (drain, take offline,
    stop): zero failures in all layouts.
39. **The operator layout collapses at 10+ logins/s on this laptop**
    (8/s once), the Helm layouts do not at 12/s. Overload → x-site timeouts
    → backups offline → split; and the Keycloak Operator's 1 s liveness
    timeout (not settable in the CR) restarts busy pods. Raising the
    `failureThreshold` did not help.

## Corrections to earlier versions of this lab

- **Keycloak discovery:** earlier versions set the `kubernetes` cache stack
  with a DNS_PING query "so that pods do not cluster across sites through the
  shared database". With `multi-site` that is unnecessary (finding 8). The
  settings are removed from `values/keycloak-common.yaml`, and all layouts
  were re-tested without them.
- **keycloakx security context on OpenShift:** docs/OPENSHIFT.md first
  suggested `{}`; that keeps the defaults (finding 14). It now says `null`.

## Research results

- **No existing Helm chart deploys a standalone GossipRouter.** Searched:
  Artifact Hub (`gossip-router`, `gossiprouter`, `jgroups`), the official
  Infinispan chart (0.9.0 and `main`: no router support), softonic
  `infinispan` (Infinispan 13, no cross-site), `rhbk-datagrid` (single-site
  sample), keycloak-benchmark's `ispn-helm` (renders an `Infinispan` CR, so
  the operator creates the router; not published), and Docker Hub
  (`belaban/gossiprouter`, last updated 2020, too old for Infinispan 16's
  JGroups). A Red Hat Developers article (July 2026) mentions Helm only to
  customise the Data Grid StatefulSet. Hence `charts/xsite-gossip-router`.
- **The operators have open-source upstreams** with the same APIs as the Red
  Hat builds: the Infinispan Operator (Apache 2.0; 2.5.19 lists 16.0.16 as an
  operand) for the Data Grid Operator, and the Keycloak Operator for the Red
  Hat build of Keycloak Operator. Both run on plain Kubernetes: the Keycloak
  Operator from plain manifests, and the Infinispan Operator through OLM (or
  kustomize, which also needs cert-manager for its webhooks).
- **Keycloak 26.8 documents a multi-site design without external
  Infinispan** ("multi-cluster v2"): sessions in a synchronously replicated
  database, cross-site invalidation through a database outbox (polled every
  100 ms, `stateless` feature), a global LB checking `/lb-check`. It needs one
  region (commit latency under 10 ms), synchronized clocks, and is tested
  upstream on two ROSA clusters with Aurora. See docs/OPENSHIFT.md.
- **Chart choice** (earlier): Bitnami's Keycloak chart was stuck at 26.3.3
  with images moved to a paid catalogue; codecentric/keycloakx 7.4.0 ships
  26.8.2. See ARCHITECTURE.md, "Why these Helm charts".

## Not tested yet

- **A real OpenShift pair.** `openshift/` is rendered and its Infinispan
  overlay is tested on k3s, but Routes, `restricted-v2` SCC admission, the
  NetworkPolicies, router reloads during operation, and a global load
  balancer have not run on OpenShift.
- **The Data Grid and RHBK Operators** (the Red Hat builds), and newer
  upstream operator versions (`Cache` `v2beta1`).
- **An automated fence** (alert on x-site status → take a site out of the
  load balancer). The load tests fenced by hand.
- **HTTPS between clients and the lab's HAProxy**: still plain HTTP
  (`http://localhost:18080`). The hop from HAProxy to Keycloak is HTTPS and
  tested.
- **OpenShift re-encrypt Routes with the service-CA certificate**: rendered,
  not run.
- **Hot Rod TLS with the OpenShift service CA** (the default there with the
  operator): documented from the sources, not run.
- **Load and long-running behaviour:** only functional tests and one site
  failure per layout. No load test, no long-lived connection test through
  Traefik or the OpenShift router, and no partial failures (one node, one
  router, the WAN path only).
- **Database HA:** PostgreSQL is a single container in the lab.
