#!/bin/bash
# Run on expense-monitoring by terraform_data.monitoring_config, as root:
#   sudo env GRAFANA_PASSWORD=... LOAD_HISTORY=true APP_FQDN=... ENABLE_REMOTE_WRITE=false #     bash /tmp/expense-config/apply-monitoring-config.sh
#
# Terraform has uploaded the rendered config/ tree to /tmp/expense-config:
#   prometheus/prometheus.yml                  -> /etc/prometheus/prometheus.yml
#   prometheus/rules/*.yml                     -> /etc/prometheus/rules/
#   prometheus/tests/*.yml                     -> /etc/prometheus/tests/
#   prometheus/history/*                       -> the synthetic 14 days (step 4)
#   blackbox/blackbox.yml                      -> /etc/blackbox_exporter/blackbox.yml
#   alertmanager/alertmanager.yml              -> /etc/alertmanager/alertmanager.yml
#   alertmanager/templates/*.tmpl              -> /etc/alertmanager/templates/
#   alertmanager/alertmanager.env              -> /etc/default/alertmanager
#   secrets/{slack_webhook,smtp_password}      -> /etc/alertmanager/secrets/
#   grafana/grafana.ini                        -> /etc/grafana/grafana.ini
#   grafana/provisioning/<kind>/*.yaml         -> /etc/grafana/provisioning/<kind>/
#   grafana/mimir.yaml (rendered)              -> /etc/grafana/provisioning/datasources/mimir.yaml
#                                                 only if ENABLE_REMOTE_WRITE=true, removed otherwise
#   grafana/dashboards/*.json                  -> /var/lib/grafana/dashboards/ (stale ones removed)
#
# 1. CHECK every file first (promtool check + unit tests, amtool, blackbox,
#    YAML/JSON). The first failed check stops the script and nothing is
#    installed: the running config stays as it was.
# 2. INSTALL only files whose content changed (SHA-256), with owner and mode.
# 3. RELOAD Prometheus / blackbox_exporter / Alertmanager if their files
#    changed; RESTART Alertmanager if a secret or its flags changed, Grafana
#    once if its ini or provisioning changed (never for dashboards alone:
#    Grafana rescans the dashboards folder every 30 s).
# 4. HISTORY: load the synthetic 14 days, once (marker .history-loaded).
# 5. ANNOTATIONS: one Grafana annotation per incident (replaces older ones).
# Plain bash (not a Terraform template); safe to re-run. Never prints a secret
# or the rendered alertmanager.yml (it holds the email addresses).

set -u
SRC=/tmp/expense-config
LOG=/var/log/expense/monitoring-config.log
GRAFANA_PASSWORD="${GRAFANA_PASSWORD:-admin}"
LOAD_HISTORY="${LOAD_HISTORY:-true}"
ENABLE_REMOTE_WRITE="${ENABLE_REMOTE_WRITE:-false}"
APP_FQDN="${APP_FQDN:?APP_FQDN is required}"
PROM_DATA=/var/lib/prometheus
export GRAFANA_PASSWORD

mkdir -p /var/log/expense
exec > >(tee -a "$LOG") 2>&1
# The secrets' /tmp copies go away even when a check fails.
trap 'rm -rf "$SRC/secrets"' EXIT

VALIDATE() {
  if [ "$1" -ne 0 ]; then
    echo "$(date '+%F %T') $2 ... FAILURE"
    exit 1
  else
    echo "$(date '+%F %T') $2 ... SUCCESS"
  fi
}

# WAIT_HTTP <url> <seconds> <description>
WAIT_HTTP() {
  local i ok=1
  for i in $(seq 1 "$(($2 / 2))"); do
    if curl -fsS --max-time 3 "$1" > /dev/null 2>&1; then
      ok=0
      break
    fi
    sleep 2
  done
  VALIDATE $ok "$3"
}

echo "===== monitoring config apply started $(date) ====="

# ---- 1. check -------------------------------------------------------------------
/opt/prometheus/promtool check rules "$SRC"/prometheus/rules/*.yml
VALIDATE $? "promtool check rules"

# A failing unit test stops here, before anything changes. Tests read
# ../rules/*.yml next to them, i.e. the NEW rules.
/opt/prometheus/promtool test rules "$SRC"/prometheus/tests/*.yml
VALIDATE $? "promtool test rules"

/opt/prometheus/promtool check config "$SRC/prometheus/prometheus.yml"
VALIDATE $? "promtool check config prometheus.yml"

/opt/blackbox_exporter/blackbox_exporter --config.check --config.file="$SRC/blackbox/blackbox.yml"
VALIDATE $? "blackbox_exporter --config.check blackbox.yml"

# Secrets: lengths and shape only, never their content.
[ "$(wc -c < "$SRC/secrets/smtp_password")" -eq 16 ]
VALIDATE $? "smtp_password is 16 characters"
grep -q '^https://hooks\.slack\.com/services/' "$SRC/secrets/slack_webhook"
VALIDATE $? "slack_webhook is a Slack webhook URL"

# amtool on a copy that reads the NEW templates (the real file points at /etc).
sed "s#/etc/alertmanager/templates/#$SRC/alertmanager/templates/#" "$SRC/alertmanager/alertmanager.yml" > "$SRC/alertmanager/check.yml"
/opt/alertmanager/amtool check-config "$SRC/alertmanager/check.yml"
VALIDATE $? "amtool check-config alertmanager.yml (+ templates)"
rm -f "$SRC/alertmanager/check.yml"

grep -q '^ALERTMANAGER_OPTS=' "$SRC/alertmanager/alertmanager.env"
VALIDATE $? "alertmanager.env sets ALERTMANAGER_OPTS"

[ -s "$SRC/grafana/grafana.ini" ]
VALIDATE $? "grafana.ini present and not empty"

for f in "$SRC"/grafana/provisioning/*/*.yaml "$SRC"/grafana/mimir.yaml; do
  [ -e "$f" ] || continue
  python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$f"
  VALIDATE $? "YAML parses: ${f#"$SRC"/}"
done

for f in "$SRC"/grafana/dashboards/*.json "$SRC"/prometheus/history/incidents.json; do
  [ -e "$f" ] || continue
  python3 -m json.tool "$f" > /dev/null
  VALIDATE $? "JSON parses: ${f#"$SRC"/}"
done

# ---- 2. install -----------------------------------------------------------------
# INSTALL_FILE <src> <dest> <owner:group> <mode>; prints "changed" if it wrote.
# Runs in $(...), so a failed VALIDATE only ends the subshell: every call is
# followed by `|| exit 1`.
INSTALL_FILE() {
  local src="$1" dest="$2" owner="$3" mode="$4"
  if [ -f "$dest" ] && [ "$(sha256sum < "$src")" = "$(sha256sum < "$dest")" ]; then
    echo "unchanged: $dest" >&2
    return 0
  fi
  mkdir -p "$(dirname "$dest")" &&
    install -o "${owner%%:*}" -g "${owner##*:}" -m "$mode" "$src" "$dest"
  VALIDATE $? "install $dest" >&2
  echo changed
}

# INSTALL_DIR <src-dir> <dest-dir> <glob> <owner:group> <mode>: every matching
# file, and removes files in dest that are no longer in the repo.
INSTALL_DIR() {
  local src="$1" dest="$2" glob="$3" owner="$4" mode="$5" f c changed=""
  for f in "$src"/$glob; do
    [ -e "$f" ] || continue
    c="$(INSTALL_FILE "$f" "$dest/$(basename "$f")" "$owner" "$mode")" || exit 1
    [ -n "$c" ] && changed=changed
  done
  for f in "$dest"/$glob; do
    [ -e "$f" ] || continue
    if [ ! -e "$src/$(basename "$f")" ]; then
      rm -f "$f"
      VALIDATE $? "remove $f (no longer in the repo)" >&2
      changed=changed
    fi
  done
  echo "$changed"
}

PROM_CHANGED="$(INSTALL_DIR "$SRC/prometheus/rules" /etc/prometheus/rules '*.yml' root:prometheus 0640)" || exit 1
INSTALL_DIR "$SRC/prometheus/tests" /etc/prometheus/tests '*.yml' root:prometheus 0640 > /dev/null || exit 1
c="$(INSTALL_FILE "$SRC/prometheus/prometheus.yml" /etc/prometheus/prometheus.yml root:prometheus 0640)" || exit 1
[ -n "$c" ] && PROM_CHANGED=changed

BLACKBOX_CHANGED="$(INSTALL_FILE "$SRC/blackbox/blackbox.yml" /etc/blackbox_exporter/blackbox.yml root:blackbox_exporter 0640)" || exit 1

AM_CHANGED="$(INSTALL_DIR "$SRC/alertmanager/templates" /etc/alertmanager/templates '*.tmpl' root:alertmanager 0640)" || exit 1
c="$(INSTALL_FILE "$SRC/alertmanager/alertmanager.yml" /etc/alertmanager/alertmanager.yml root:alertmanager 0640)" || exit 1
[ -n "$c" ] && AM_CHANGED=changed
AM_RESTART=""
install -d -o root -g alertmanager -m 0750 /etc/alertmanager/secrets
VALIDATE $? "/etc/alertmanager/secrets is root:alertmanager 0750"
for s in slack_webhook smtp_password; do
  c="$(INSTALL_FILE "$SRC/secrets/$s" "/etc/alertmanager/secrets/$s" root:alertmanager 0640)" || exit 1
  [ -n "$c" ] && AM_RESTART=changed
done
rm -rf "$SRC/secrets"
c="$(INSTALL_FILE "$SRC/alertmanager/alertmanager.env" /etc/default/alertmanager root:root 0644)" || exit 1
[ -n "$c" ] && AM_RESTART=changed

GRAFANA_CHANGED="$(INSTALL_FILE "$SRC/grafana/grafana.ini" /etc/grafana/grafana.ini root:grafana 0640)" || exit 1
for f in "$SRC"/grafana/provisioning/*/*.yaml; do
  [ -e "$f" ] || continue
  rel="${f#"$SRC"/grafana/provisioning/}"
  c="$(INSTALL_FILE "$f" "/etc/grafana/provisioning/$rel" root:grafana 0640)" || exit 1
  [ -n "$c" ] && GRAFANA_CHANGED=changed
done

# v1.5: the Mimir datasource exists only while remote write is on. Removing
# the file does not delete the datasource from Grafana's DB; it stays until
# deleted in the UI (Grafana only deletes what deleteDatasources lists).
MIMIR_DS=/etc/grafana/provisioning/datasources/mimir.yaml
if [ "$ENABLE_REMOTE_WRITE" = "true" ]; then
  c="$(INSTALL_FILE "$SRC/grafana/mimir.yaml" "$MIMIR_DS" root:grafana 0640)" || exit 1
  [ -n "$c" ] && GRAFANA_CHANGED=changed
elif [ -e "$MIMIR_DS" ]; then
  rm -f "$MIMIR_DS"
  VALIDATE $? "remove $MIMIR_DS (enable_remote_write = false)"
  GRAFANA_CHANGED=changed
fi

# Dashboards no longer in the repo (v1.5: sla-report.json) are removed too.
# Grafana rescans the folder every 30 s and drops their dashboards.
INSTALL_DIR "$SRC/grafana/dashboards" /var/lib/grafana/dashboards '*.json' grafana:grafana 0644 > /dev/null || exit 1

# ---- 3. reload / restart ---------------------------------------------------------
if [ -n "$PROM_CHANGED" ]; then
  # Full check now that the rule files are in place.
  /opt/prometheus/promtool check config /etc/prometheus/prometheus.yml
  VALIDATE $? "promtool check config (with the installed rules)"
  systemctl reload prometheus
  VALIDATE $? "systemctl reload prometheus"
  sleep 2
  curl -fsS --max-time 3 http://127.0.0.1:9090/metrics | grep -q '^prometheus_config_last_reload_successful 1'
  VALIDATE $? "Prometheus loaded the new config and rules"
fi

if [ -n "$BLACKBOX_CHANGED" ]; then
  systemctl reload blackbox_exporter
  VALIDATE $? "systemctl reload blackbox_exporter"
  sleep 2
  curl -fsS --max-time 3 http://127.0.0.1:9115/metrics | grep -q '^blackbox_exporter_config_last_reload_successful 1'
  VALIDATE $? "blackbox_exporter loaded the new config"
fi

if [ -n "$AM_RESTART" ]; then
  # A secret file or the flags changed: a reload would not pick that up.
  systemctl daemon-reload && systemctl restart alertmanager
  VALIDATE $? "systemctl restart alertmanager (secrets or flags changed)"
  WAIT_HTTP http://127.0.0.1:9093/-/ready 60 "Alertmanager ready after restart"
elif [ -n "$AM_CHANGED" ]; then
  curl -fsS --max-time 10 -X POST http://127.0.0.1:9093/-/reload
  VALIDATE $? "POST :9093/-/reload"
fi
if [ -n "$AM_RESTART$AM_CHANGED" ]; then
  sleep 2
  curl -fsS --max-time 3 http://127.0.0.1:9093/metrics | grep -q '^alertmanager_config_last_reload_successful 1'
  VALIDATE $? "Alertmanager loaded the new config"
fi

if [ -n "$GRAFANA_CHANGED" ]; then
  systemctl restart grafana
  VALIDATE $? "systemctl restart grafana"
  ok=1
  for i in $(seq 1 60); do
    if curl -fsS --max-time 3 http://127.0.0.1:3000/api/health 2> /dev/null | grep -Eq '"database": *"ok"'; then
      ok=0
      break
    fi
    sleep 2
  done
  VALIDATE $ok "Grafana healthy after restart"
fi

# ---- 4. the synthetic 14 days (once) ---------------------------------------------
# 14 days of backend traffic + the app_ready probe, ending just before
# Prometheus first started (.first-start - 60 s), so it never overlaps live
# data. Raw series first, then the SLO recording rules pass by pass
# (split_rules.py), each loaded with Prometheus stopped. Guarded by
# .history-loaded; a failed run is retried from the start on the next apply,
# after deleting only the blocks it created.

# LOAD_BLOCKS <dir>: move promtool's blocks into the TSDB (Prometheus stopped).
LOAD_BLOCKS() {
  local dir="$1" n
  n="$(find "$dir" -mindepth 1 -maxdepth 1 -type d | wc -l)"
  [ "$n" -gt 0 ]
  VALIDATE $? "promtool wrote $n blocks into $(basename "$dir")"
  find "$dir" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' >> "$WORK/created"
  systemctl stop prometheus
  VALIDATE $? "stop prometheus"
  mv "$dir"/* "$PROM_DATA"/ && chown -R prometheus:prometheus "$PROM_DATA"
  VALIDATE $? "move $n blocks into $PROM_DATA"
  systemctl start prometheus
  VALIDATE $? "start prometheus"
  WAIT_HTTP http://127.0.0.1:9090/-/ready 300 "Prometheus ready with the new blocks"
}

LOAD_SYNTHETIC_HISTORY() {
  local fs end start pass group file interval hist="$SRC/prometheus/history"

  # Plenty of room needed (the OpenMetrics file is about 0.4 GB). /var/tmp is
  # its own small volume on some AMIs; /var/lib is on the grown /var.
  WORK=/var/tmp/expense-history
  if [ "$(df --output=avail -BM /var/tmp | tail -1 | tr -dc 0-9)" -lt 3000 ]; then
    WORK=/var/lib/expense-history
  fi
  for w in /var/tmp/expense-history /var/lib/expense-history; do
    if [ -s "$w/created" ]; then
      echo "an earlier history load failed: removing only the blocks it created"
      systemctl stop prometheus
      while read -r ulid; do
        [ -n "$ulid" ] && rm -rf "${PROM_DATA:?}/$ulid"
      done < "$w/created"
      systemctl start prometheus
      WAIT_HTTP http://127.0.0.1:9090/-/ready 300 "Prometheus ready after the cleanup"
    fi
    rm -rf "$w"
  done
  mkdir -p "$WORK"/passes && cd "$WORK"
  VALIDATE $? "work folder $WORK"

  fs="$(cat "$PROM_DATA/.first-start")"
  end=$(((fs - 60) / 300 * 300))
  start=$((end - 14 * 86400))
  echo "history: $(date -d "@$start" '+%F %T %Z') -> $(date -d "@$end" '+%F %T %Z') (Prometheus first started $(date -d "@$fs" '+%F %T %Z'))"

  echo "[1/4] generate 14 days of OpenMetrics (takes a minute)"
  python3 "$hist/generate_history.py" --end "$end" --days 14 --domain "$APP_FQDN" \
    --incidents "$hist/incidents.json" --out "$WORK/history.om" --summary "$WORK/summary.json"
  VALIDATE $? "generate_history.py"

  echo "[2/4] raw series -> blocks (several minutes on a t3.small)"
  # --max-block-duration is a hidden flag (not in --help); without it promtool
  # writes 2 h blocks (~170 for 14 days) instead of ~20.
  /opt/prometheus/promtool tsdb create-blocks-from openmetrics --max-block-duration=24h \
    "$WORK/history.om" "$WORK/blocks-raw"
  VALIDATE $? "promtool tsdb create-blocks-from openmetrics"
  rm -f "$WORK/history.om"
  LOAD_BLOCKS "$WORK/blocks-raw"

  echo "[3/4] SLO recording rules, pass by pass"
  python3 "$hist/split_rules.py" /etc/prometheus/rules/slo-recording.yml "$WORK/passes" > "$WORK/passes.txt"
  VALIDATE $? "split_rules.py"
  grep -v '^MANIFEST' "$WORK/passes.txt"
  for pass in $(grep '^MANIFEST' "$WORK/passes.txt" | awk '{print $2}' | sort -un); do
    while read -r _ _ group file; do
      # slo_recording_rules_15d scans 15 days per evaluation: 1h steps.
      # (--eval-interval only applies because split_rules.py drops the groups'
      # own interval.) --max-block-duration (hidden flag): one block per day
      # per rule instead of one per 2 h (170 per rule).
      # Every pass runs from the SAME path: promtool offsets a group's
      # evaluation times by a hash of (group name, file path). Same name + same
      # path = same timestamps in every pass, so pass N+1 finds pass N's 1h
      # samples (with per-pass paths they land minutes apart, outside the 5m
      # lookback, and the next pass records nothing).
      if [ "$group" = "slo_recording_rules_15d" ]; then interval=1h; else interval=5m; fi
      cp "$file" "$WORK/passes/current.yml"
      /opt/prometheus/promtool tsdb create-blocks-from rules --start "$start" --end "$end" \
        --url http://127.0.0.1:9090 --eval-interval "$interval" --max-block-duration=24h \
        --output-dir "$WORK/blocks-pass$pass-$group" "$WORK/passes/current.yml"
      VALIDATE $? "promtool create-blocks-from rules: pass $pass, $group, every $interval"
    done < <(awk -v p="$pass" '$1 == "MANIFEST" && $2 == p' "$WORK/passes.txt")
    mkdir -p "$WORK/blocks-pass$pass" &&
      for d in "$WORK"/blocks-pass"$pass"-*; do mv "$d"/* "$WORK/blocks-pass$pass"/ 2> /dev/null; rm -rf "$d"; done
    LOAD_BLOCKS "$WORK/blocks-pass$pass"
  done

  echo "[4/4] done"
  install -o root -g root -m 0644 "$WORK/summary.json" "$PROM_DATA/.history-summary.json" &&
    date +%s > "$PROM_DATA/.history-loaded"
  VALIDATE $? "mark the history as loaded"
  cat "$PROM_DATA/.history-summary.json"
  cd / && rm -rf "$WORK"
}

if [ "$LOAD_HISTORY" != "true" ]; then
  echo "load_synthetic_history = false: no synthetic history"
elif [ -f "$PROM_DATA/.history-loaded" ]; then
  echo "synthetic history already loaded on $(date -d "@$(cat "$PROM_DATA/.history-loaded")" '+%F %T'), skipping"
else
  LOAD_SYNTHETIC_HISTORY
fi

# ---- 5. incident annotations in Grafana ------------------------------------------
# One region annotation per incident, tag synthetic-incident. Deletes the old
# ones first, so re-runs never duplicate them.
if [ -f "$PROM_DATA/.history-summary.json" ]; then
  python3 - "$PROM_DATA/.history-summary.json" << 'PY'
import base64, json, os, sys, urllib.request

BASE = "http://127.0.0.1:3000"
auth = base64.b64encode(("admin:" + os.environ["GRAFANA_PASSWORD"]).encode()).decode()

def call(method, path, body=None):
    req = urllib.request.Request(BASE + path, method=method,
                                 data=None if body is None else json.dumps(body).encode(),
                                 headers={"Authorization": "Basic " + auth, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.load(r)

old = call("GET", "/api/annotations?tags=synthetic-incident&limit=1000")
for a in old:
    call("DELETE", "/api/annotations/%d" % a["id"])
summary = json.load(open(sys.argv[1]))
for inc in summary["incidents"]:
    call("POST", "/api/annotations", {"time": inc["start"] * 1000, "timeEnd": inc["end"] * 1000,
                                      "tags": ["synthetic-incident", inc["id"]], "text": inc["description"]})
print("annotations: removed %d, posted %d" % (len(old), len(summary["incidents"])))
PY
  VALIDATE $? "Grafana incident annotations"
fi

rm -rf "$SRC"
echo "===== monitoring config apply complete $(date) ====="
