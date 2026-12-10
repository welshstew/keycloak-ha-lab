# Load and failure tests

Results of the load and fault-injection runs of 2026-12-09/10. The tests
cover the three layouts (`external`, `in-cluster` = layout A, `operator`),
with Hot Rod TLS and HTTPS between the load balancer and Keycloak on. All
runs were on one laptop (podman machine, 11 GiB shared with other
workloads). The absolute numbers say little about production capacity; the
failure *behaviour* is the result.

Raw data per run is in `results/20261209/<layout>/<scenario>/`:
`result.txt` (summary), `timeline.txt` (10 s buckets), `events.txt`
(what was done when), `result.json`, `summary.json`. The k6 CSV files are
not in git.

## Short version

| | Partial failures (a pod, a node, a router) | Whole site lost | Sites cannot reach each other |
|---|---|---|---|
| What users saw | Nothing in most runs: 0 or 1 failed logins in 1,080 | 6–16 s of failures, then site-b alone serves 100% | **Complete outage** in every layout, and it **continued after the link came back** |
| With the multi-site practice (fence a site in the LB, bring the backup online + push state before the site serves again) | – | Same 6–16 s; the return is clean | 15–23 s of failures (the time to fence), then 100% |

One mechanism causes nearly all the failures seen:

1. Infinispan backups are `SYNC` with `takeOffline: afterFailures 3, minWait
   10000`. Any x-site interruption longer than about 10 s makes a site take
   the other site **offline** for some or all caches. This is by design.
2. **Nothing brings it online again.** It stays offline after the cause is
   gone, until someone runs bring-online + push-state (`loadtest/heal.sh`
   does it in these tests).
3. The lab's HAProxy round-robins **every request** over both sites. A
   login is 4–5 requests (form, credentials, token, refresh, logout), so it
   almost always uses both sites. When `authenticationSessions` is not
   replicated, the site that receives the credentials does not know the
   session that the other site started: Keycloak shows the login form again
   (HTTP 200 instead of 302), and the login fails.

Keycloak's multi-site guide describes the same: when the sites lose their
connection, *"One of the sites needs to be taken offline in the loadbalancer
until the connection is restored and the data is re-synchronized between the
two sites"* ([Concepts for multi-cluster
deployments](https://www.keycloak.org/high-availability/multi-cluster/concepts)).
The lab's HAProxy does not do this by itself; the `-fenced` and `-rejoin`
runs below do it by hand and show that it works.

## How the tests ran

- **Load:** k6 2.4.0 (`loadtest/login.js`) in a container on site-a's network,
  through HAProxy (`localhost:18080`). One iteration = a full OIDC
  authorization-code login with PKCE: form → credentials → token exchange →
  refresh → logout, with 100 test users in the realm `loadtest`
  (`loadtest/setup-realm.sh`). Constant arrival rate; an iteration counts as
  failed if any step fails.
- **Capacity:** 120 s at each of 2, 4, 8 and 12 logins/s.
- **Faults:** 3 logins/s for 60 s, fault for 180 s, restore, 120 s more.
  Always site-a is hurt. After each run, `loadtest/heal.sh` brings the lab
  back (pods stable, x-site online + state pushed, 6 test logins) and
  records what it had to do.
- **Commands:** `loadtest/run.sh capacity|fault <scenario>|all`,
  `loadtest/suite.sh` for all layouts unattended.

## Capacity

Login = all 5 requests. 120 s per rate.

| logins/s | External: ok, p50 / p95 | Layout A: ok, p50 / p95 | Operators: ok, p50 / p95 |
|---|---|---|---|
| 2 | 100%, 103 / 447 ms | 100%, 180 / 1,777 ms | 100%, 198 / 2,105 ms |
| 4 | 100%, 94 / 416 ms | 100%, 123 / 1,167 ms | 100%, 128 / 909 ms |
| 8 | 100%, 84 / 559 ms | 100%, 107 / 1,195 ms | 100%, 162 / 1,448 ms |
| 12 | 100%, 130 / 2,141 ms | 99.9%, 371 / 7,558 ms (51 not started in time) | **17.6%**, 11 s / 18 s |
| 10 (repeat) | – | – | **29.2%** (and 22.4% in a third run) |

- All layouts use the same pod sizes. The laptop's CPU is the limit; the
  external layout keeps Infinispan's routers outside k3s, so it has the
  most CPU left for Keycloak.
- **The operator layout collapses at 10 logins/s or more** (three runs; one
  further run after a fresh deploy collapsed at 8/s). The chain, as seen in
  the monitor (`results/20261209/operator-capacity-monitor.txt`):
  1. CPU saturates, and synchronous x-site writes pass their 4.5 s timeout.
  2. Infinispan takes `authenticationSessions` (and `actionTokens`) offline
     towards the other site. The other caches stay online, so the status is
     `mixed`.
  3. Round-robin logins fail as described above, and keep failing after the
     load stops, until bring-online.
  4. Keycloak's liveness probe also fails. The Keycloak Operator sets
     `timeoutSeconds: 1`, and the CR cannot change it (keycloakx: 5 s). So
     the kubelet restarts busy pods (`exit 143`, events: `Liveness probe
     failed … Client.Timeout exceeded`), which removes capacity. Raising the
     liveness `failureThreshold` to 10 (the CR allows that) did **not**
     help: a run with it collapsed the same way, so the change was not kept.
- *Not found:* why the operator layout saturates earlier than layout A
  with the same pod sizes. Candidates: the operator pods and the separate
  router pods use CPU, and the operators set other JVM options. Not
  measured.

## Faults

3 logins/s; about 1,080 logins per run (180 before, 540 during, 360 after).
"Failed" = failed logins in the whole run. "Gap" = the longest time with no
successful login after the fault.

| Scenario | External | Layout A | Operators |
|---|---|---|---|
| `kc-pod`: kill a Keycloak pod | 0 failed, gap 2 s | 0, gap 2 s | 0, gap 1 s |
| `ispn-pod`: kill an Infinispan pod | 0, gap 1 s | 1 (repeat: 4), gap 1–2 s | **818** (repeat: **439**); **not recovered** until bring-online |
| `node`: stop a k3s node for 180 s | 1, gap 3 s | 0, gap 2 s | 1, gap 2 s |
| `router`: lose an x-site router | 0 | 0 | 0 |
| `link`: sites cannot reach each other | **886**: outage from +10 s, **continued after the link came back** | **861**, the same | **860**, the same |
| `link-fenced`: same, site-a fenced in HAProxy 15 s after the cut | 46, gap 18 s | 59, gap 23 s | 41, gap 17 s |
| `site`: lose site-a (both nodes) | 97: 12 s at the loss; **~50% failures again once site-a served** | 76: 7 s; again after its return | 26: 7 s (site-a's Keycloak was not back before the run ended) |
| `site-rejoin`: same, site-a held out of HAProxy until bring-online + push-state | 21, gap 10 s | 25, gap 6 s | 38, gap 9 s |
| `site-planned`: drain site-a, take it offline in site-b, stop it | **0** | **0** | **0** |

### Partial failures

- **A Keycloak pod, a k3s node, an x-site router:** users see nothing or
  almost nothing. HAProxy health checks (3 s, `fall 2`) remove the lost
  Keycloak, the other pod and site serve, and the StatefulSet or the node
  return brings back capacity. Latency stays the same.
- **An Infinispan pod:** fine in the Helm layouts (0–4 failures). In the
  operator layout it tripped `takeOffline` both times: site-b took
  `authenticationSessions` and `actionTokens` offline towards site-a (monitor:
  `results/20261209/operator-ispn-pod-monitor.txt`). Site-a's pod was back
  in about 45 s, but from then on about half (repeat) to all (first run) of the logins failed until bring-online. The
  Helm layouts were close to the same limit (4 failures in 14 s in the
  repeat run); the operator layout was over it. So **one pod crash can
  become a site split** when the x-site interruption takes longer than
  `minWait`.

### Whole-site failures

- **Losing a site** costs 6–16 s of failures: HAProxy needs 2 failed checks
  (about 6 s), and site-b's writes to site-a wait for the x-site timeout
  until `takeOffline` happens. After that site-b serves alone at full
  speed, with lower latency than before (no x-site writes).
- **The return is the risk.** When site-a came back by itself, HAProxy put
  it in rotation as soon as Keycloak was ready, about 80 s later. But
  site-b still had site-a offline, so the sites did not share sessions, and
  about half of all logins failed until the run ended (external
  `timeline.txt`: 0 failures until +320 s, then 12–18 per 10 s).
- **With the rejoin procedure** (`site-rejoin`), there were no failures after
  the loss window. Site-a was ready, brought online and synced 132 s
  (external), 147 s (layout A) and 216 s (operators) after it started, then
  went back in rotation. These runs stop when site-a goes back in rotation,
  so the time after it is covered only by heal's 6 test logins (all passed).
- **Planned maintenance** (`site-planned`: drain, take offline, stop, then
  start, bring online, push state, back in rotation) had **zero** failures
  in all layouts.

### The sites cannot reach each other (split)

- **Without fencing: complete outage** in every layout. From about 10 s
  after the cut, more than 99% of logins failed for the rest of the cut,
  **and for the 120 s after the link came back**. Both sites were up and
  healthy, and HAProxy saw nothing wrong, but they had taken each other
  offline and round-robin sent each login to both. Only bring-online +
  push-state (85–89 s in heal) ended it.
- **With fencing** (site-a set to `maint` in HAProxy 15 s after the cut, to
  stand in for an alert-driven automation like the Keycloak blueprint's
  Lambda): failures only in those 15–23 s, then 100% from site-b. After the
  link came back: bring-online + push-state (88–119 s), then site-a went
  back in rotation (2 failures during the push in one run).
- The fence time is the outage time. Automate it: alert on the x-site
  status (or on Infinispan's `take-offline` events) and take one site out
  of the load balancer.

## What this means for a production design

1. **Fence on split, automatically.** An active/active pair with
   per-request load balancing has a complete outage during a split until one
   site is out of the load balancer. This is the most important gap in the
   lab (and in any copy of it): see Keycloak's blueprint for an
   alert-driven fence.
2. **Don't let a site serve before bring-online + push-state.** The
   load-balancer health check (`/health/ready`) says "ready" long before the
   site is in sync. Return a site to rotation from the same automation, after
   the state push, never from the health check alone.
3. **Watch the x-site status.** Any `offline` or `mixed` status means the
   sites are split for those caches, even when every pod is green. In these
   runs it happened after a pod crash and after overload, not only after a
   link cut.
4. **Session stickiness to one site would reduce the impact** of a partial
   split (a user's login stays on one site), but it hides the split and does
   not repair it. Not tested.
5. **Keep CPU headroom.** At saturation, synchronous x-site writes time out
   and the sites split. Capacity planning has to keep x-site latency well
   under the backup `timeout` (4.5 s here).
6. **The Keycloak Operator's 1 s probe timeout** kills busy pods under load.
   The CR exposes only `periodSeconds` and `failureThreshold`. Raising the
   threshold did not prevent the collapse here. Give it CPU headroom
   instead, and test with your own load.

## Not tested

- Load from more than one load generator, or with more than 100 users;
  long runs (soak).
- Database faults (the lab's database is shared by both sites).
- Stickiness at the load balancer, and DNS-based failover.
- An automated fence (here it was done by the test script).
- Any of this on OpenShift.
