#!/usr/bin/env python3
"""Synthetic 14 days of expense-backend traffic, as OpenMetrics text for
`promtool tsdb create-blocks-from openmetrics`.

    python3 generate_history.py --end <epoch> --days 14 --domain expense.example.com \
        --incidents incidents.json --out history.om [--summary <file>] [--self-check]

Python 3 standard library only (RHEL 9 ships 3.9). Deterministic: a fixed seed,
so every run with the same --end gives the same history and the same numbers.

What it writes, one sample per series every 60 s from --end minus --days to --end:
  http_requests_total                      counter   route, method, status_code
  http_request_duration_seconds_{bucket,count,sum}   histogram, the backend's real buckets
  probe_success                            gauge     the app_ready blackbox probe
Every series carries history="synthetic" (labelled honestly). The SLO rules sum
that label away, so the history counts toward the SLO.

Traffic model (infra-spec-vm-v1.4, "generate_history.py"; v1.5: 14 days):
  volume   peak 2.0 req/s; GET /api/expenses 50 %, POST /api/expenses 20 %,
           GET /api/expenses/summary 30 %; 0.25 overnight, half-sine 07:00-23:00
           IST peaking at 15:00; +-10 % noise per step
  errors   5xx 0.02 % baseline; 3 % of POSTs are 400; incidents override 5xx
  latency  log-normal, median 0.09 s, sigma 0.65; bucket counts from the CDF
  probe    1, or 0 while an incident has probe_down

Calibration: every incident except the "calibrated" one is computed first, then
the calibrated error share X is solved so the availability SLI over --days
(14 in v1.5) is exactly TARGET_AVAILABILITY. X must fall inside the incident's [min, max] or the script
fails.

Prints a JSON summary to stdout and writes it to --summary (default
/var/lib/prometheus/.history-summary.json); monitoring-ready.sh compares
Prometheus against it, apply-monitoring-config.sh posts the incidents from it.
"""

import argparse
import datetime
import json
import math
import os
import random
import sys

SEED = 20261130
STEP = 60  # seconds between samples
IST = datetime.timezone(datetime.timedelta(hours=5, minutes=30))

PEAK_RPS = 2.0
NIGHT_FACTOR = 0.25
DAY_START_H, DAY_END_H = 7.0, 23.0  # half-sine, peak at 15:00
NOISE = 0.10

# (method, route, share of requests, success status)
ROUTES = [
    ("GET", "/api/expenses", 0.50, "200"),
    ("POST", "/api/expenses", 0.20, "201"),
    ("GET", "/api/expenses/summary", 0.30, "200"),
]
BASE_5XX = 0.0002
POST_400 = 0.03

# expense-backend-v1 src/metrics/http.js DURATION_BUCKETS (+Inf added below)
BUCKETS = [0.01, 0.025, 0.05, 0.1, 0.2, 0.3, 0.5, 1, 2, 5]
LAT_MEDIAN, LAT_SIGMA = 0.09, 0.65
SLOW_THRESHOLD = 0.5

SLO_AVAILABILITY = 0.995
SLO_LATENCY = 0.99
TARGET_AVAILABILITY = 0.994

BACKEND_LABELS = 'job="backend",instance="synthetic:9101",tier="backend",history="synthetic"'


def lognormal_cdf(x, median, sigma):
    return 0.5 * (1.0 + math.erf(math.log(x / median) / (sigma * math.sqrt(2.0))))


def day_factor(epoch):
    t = datetime.datetime.fromtimestamp(epoch, IST)
    h = t.hour + t.minute / 60.0 + t.second / 3600.0
    if DAY_START_H <= h < DAY_END_H:
        return NIGHT_FACTOR + (1.0 - NIGHT_FACTOR) * math.sin(math.pi * (h - DAY_START_H) / (DAY_END_H - DAY_START_H))
    return NIGHT_FACTOR


def load_incidents(path, end):
    with open(path, encoding="utf-8") as f:
        doc = json.load(f)
    end_day = datetime.datetime.fromtimestamp(end, IST).date()
    out = []
    for inc in doc["incidents"]:
        hh, mm = (int(x) for x in inc["start"].split(":"))
        day = end_day - datetime.timedelta(days=int(inc["days_before_end"]))
        start = int(datetime.datetime(day.year, day.month, day.day, hh, mm, tzinfo=IST).timestamp())
        out.append(dict(inc, start_epoch=start, end_epoch=start + 60 * int(inc["duration_minutes"])))
    return out


def build(end, days, incidents):
    """Per-step float increments. Returns (times, steps) where steps[i] holds the
    traffic of the interval (times[i] - STEP, times[i]]."""
    start = end - days * 86400
    n = days * 86400 // STEP
    times = [start + i * STEP for i in range(n + 1)]
    rng = random.Random(SEED)

    calibrated = [x for x in incidents if x["effect"].get("error_ratio") == "calibrated"]
    if len(calibrated) != 1:
        sys.exit("incidents.json must have exactly one incident with error_ratio \"calibrated\"")
    cal = calibrated[0]

    steps = []
    for i in range(1, n + 1):
        mid = times[i] - STEP / 2.0
        total = PEAK_RPS * STEP * day_factor(mid) * (1.0 + rng.uniform(-NOISE, NOISE))
        err, calibrated_step = BASE_5XX, False
        median, sigma, probe = LAT_MEDIAN, LAT_SIGMA, 1
        for inc in incidents:
            inside_mid = inc["start_epoch"] <= mid < inc["end_epoch"]
            eff = inc["effect"]
            if inside_mid and "error_ratio" in eff:
                if eff["error_ratio"] == "calibrated":
                    calibrated_step = True
                else:
                    err = float(eff["error_ratio"])
            if inside_mid and "latency_median_seconds" in eff:
                median, sigma = float(eff["latency_median_seconds"]), float(eff["latency_sigma"])
            if eff.get("probe_down") and inc["start_epoch"] <= times[i] < inc["end_epoch"]:
                probe = 0
        steps.append(dict(total=total, err=err, cal=calibrated_step, median=median, sigma=sigma, probe=probe))

    # ---- calibration: solve the calibrated error share X ----------------------
    v_all = sum(s["total"] for s in steps)
    v_cal = sum(s["total"] for s in steps if s["cal"])
    e_other = sum(s["total"] * s["err"] for s in steps if not s["cal"])
    if v_cal <= 0:
        sys.exit("the calibrated incident (%s) does not overlap the history window" % cal["id"])
    x = (v_all * (1.0 - TARGET_AVAILABILITY) - e_other) / v_cal
    lo, hi = float(cal["effect"]["min"]), float(cal["effect"]["max"])
    if not lo <= x <= hi:
        sys.exit("calibration failed: %s needs an error share of %.4f to reach %.2f%%, outside [%.2f, %.2f]"
                 % (cal["id"], x, TARGET_AVAILABILITY * 100, lo, hi))
    for s in steps:
        if s["cal"]:
            s["err"] = x
    return times, steps, x


def series_plan(steps):
    """Float increments per (method, route, status) and step, plus latency params."""
    plan = {}
    for method, route, share, ok_status in ROUTES:
        statuses = [ok_status, "500"] + (["400"] if method == "POST" else [])
        for st in statuses:
            plan[(method, route, st)] = []
        for s in steps:
            n = s["total"] * share
            e = n * s["err"]
            rest = n - e
            bad_req = rest * POST_400 if method == "POST" else 0.0
            plan[(method, route, "500")].append(e)
            plan[(method, route, ok_status)].append(rest - bad_req)
            if method == "POST":
                plan[(method, route, "400")].append(bad_req)
    return plan


def fmt(v):
    return repr(round(v, 6)) if isinstance(v, float) else str(v)


def write(out_path, times, steps, plan, domain):
    les = BUCKETS + [math.inf]
    le_txt = ["%g" % b for b in BUCKETS] + ["+Inf"]
    totals = dict(valid=0, errors=0, fast=0)
    with open(out_path, "w", encoding="utf-8", newline="\n") as f:
        # ---- counter ---------------------------------------------------------
        f.write("# HELP http_requests HTTP requests completed (synthetic history).\n")
        f.write("# TYPE http_requests counter\n")
        for (method, route, st), inc in sorted(plan.items()):
            lab = '%s,route="%s",method="%s",status_code="%s"' % (BACKEND_LABELS, route, method, st)
            cum, buf = 0.0, ["http_requests_total{%s} 0 %d\n" % (lab, times[0])]
            for i, x in enumerate(inc, start=1):
                cum += x
                buf.append("http_requests_total{%s} %d %d\n" % (lab, int(cum + 1e-9), times[i]))
            f.write("".join(buf))
        # ---- histogram -------------------------------------------------------
        f.write("# HELP http_request_duration_seconds HTTP request duration in seconds (synthetic history).\n")
        f.write("# TYPE http_request_duration_seconds histogram\n")
        for (method, route, st), inc in sorted(plan.items()):
            lab = '%s,route="%s",method="%s",status_code="%s"' % (BACKEND_LABELS, route, method, st)
            cum_n, cum_sum = 0.0, 0.0
            cum_b = [0.0] * len(BUCKETS)
            buf = []
            for i in range(len(times)):
                if i > 0:
                    x, s = inc[i - 1], steps[i - 1]
                    cum_n += x
                    cum_sum += x * s["median"] * math.exp(s["sigma"] ** 2 / 2.0)
                    for j, b in enumerate(BUCKETS):
                        cum_b[j] += x * lognormal_cdf(b, s["median"], s["sigma"])
                count = int(cum_n + 1e-9)
                prev = 0
                for j, le in enumerate(le_txt):
                    v = count if les[j] == math.inf else min(count, int(cum_b[j] + 1e-9))
                    v = max(v, prev)
                    prev = v
                    buf.append('http_request_duration_seconds_bucket{%s,le="%s"} %d %d\n' % (lab, le, v, times[i]))
                buf.append("http_request_duration_seconds_count{%s} %d %d\n" % (lab, count, times[i]))
                buf.append("http_request_duration_seconds_sum{%s} %.3f %d\n" % (lab, cum_sum, times[i]))
                if len(buf) > 20000:
                    f.write("".join(buf))
                    buf = []
            f.write("".join(buf))
            totals["valid"] += count
            if st.startswith("5"):
                totals["errors"] += count
            totals["fast"] += min(count, int(cum_b[BUCKETS.index(SLOW_THRESHOLD)] + 1e-9))
        # ---- probe -----------------------------------------------------------
        f.write("# HELP probe_success Displays whether or not the probe was a success (synthetic history).\n")
        f.write("# TYPE probe_success gauge\n")
        lab = ('job="blackbox_http",instance="https://%s/api/health/ready",probe="app_ready",'
               'module="https_2xx",history="synthetic"' % domain)
        buf = ["probe_success{%s} %d %d\n" % (lab, 1 if i == 0 else steps[i - 1]["probe"], t) for i, t in enumerate(times)]
        f.write("".join(buf))
        f.write("# EOF\n")
    return totals


def self_check(path):
    """Re-read the file: counters never decrease, timestamps increase per series,
    buckets never decrease as le grows, +Inf equals _count."""
    last = {}
    hist = {}
    lines = 0
    eof = False
    with open(path, encoding="utf-8") as f:
        for line in f:
            if line.startswith("#"):
                eof = line.strip() == "# EOF"
                continue
            lines += 1
            name_labels, value, ts = line.rsplit(" ", 2)
            value, ts = float(value), int(ts)
            prev = last.get(name_labels)
            if prev is not None:
                if ts <= prev[1]:
                    raise AssertionError("timestamps not increasing: %s" % name_labels)
                if not name_labels.startswith("probe_success") and value < prev[0]:
                    raise AssertionError("counter decreased: %s at %d" % (name_labels, ts))
            last[name_labels] = (value, ts)
            if name_labels.startswith("http_request_duration_seconds_"):
                name, labels = name_labels.split("{", 1)
                base = labels.split(',le="')[0].rstrip("}")
                key = (base, ts)
                h = hist.setdefault(key, {"buckets": []})
                if name.endswith("_bucket"):
                    if h["buckets"] and value < h["buckets"][-1]:
                        raise AssertionError("bucket decreased as le grew: %s at %d" % (base, ts))
                    h["buckets"].append(value)
                elif name.endswith("_count"):
                    if h["buckets"][-1] != value:
                        raise AssertionError("+Inf != _count: %s at %d" % (base, ts))
                elif name.endswith("_sum"):
                    del hist[key]
    if not eof:
        raise AssertionError("missing final # EOF")
    if hist:
        raise AssertionError("incomplete histogram points: %d" % len(hist))
    return lines


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--end", type=int, required=True, help="epoch seconds of the last sample")
    ap.add_argument("--days", type=int, default=14)
    ap.add_argument("--domain", required=True, help="app FQDN, e.g. expense.example.com")
    ap.add_argument("--incidents", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--summary", default="/var/lib/prometheus/.history-summary.json")
    ap.add_argument("--self-check", action="store_true", help="re-read the output and assert the invariants")
    a = ap.parse_args()

    end = a.end - a.end % STEP
    incidents = load_incidents(a.incidents, end)
    times, steps, x = build(end, a.days, incidents)
    plan = series_plan(steps)
    t = write(a.out, times, steps, plan, a.domain)

    errors, valid, slow = t["errors"], t["valid"], t["valid"] - t["fast"]
    avail = 1.0 - errors / valid
    lat = 1.0 - slow / valid
    summary = {
        "start": times[0],
        "end": times[-1],
        "days": a.days,
        "step_seconds": STEP,
        "seed": SEED,
        "valid_requests": valid,
        "errors_5xx": errors,
        "slow_requests_over_500ms": slow,
        "availability_sli": round(avail, 6),
        "latency_sli": round(lat, 6),
        # v1.5: the edge Prometheus holds 15 days. burn_rate15d over the 14
        # synthetic days; budget_spent_15d = share of the 30-day budget = burn * 15/30
        # (what the 15d recording rules show right after the load).
        "availability_burn_rate15d": round((1.0 - avail) / (1.0 - SLO_AVAILABILITY), 4),
        "availability_budget_spent_15d": round(0.5 * (1.0 - avail) / (1.0 - SLO_AVAILABILITY), 4),
        "latency_burn_rate15d": round((1.0 - lat) / (1.0 - SLO_LATENCY), 4),
        "latency_budget_spent_15d": round(0.5 * (1.0 - lat) / (1.0 - SLO_LATENCY), 4),
        "calibrated_error_share": round(x, 5),
        "incidents": [
            {"id": i["id"], "start": i["start_epoch"], "end": i["end_epoch"], "description": i["description"]}
            for i in incidents
        ],
        "output_bytes": os.path.getsize(a.out),
    }
    if a.self_check:
        summary["self_check_samples"] = self_check(a.out)
    text = json.dumps(summary, indent=2)
    print(text)
    if a.summary:
        with open(a.summary, "w", encoding="utf-8") as f:
            f.write(text + "\n")


if __name__ == "__main__":
    main()
