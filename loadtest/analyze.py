#!/usr/bin/env python3
"""Summarise one load/fault run: loadtest/analyze.py <result dir>.

Reads k6.csv.gz (k6 --out csv) and events.txt (<unix time> <text>, written by
loadtest/run.sh). The first event is the k6 start; for fault runs, the next
two are the fault and the restore. Prints a short report and writes
result.json and timeline.txt.

A "login" is one k6 iteration (form, credentials, token, refresh, logout).
Phases: before = start..fault, fault = fault..restore, after = restore..end.
"""
import csv, gzip, json, os, statistics, sys

d = sys.argv[1]
events = []
with open(os.path.join(d, "events.txt")) as f:
    for line in f:
        ts, _, text = line.strip().partition(" ")
        events.append((int(ts), text))
t_start = events[0][0]
marks = [e for e in events[1:] if not e[1].startswith(("k6 done", "heal:"))]
t_fault = marks[0][0] if len(marks) >= 1 else None
t_restore = marks[-1][0] if len(marks) >= 2 else None

ok, fails, ltime, steps = [], [], [], {}
with gzip.open(os.path.join(d, "k6.csv.gz"), "rt") as f:
    r = csv.DictReader(f)
    for row in r:
        m = row["metric_name"]
        t = float(row["timestamp"])
        if m == "login_ok":
            (ok if float(row["metric_value"]) >= 1 else fails).append(t)
        elif m == "login_time":
            ltime.append((t, float(row["metric_value"])))
        elif m == "login_failures":
            tags = dict(kv.split("=", 1) for kv in (row.get("extra_tags") or "").split("&") if "=" in kv)
            st = tags.get("step") or row.get("step") or "?"
            steps[st] = steps.get(st, 0) + 1
t_end = max(ok + fails) if ok or fails else t_start

def phase(t):
    if t_fault is None or t < t_fault: return "before"
    if t_restore is None or t < t_restore: return "fault"
    return "after"

def pct(v, p):
    if not v: return None
    v = sorted(v); return round(v[min(len(v) - 1, int(p / 100 * len(v)))])

res = {"dir": d, "events": [(t - t_start, x) for t, x in events]}
for ph in ("before", "fault", "after"):
    o = [t for t in ok if phase(t) == ph]; fl = [t for t in fails if phase(t) == ph]
    lt = [v for t, v in ltime if phase(t) == ph]
    if not o and not fl: continue
    res[ph] = {"ok": len(o), "failed": len(fl),
               "success_rate": round(len(o) / (len(o) + len(fl)), 4),
               "login_ms_p50": pct(lt, 50), "login_ms_p95": pct(lt, 95), "login_ms_p99": pct(lt, 99)}
    if fl:
        res[ph]["first_failure_s"] = round(min(fl) - (t_fault if ph == "fault" else t_restore if ph == "after" else t_start), 1)
        res[ph]["last_failure_s"] = round(max(fl) - (t_fault if ph == "fault" else t_restore if ph == "after" else t_start), 1)

# Longest stretch without any successful login, from the fault on.
if t_fault is not None:
    ts = sorted([t_fault] + [t for t in ok if t >= t_fault] + [t_end])
    gaps = [(b - a, a) for a, b in zip(ts, ts[1:])]
    g, at = max(gaps)
    res["longest_gap_without_success_s"] = round(g, 1)
    res["longest_gap_starts_at_s_after_fault"] = round(at - t_fault, 1)
res["failures_by_step"] = steps
summ = os.path.join(d, "summary.json")
if os.path.exists(summ):
    s = json.load(open(summ))
    res["summary"] = {k: s.get(k) for k in ("iterations", "login_ok", "login_failed", "login_ok_rate", "cross_site_rate", "dropped_iterations", "rate")}
    lt = s.get("login_time_ms") or {}
    res["summary"]["login_ms"] = {k: round(v) for k, v in lt.items() if v is not None}

with open(os.path.join(d, "timeline.txt"), "w") as f:
    f.write("t(s from start)  ok  failed   (10 s buckets; F = fault, R = restore)\n")
    b = 0
    while t_start + b <= t_end:
        o = sum(1 for t in ok if t_start + b <= t < t_start + b + 10)
        fl = sum(1 for t in fails if t_start + b <= t < t_start + b + 10)
        mark = ""
        if t_fault and t_start + b <= t_fault < t_start + b + 10: mark += " F"
        if t_restore and t_start + b <= t_restore < t_start + b + 10: mark += " R"
        f.write(f"{b:6d}  {o:5d} {fl:6d}  {'#' * min(o, 40)}{'x' * min(fl, 40)}{mark}\n")
        b += 10
json.dump(res, open(os.path.join(d, "result.json"), "w"), indent=2)

name = os.path.relpath(d)
print(f"--- {name}")
for ph in ("before", "fault", "after"):
    if ph in res:
        p = res[ph]
        extra = f", failures from +{p['first_failure_s']}s to +{p['last_failure_s']}s" if "first_failure_s" in p else ""
        print(f"  {ph:6s}: {p['ok']} ok / {p['failed']} failed ({p['success_rate']*100:.1f}%), login p50 {p['login_ms_p50']} ms p95 {p['login_ms_p95']} ms{extra}")
if "longest_gap_without_success_s" in res:
    print(f"  longest stretch without a successful login: {res['longest_gap_without_success_s']}s (from +{res['longest_gap_starts_at_s_after_fault']}s after the fault)")
if steps: print(f"  failures by step: {steps}")
if "summary" in res:
    s = res["summary"]; print(f"  total: {s['login_ok']} ok / {s['login_failed']} failed, cross-site {round((s['cross_site_rate'] or 0)*100)}%, dropped {s['dropped_iterations']}, login ms {s['login_ms']}")
