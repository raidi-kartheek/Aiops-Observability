#!/bin/bash
# Run on expense-monitoring by terraform_data.monitoring_ready:
#   GRAFANA_PASSWORD=... LOAD_HISTORY=true bash /tmp/monitoring-ready.sh '<expected targets per job, JSON>'
#
# Passes when ALL of these hold; retries every 10 s for up to 10 minutes (EC2
# service discovery refreshes every 60 s; AvailabilityErrorBudgetExhausted
# needs `for: 5m` after the month is loaded), then fails with the last output.
#   1. Prometheus: every expected job has its number of active targets, all up
#   2. Prometheus: min(probe_success) == 1 (every live blackbox probe succeeds)
#   3. Prometheus: every rule healthy; the SLO groups are loaded
#   4. Alertmanager: healthy, connected to Prometheus, running the repo's config
#   5. Grafana: Prometheus and Alertmanager datasources work; 5 dashboards present
#   6. History (if loaded in the last 6 hours): the 30-day SLIs match
#      .history-summary.json, the burn-rate history is there, 4 annotations
#   7. Alerts: nothing firing except AvailabilityErrorBudgetExhausted (which
#      SHOULD fire after a fresh month: the 30-day budget really is negative)
# Never prints the Alertmanager config (it holds the email addresses).
# Plain bash (not a Terraform template).

set -u
EXPECTED="$1"
GRAFANA_USER="${GRAFANA_USER:-admin}"
GRAFANA_PASSWORD="${GRAFANA_PASSWORD:-admin}"
LOAD_HISTORY="${LOAD_HISTORY:-true}"
DASHBOARDS="expense-panels node-use blackbox-probes slo-vm sla-report"
PROM=http://127.0.0.1:9090
SUMMARY=/var/lib/prometheus/.history-summary.json
LOADED=/var/lib/prometheus/.history-loaded

# History checks only right after the month was loaded: days later the 30-day
# window has moved on and the numbers no longer match the summary.
FRESH=0
if [ "$LOAD_HISTORY" = "true" ] && [ -f "$LOADED" ] && [ $(($(date +%s) - $(cat "$LOADED"))) -lt 21600 ]; then
  FRESH=1
fi

QUERY() { # QUERY <promql> -> the single value, or "none"
  curl -fsS --max-time 20 --data-urlencode "query=$1" "$PROM/api/v1/query" |
    python3 -c 'import json, sys; r = json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "none")'
}

CHECK_TARGETS() {
  curl -fsS --max-time 5 "$PROM/api/v1/targets?state=active" |
    python3 -c '
import json, sys
expected = json.loads(sys.argv[1])
targets = json.load(sys.stdin)["data"]["activeTargets"]
seen, bad = {}, []
for t in targets:
    job = t["labels"].get("job", t.get("scrapePool"))
    seen[job] = seen.get(job, 0) + 1
    if t["health"] != "up":
        bad.append("  %s %s: %s %s" % (job, t["labels"].get("instance"), t["health"], t.get("lastError", "")))
ok = True
for job, n in sorted(expected.items()):
    if seen.get(job, 0) != n:
        print("  job %s: %d active targets, expected %d" % (job, seen.get(job, 0), n))
        ok = False
for job in sorted(set(seen) - set(expected)):
    print("  job %s: unexpected (%d targets)" % (job, seen[job]))
if bad:
    print("  targets not up:")
    print("\n".join(bad))
    ok = False
print("  targets: %d active, %d expected, %d not up" % (len(targets), sum(expected.values()), len(bad)))
sys.exit(0 if ok else 1)
' "$EXPECTED"
}

CHECK_PROBES() {
  local v
  v="$(QUERY 'min(probe_success)')"
  echo "  min(probe_success) = $v"
  [ "$v" = "1" ]
}

CHECK_RULES() {
  curl -fsS --max-time 5 "$PROM/api/v1/rules" |
    python3 -c '
import json, sys
groups = json.load(sys.stdin)["data"]["groups"]
names = {g["name"] for g in groups}
need = {"slo_recording_rules", "slo_recording_rules_30d", "slo_alerts",
        "node_recording_rules", "backend_recording_rules", "availability_alerts", "host_alerts", "backend_alerts"}
bad = ["  %s / %s: %s %s" % (g["name"], r["name"], r.get("health"), r.get("lastError", ""))
       for g in groups for r in g["rules"] if r.get("health") != "ok"]
missing = sorted(need - names)
print("  rules: %d groups, %d rules, %d not ok, missing groups %s"
      % (len(groups), sum(len(g["rules"]) for g in groups), len(bad), missing or "none"))
if bad:
    print("\n".join(bad))
sys.exit(1 if bad or missing else 0)
'
}

CHECK_ALERTMANAGER() {
  local ok=0 n
  curl -fsS --max-time 3 http://127.0.0.1:9093/-/healthy > /dev/null || { echo "  alertmanager: /-/healthy failed"; ok=1; }
  n="$(curl -fsS --max-time 5 "$PROM/api/v1/alertmanagers" | python3 -c 'import json, sys; print(len(json.load(sys.stdin)["data"]["activeAlertmanagers"]))')"
  echo "  alertmanager: $n active in Prometheus"
  [ "$n" = "1" ] || ok=1
  # The real config, not the minimal one from userdata. Only a yes/no is printed.
  if curl -fsS --max-time 5 http://127.0.0.1:9093/api/v2/status |
    python3 -c 'import json, sys; sys.exit(0 if "slack-and-email" in json.load(sys.stdin)["config"]["original"] else 1)'; then
    echo "  alertmanager: repo config loaded (receiver slack-and-email present)"
  else
    echo "  alertmanager: running config is not the repo's (no slack-and-email receiver)"
    ok=1
  fi
  return $ok
}

CHECK_GRAFANA() {
  local ok=0 out code
  out="$(curl -sS --max-time 10 -u "$GRAFANA_USER:$GRAFANA_PASSWORD" http://127.0.0.1:3000/api/datasources/uid/prometheus/health)"
  echo "  datasource prometheus: $out"
  echo "$out" | grep -Eq '"status": *"OK"' || ok=1
  # The Alertmanager datasource: through Grafana's proxy to the AM status API.
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 -u "$GRAFANA_USER:$GRAFANA_PASSWORD" \
    http://127.0.0.1:3000/api/datasources/proxy/uid/alertmanager/api/v2/status)"
  echo "  datasource alertmanager: HTTP $code through the Grafana proxy"
  [ "$code" = "200" ] || ok=1
  curl -fsS --max-time 5 -u "$GRAFANA_USER:$GRAFANA_PASSWORD" 'http://127.0.0.1:3000/api/search?type=dash-db' |
    python3 -c '
import json, sys
have = {d["uid"] for d in json.load(sys.stdin)}
missing = [u for u in sys.argv[1].split() if u not in have]
print("  dashboards: have %s, missing %s" % (sorted(have), missing or "none"))
sys.exit(1 if missing else 0)
' "$DASHBOARDS" || ok=1
  return $ok
}

CHECK_HISTORY() {
  [ "$FRESH" = "1" ] || return 0
  local ok=0 a l n mx ann
  a="$(QUERY 'sli:availability:ratio_rate30d')"
  l="$(QUERY 'sli:latency:ratio_rate30d')"
  python3 - "$SUMMARY" "$a" "$l" << 'PY' || ok=1
import json, sys
s = json.load(open(sys.argv[1]))
ok = True
for name, key, got in (("availability", "availability_sli", sys.argv[2]), ("latency", "latency_sli", sys.argv[3])):
    want = s[key]
    good = got != "none" and abs(float(got) - want) <= 0.0005
    ok &= good
    print("  history: %s SLI 30d = %s, summary %.6f %s" % (name, got, want, "ok" if good else "(off by more than 0.0005)"))
sys.exit(0 if ok else 1)
PY
  n="$(QUERY 'count_over_time(slo:availability:burn_rate5m[30d])')"
  mx="$(QUERY 'max_over_time(slo:availability:burn_rate5m[30d])')"
  echo "  history: burn_rate5m has $n samples in 30d (need > 8000), max $mx (need > 100: the mysql-down spike)"
  python3 -c 'import sys; n, m = sys.argv[1:]; sys.exit(0 if n != "none" and m != "none" and float(n) > 8000 and float(m) > 100 else 1)' "$n" "$mx" || ok=1
  ann="$(curl -fsS --max-time 5 -u "$GRAFANA_USER:$GRAFANA_PASSWORD" 'http://127.0.0.1:3000/api/annotations?tags=synthetic-incident&limit=100' |
    python3 -c 'import json, sys; print(len(json.load(sys.stdin)))')"
  echo "  history: $ann annotations tagged synthetic-incident (need >= 4)"
  [ "${ann:-0}" -ge 4 ] || ok=1
  return $ok
}

CHECK_ALERTS() {
  curl -fsS --max-time 5 "$PROM/api/v1/alerts" |
    python3 -c '
import json, sys
fresh = sys.argv[1] == "1"
alerts = json.load(sys.stdin)["data"]["alerts"]
expected = "AvailabilityErrorBudgetExhausted"
firing = sorted({a["labels"]["alertname"] for a in alerts if a["state"] == "firing"})
pending = sorted({a["labels"]["alertname"] for a in alerts if a["state"] == "pending"})
print("  alerts: firing %s, pending %s" % (firing or "none", pending or "none"))
other = [a for a in firing if a != expected]
if other:
    print("  unexpected firing alert(s): %s" % ", ".join(other))
if fresh and expected not in firing + pending:
    print("  %s is not pending or firing yet (the 30-day budget is negative after the synthetic month)" % expected)
    sys.exit(1)
sys.exit(1 if other else 0)
' "$FRESH"
}

for i in $(seq 1 60); do
  echo "---- monitoring check $i/60 ----"
  rc=0
  CHECK_TARGETS || rc=1
  CHECK_PROBES || rc=1
  CHECK_RULES || rc=1
  CHECK_ALERTMANAGER || rc=1
  CHECK_GRAFANA || rc=1
  CHECK_HISTORY || rc=1
  CHECK_ALERTS || rc=1
  if [ $rc -eq 0 ]; then
    echo "monitoring is ready: targets up, probes succeed, rules ok, Alertmanager connected, Grafana datasources OK, 5 dashboards present$([ "$FRESH" = "1" ] && echo ', synthetic month verified')"
    exit 0
  fi
  sleep 10
done

echo "monitoring did not become ready within 10 minutes (see the last check above)"
exit 1
