// k6 load test: browser-style Keycloak logins through the lab's load balancer.
//
// One iteration = one complete session, the way a browser + an OIDC client
// would do it (authorization code + PKCE), with no stickiness:
//   1. GET  /auth                  login form      (auth session created in site X)
//   2. POST credentials            302 + code      (needs that auth session; may hit site Y)
//   3. POST /token                 tokens          (needs the code; may hit site Z)
//   4. POST /token (refresh)       new tokens      (needs the user session)
//   5. POST /logout                204             (ends the session)
// Round robin spreads the steps across both sites, so every iteration needs
// the cross-site Infinispan replication to work.
//
// Run by scripts/loadtest/k6.sh (container on the lab network). Settings (env):
//   RATE      iterations (logins) started per second      (default 2)
//   DURATION  e.g. 5m                                      (default 2m)
//   USERS     number of test users user001..userNNN        (default 100)
//   OUT       directory for summary.json                   (default /out)
// Writes per-iteration results as the custom metrics below; the csv output
// (--out csv=...) gives the time series that the analysis reads.
import http from 'k6/http';
import crypto from 'k6/crypto';
import encoding from 'k6/encoding';
import { parseHTML } from 'k6/html';
import { Counter, Rate, Trend } from 'k6/metrics';

const RATE = Number(__ENV.RATE || 2);
const DURATION = __ENV.DURATION || '2m';
const USERS = Number(__ENV.USERS || 100);
const PASSWORD = __ENV.LOADTEST_PASSWORD || 'loadtest-pass';
const OUT = __ENV.OUT || '/out';

// The browser-facing URL is http://localhost:18080 (KC_HOSTNAME). Inside the
// lab network that is HAProxy at 10.10.1.5:8080; the Host header stays.
const BASE = 'http://localhost:18080';
const REALM = `${BASE}/realms/loadtest/protocol/openid-connect`;
const CLIENT = 'loadtest-app';
const REDIRECT = `${BASE}/callback`;

export const options = {
  hosts: { 'localhost:18080': '10.10.1.5:8080' },
  discardResponseBodies: false,
  scenarios: {
    logins: {
      executor: 'constant-arrival-rate',
      rate: RATE,
      timeUnit: '1s',
      duration: DURATION,
      preAllocatedVUs: Math.max(4, RATE * 4),
      maxVUs: Math.max(20, RATE * 30),
    },
  },
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

const loginOk = new Rate('login_ok');             // 1 per iteration: the whole session worked
const loginTime = new Trend('login_time', true);   // steps 1-3 (what a user waits for)
const sessionTime = new Trend('session_time', true); // steps 1-5
const crossSite = new Rate('login_cross_site');    // steps 1-3 served by more than one site
const failures = new Counter('login_failures');    // tagged with the failing step

function servedBy(res) {
  // "site-a-server" -> "site-a"
  const h = res.headers['X-Served-By'] || '';
  return h.split('-').slice(0, 2).join('-');
}

function fail(step, t0) {
  failures.add(1, { step });
  loginOk.add(false);
  sessionTime.add(Date.now() - t0);
}

export default function () {
  const t0 = Date.now();
  const n = ((__VU * 7919 + __ITER) % USERS) + 1;
  const user = `user${String(n).padStart(3, '0')}`;
  const verifier = encoding.b64encode(crypto.randomBytes(32), 'rawurl');
  const challenge = crypto.sha256(verifier, 'base64rawurl');
  const p = { timeout: '10s', redirects: 0 };

  // 1. login form
  const r1 = http.get(
    `${REALM}/auth?client_id=${CLIENT}&response_type=code&scope=openid` +
      `&redirect_uri=${encodeURIComponent(REDIRECT)}&state=s${__ITER}` +
      `&code_challenge=${challenge}&code_challenge_method=S256`,
    Object.assign({ tags: { step: '1_form' } }, p),
  );
  if (r1.status !== 200) return fail('1_form', t0);
  const action = parseHTML(r1.body).find('#kc-form-login').attr('action');
  if (!action) return fail('1_form', t0);
  const s1 = servedBy(r1);

  // 2. credentials -> 302 with the code
  const r2 = http.post(action, { username: user, password: PASSWORD, credentialId: '' },
    Object.assign({ tags: { step: '2_credentials' } }, p));
  const loc = r2.headers['Location'] || '';
  const m = loc.match(/[?&]code=([^&]+)/);
  if (r2.status !== 302 || !m) return fail('2_credentials', t0);
  const s2 = servedBy(r2);

  // 3. code -> tokens
  const r3 = http.post(`${REALM}/token`, {
    grant_type: 'authorization_code', client_id: CLIENT, code: decodeURIComponent(m[1]),
    redirect_uri: REDIRECT, code_verifier: verifier,
  }, Object.assign({ tags: { step: '3_token' } }, p));
  if (r3.status !== 200) return fail('3_token', t0);
  const s3 = servedBy(r3);
  loginTime.add(Date.now() - t0);
  crossSite.add(new Set([s1, s2, s3]).size > 1);
  const refresh = r3.json('refresh_token');

  // 4. refresh
  const r4 = http.post(`${REALM}/token`, {
    grant_type: 'refresh_token', client_id: CLIENT, refresh_token: refresh,
  }, Object.assign({ tags: { step: '4_refresh' } }, p));
  if (r4.status !== 200) return fail('4_refresh', t0);

  // 5. logout (keeps the number of open sessions bounded)
  const r5 = http.post(`${REALM}/logout`, {
    client_id: CLIENT, refresh_token: r4.json('refresh_token'),
  }, Object.assign({ tags: { step: '5_logout' } }, p));
  if (r5.status !== 204) return fail('5_logout', t0);

  loginOk.add(true);
  sessionTime.add(Date.now() - t0);
}

export function handleSummary(data) {
  const m = data.metrics;
  const v = (k, f) => (m[k] && m[k].values[f] !== undefined ? m[k].values[f] : null);
  const out = {
    iterations: v('iterations', 'count'),
    login_ok_rate: v('login_ok', 'rate'),
    login_ok: m.login_ok ? m.login_ok.values.passes : 0,
    login_failed: m.login_ok ? m.login_ok.values.fails : 0,
    cross_site_rate: v('login_cross_site', 'rate'),
    login_time_ms: m.login_time ? m.login_time.values : null,
    session_time_ms: m.session_time ? m.session_time.values : null,
    http_req_duration_ms: m.http_req_duration ? m.http_req_duration.values : null,
    dropped_iterations: v('dropped_iterations', 'count'),
    rate: RATE, duration: DURATION,
  };
  return {
    [`${OUT}/summary.json`]: JSON.stringify(out, null, 2),
    stdout: JSON.stringify(out) + '\n',
  };
}
