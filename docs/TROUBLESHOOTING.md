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

The symptoms are JGroups timeouts or `MERGE` warnings, and `Suspected
member` messages naming pod IPs from the other site. Make sure the chart is
not using `jdbc-ping`: `cache.stack: custom` and `KC_CACHE_STACK=kubernetes`
must both be set (see ARCHITECTURE.md, "Keycloak").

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

## Infinispan REST returns 403 "BASIC is not supported"

The default realm uses DIGEST. Use `curl --digest -u user:pass`.

## Keycloak login fails only when the requests hit different sites

Run `scripts/login-test.sh` in the toolbox. If logins that stay in one site
pass and cross-site ones fail, the caches are not replicating. Check the
cross-site status of `authenticationSessions` and `actionTokens` in both
sites.
