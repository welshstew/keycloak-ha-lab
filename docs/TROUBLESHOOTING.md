# Troubleshooting

Problems hit while building this lab, and how to fix them.

## Pods `Evicted` / `Pending`: "The node had condition: [DiskPressure]"

**Cause.** By default the kubelet evicts pods when free disk falls below a
percentage threshold. Inside podman, the "disk" is the podman machine's VM
disk, which other projects' images fill up as well.

**Fixed in compose.yaml.** Each k3s node runs with
`--kubelet-arg=eviction-hard=nodefs.available<1Gi,imagefs.available<1Gi`.

**If it still happens:**

```sh
podman machine ssh df -h /          # free space in the VM
podman system df                    # what is using it
podman image prune                  # dangling layers only
podman image prune -a               # every image no container uses (they get re-pulled)
```

Do **not** run `podman volume prune` or `podman system prune --volumes`
unless you mean it. They delete the data volumes of stopped projects.

Pods that were evicted do not come back by themselves:
`k <site> -n keycloak delete pod --all`, then run `./lab.sh deploy` again.

## Agent `NotReady`: "Node password rejected, duplicate hostname"

**Cause.** k3s keeps each node's password in `/etc/rancher/node/password`.
If the container is *recreated* (for example after `compose.yaml` changes)
without that file, the server rejects the node, because its stored password
no longer matches.

**Fixed in compose.yaml.** `/etc/rancher/node` is a named volume for every
k3s container.

**If it still happens:**

```sh
podman compose exec toolbox kubectl --kubeconfig .kube/site-a/config \
  -n kube-system delete secret site-a-agent.node-password.k3s
```

The agent re-registers within a few seconds.

## `bind: address already in use` on `podman compose up`

Another container already uses a host port. Set `LB_HTTP_PORT` /
`LB_STATS_PORT` in `.env`, then run `./lab.sh up` and `./lab.sh deploy` (the
deploy passes the port into `KC_HOSTNAME`).

## Cross-site status not `online`

External layout below. For layout A, see "Layout A: cross-site view does not
form" further down.

```sh
podman compose logs gossip-router-1 gossip-router-2   # "added ... to group xsite" from BOTH sites?
k site-a -n keycloak logs infinispan-0 | grep -E 'RELAY2|XSITE'
```

- No registrations from a site: the pods cannot reach `10.10.X.21:7900`.
  Run `./lab.sh verify`, whose isolation step tests exactly this.
- `Unexpected element 'stacks'` / `'relay.RELAY2'` at startup: the JGroups
  YAML is malformed. `remoteSite` must be a single map, not a list (see
  ARCHITECTURE.md).
- A site shows `offline` after an outage: it was taken offline and does not
  come back by itself. Bring it online and push state (RUNBOOK §5).

## Keycloak pods in different sites try to cluster with each other

This should not happen: with the `multi-site` feature, Keycloak 26.8 does not
start JGroups at all. If you see JGroups views, `MERGE` warnings, or
`Split-brain detected … cache-embedded-cluster-name` messages, the
`multi-site` feature is not active (check `KC_FEATURES` or the `Keycloak`
resource's `features.enabled`). Without it, Keycloak clusters through the
shared database (`jdbc-ping`) across both sites.

## Logins fail with HTTP 500: "ISPN028022: The declared indexed type 'keycloak.RootAuthenticationSessionEntity' is not known"

**Cause.** Keycloak registers its protobuf schema with Infinispan when
Keycloak starts. Infinispan keeps it in an internal replicated cache, which
survives a *rolling* restart. If the whole Infinispan cluster of a site is
replaced at once, the schema is lost and Keycloak's indexed caches
(`authenticationSessions`, `loginFailures`) reject its requests. Ways this
happens:

- switching transport TLS on or off (for example changing `LAYOUT`). TLS and
  plain nodes cannot form one cluster, so the new pods start a fresh one
- deleting all Infinispan pods, or a full site restart where Keycloak comes
  up before Infinispan

**Fix.** Restart Keycloak in that site:
`k <site> -n keycloak rollout restart statefulset/keycloak`.
`scripts/deploy.sh` does this by itself when the Infinispan StatefulSet
revision changes.

## Layout A: cross-site view does not form

```sh
k site-a -n keycloak logs deploy/xsite-router          # "listening on 0.0.0.0:7900 (TLSv1.3...)", then "added ... to group xsite" from BOTH sites
k site-a -n keycloak logs infinispan-0 | grep -E 'ISPN080060|RELAY2|XSITE|SSL'
podman compose logs wan                                 # connections forwarded to the peer ingress?
```

- `deploy.sh` fails with `no matches for kind "IngressRouteTCP"`: k3s had not
  finished installing Traefik. The script now waits for it. Run it again.
- No `ISPN080060: SSL Transport using realm 'transport'`: the transport realm
  is not applied. Check the key
  `"urn:infinispan:server:16.0:security-realm"` (see ARCHITECTURE.md).
- Handshake errors in the router log: the client certificate is not signed by
  the CA in the router's truststore. Regenerate with `rm -rf .certs` and run
  `./lab.sh up` and `./lab.sh deploy` again.
- The peer route host does not resolve from a pod: the `wan` container is not
  running (`LAYOUT` not set to `in-cluster` for `./lab.sh up`).

## HTTPS between the load balancer and Keycloak

Keycloak serves HTTPS only (8443, management 9000). HAProxy connects to
NodePort 30443 and checks `/health/ready` on 30090, both over TLS, checking
the certificate against the lab CA and the name `keycloak.keycloak.svc`.

- **All HAProxy backends `DOWN`, reason `Socket error` (stats: `SOCKERR`),
  every login gets 503.** The health check is sent as plain HTTP to the
  HTTPS management port. With a separate check `port`, HAProxy does not
  apply the server's `ssl` to the check, so `check-ssl` must be set
  explicitly (it is in `config/haproxy/haproxy.cfg`). Found with a separate
  debug HAProxy and `option log-health-checks`: `ssl` alone fails,
  `ssl … check-ssl` passes.
- **Is Keycloak itself fine?** From the toolbox:
  `curl --cacert /work/.certs/ca.crt --resolve keycloak.keycloak.svc:30443:10.10.1.100 https://keycloak.keycloak.svc:30443/realms/master`
  (200), and the same on 30090 with `/health/ready`. `verify.sh` runs this
  for all 4 nodes, and also checks that plain HTTP on 30080 is refused.
- **A backend fails with a Layer 6 error (`L6RSP`, handshake errors)**: the
  certificate does not match. HAProxy checks the CA (`ca-file`) and the name
  (`verifyhost keycloak.keycloak.svc`). After regenerating `.certs/`,
  recreate the `keycloak-tls` Secret (`./lab.sh deploy`), restart Keycloak,
  and restart HAProxy (it reads `ca.crt` at start).
- **On OpenShift: `Application is not available` from the router.** With
  `reencrypt`, the router must trust Keycloak's certificate. With the
  service CA (the default here), check that the `keycloak-tls` Secret exists
  (`oc get secret keycloak-tls`). The annotation on `keycloak-http` creates
  it. With your own certificate, set `destinationCACertificate` on the
  Routes.

## Hot Rod TLS (Keycloak → Infinispan, and Infinispan's REST API)

Port 11222 serves Hot Rod and REST on one TLS connector. The Infinispan log
shows `ISPN080018: Connector SinglePort [binding=default,
address=https://0.0.0.0:11222, TLS ,routes=REST/HotRod]`.

- **`curl http://localhost:11222/…` returns nothing (curl exit 52, HTTP
  `000`).** Expected: plain HTTP is refused. Use HTTPS, as `ispn_curl` in
  `scripts/lib.sh` does.
- **`curl: (60) SSL: no alternative certificate subject name matches target
  hostname 'localhost'`.** The certificate names the Service, not
  `localhost`. Call the Service name, either through DNS or pinned to the pod
  with `--resolve infinispan.keycloak.svc.cluster.local:11222:127.0.0.1`.
- **`curl: (60) SSL certificate problem: self-signed certificate in
  certificate chain`.** Pass the lab CA: `--cacert /etc/encrypt/endpoint/ca.crt`
  (Helm layouts) or `/etc/encrypt/keystore/ca.crt` (`LAYOUT=operator`).
- **Keycloak cannot connect after you change the certificate or the CA.**
  Check three things. The Secret `infinispan-ca` must hold the CA that signed
  `infinispan-endpoint-tls`. Keycloak reads its trust store at start-up, so
  restart Keycloak after changing the CA. And the certificate must name
  `cache-remote-host` (`infinispan.keycloak.svc.cluster.local`): the client
  checks that name for every connection, including the ones to pod IPs.
- **What is actually encrypted?**
  `ispn_curl site-a "/rest/v2/server/connections?global=true"` lists every
  client connection with `ssl-protocol` and `ssl-cipher-suite`. `verify.sh`
  checks that every connection from a Keycloak pod uses TLS.
- **A backup goes `offline` while TLS is switched on or off.** Infinispan
  rolls to the new endpoint while Keycloak still uses the old setting, so
  writes fail for a short time. The deploy brings the backups online again
  (`wait_xsite_online`).

## LAYOUT=operator problems

- **`keycloak-operator` in `CrashLoopBackOff`, log: `listSyncAndWatch failed
  for k8s.keycloak.org/v2alpha1/…/keycloakoidcclients … Not Found`.** The
  26.8 operator also watches `KeycloakOIDCClient` and `KeycloakSAMLClient`.
  Install all four CRDs of the release, not only `keycloaks` and
  `keycloakrealmimports`. `deploy-operator.sh` does.
- **`no matches for kind "Cache" in version "infinispan.org/v2beta1"`.**
  Operator 2.5.x serves `Cache` as `v2alpha1` only. The Keycloak guide's
  `v2beta1` needs a newer operator. Check with
  `k site-a get crd caches.infinispan.org -o jsonpath='{.spec.versions[*].name}'`.
- **A site's nodes go `NotReady`, API calls time out, `dmesg` shows `Out of
  memory: Killed process … (opm)`.** The OperatorHub.io catalog server.
  `deploy-operator.sh` removes the CatalogSource once the operator is
  installed. To upgrade the operator later, re-apply `olm.yaml` (it
  re-creates the CatalogSource) and approve the new InstallPlan.
- **Logins fail with `expired_code` after a failover drill, and
  `…/container/x-site/backups` in site-b shows `mixed` with
  `authenticationSessions` offline.** A backup went offline again because
  the bring-online ran while site-a's pods were still restarting.
  `failover.sh` now waits until all site-a pods have been Ready for 3 checks
  in a row, then checks the **container-level** status (all caches) and
  retries. By hand: run bring-online and start-push-state again in site-b.

## Infinispan REST returns 403 "BASIC is not supported"

The default realm uses DIGEST. Use `curl --digest -u user:pass`.

## Keycloak login fails only when the requests hit different sites

Run `scripts/login-test.sh` in the toolbox. If logins that stay in one site
pass and cross-site ones fail, the caches are not replicating. Check the
cross-site status of `authenticationSessions` and `actionTokens` in both
sites.
