# expense-infra-vm-v1.5

One `terraform apply` brings up the 3-tier Expense app on EC2, reachable over
HTTPS at `https://expense.<your-domain>`, **with the complete monitoring lab**
of v1.4 (EC2 service discovery, blackbox probes, recording and burn-rate
alerting rules, Alertmanager to Slack and Gmail, Grafana) and one change of
role: **the monitoring VM's Prometheus is now a short-term "edge"**. It keeps
at most **15 days**, and every rule and dashboard on it uses windows that fit
inside 15 days. Everything longer (the 30-day SLO, error budget, SLA,
month-to-month comparison) moves to **Grafana Mimir on a new LTS VM**.

Terraform creates the LTS VM (`expense-lts`), its security group and
node_exporter. **Mimir itself, the S3 bucket and the IAM role are installed by
hand** in class, following `mimir-install-vm-v1.5.md` (Project doc): build by
hand first, automate in the next version.

Built as an exact copy of `expense-infra-vm-v1.4` as built (including its
recorded deviations) plus the changes below; v1.4 stays unchanged. Ships as
tag `session-NN` (TBD).

**What v1.5 changes from v1.4, and why:** a single Prometheus is a poor place
for months of data (one disk, one VM, gone on `destroy`). The edge keeps what
alerting needs (minutes to hours, plus a 15-day view); long-term storage keeps
the rest.

| Area | v1.4 | v1.5 |
|---|---|---|
| Prometheus retention | 35d + 8 GB | **15d + 8 GB**; `prometheus_retention_time` is validated: 1d to 15d only |
| `external_labels` | none | **always on**: `cluster: expense-vm`, `env: lab` |
| SLO recording rules | short windows + `slo_recording_rules_30d` | short windows (5m, 30m, 1h, 6h) + **`slo_recording_rules_15d`**; the 30d group is removed |
| SLO alerts | fast + slow burn, `AvailabilityErrorBudgetExhausted` (30d) | fast (5m + 1h), slow (30m + 6h), **`AvailabilitySLO15dOverBudget`**; the 30d alert moves to the Mimir ruler |
| Dashboards | `slo-vm` (30d), `sla-report` (30d) | `slo-vm` rebuilt for **short windows + 15d**; `sla-report` **removed** (rebuilt on Mimir by hand) |
| Synthetic history | 30 days, 4 incidents | **14 days**, the same 4 incidents re-timed |
| LTS VM | – | **New**: `expense-lts`, t3.medium, 30 GB, same subnet as monitoring, node_exporter only, **no Mimir** |
| Security groups | – | `expense-lts-sg`: 22 from `admin_cidr`, 9009 + 9100 from the monitoring SG. Monitoring SG: + 9093 from `expense-lts-sg` (Mimir ruler → Alertmanager) |
| Remote write | – | Off by default. `enable_remote_write = true` renders `remote_write` to the LTS VM, a `mimir` scrape job and a `Mimir` Grafana datasource |
| S3 bucket, IAM role, Mimir | – | **Manual**, install doc |

**No window longer than 15 days on the edge.** A `[30d]` query on a 15-day
Prometheus does not fail: it silently returns a 15-day answer. So nothing in
`config/` uses one (`grep -rnE '\[(1[6-9]|[2-9][0-9]|[0-9]{3,})d\]' config/`
finds nothing).

### From an empty LTS VM to 30-day SLOs (install doc, in order)

The LTS VM is empty by design. `mimir-install-vm-v1.5.md` walks through:

1. **S3 bucket + IAM** role/policy/instance profile for Mimir (by hand).
2. **Attach the role** to `expense-lts` (by hand; `terraform apply` will not
   detach it: `ignore_changes = [iam_instance_profile]`).
3. **Install Mimir** (monolithic, :9009) on `expense-lts`.
4. Set **`enable_remote_write = true`** in `terraform.tfvars` and
   `terraform apply`: only `monitoring_config` / `monitoring_ready` change.
   Prometheus starts streaming live samples to Mimir; Grafana gets the `Mimir`
   datasource (uid `mimir`).
5. **Mimir ruler rules**: the 30-day SLO recording rules and
   `AvailabilityErrorBudgetExhausted`, sending to this Alertmanager (:9093).
6. The **30-day dashboard** and the SLA report, on the `Mimir` datasource.

`terraform destroy` does **not** delete the manual S3 bucket, IAM role or
policy: delete them by hand (install doc, *Clean up*).

**What v1.4 added to v1.3** (still here, except where v1.5 changes it above):

| Area | v1.3 | v1.4 |
|---|---|---|
| Prometheus retention | 15 d | 35 d + 8 GB cap (v1.5: back to 15d, + 8 GB cap) |
| Monitoring disk | 50 GB, `/var` 12 GB | **60 GB, `/var` 22 GB**: the 8 GB TSDB + 6 GB headroom (WAL, history work dir, Grafana); plan fails if the cap does not fit |
| Prometheus rules | None | node/backend recording rules, availability/host/backend alerts, SLO recording rules + multi-window burn-rate alerts; unit-tested with `promtool test rules` on the VM before every install |
| Alertmanager | Not installed | 0.34.1 on the monitoring VM, :9093; critical → Slack + email, warning → Slack; inhibit rules |
| Secrets | – | 4 variables from the git-ignored `secrets.auto.tfvars`, pushed over SSH to `/etc/alertmanager/secrets/` |
| History | Starts empty | synthetic traffic with 4 incidents, backfilled once; the SLO rules backfilled too (v1.5: 14 days) |
| Grafana | 3 dashboards, Prometheus datasource | + `slo-vm` (and `sla-report`, removed in v1.5); Alertmanager datasource; incident annotations |
| Ports | 9090, 3000, 9115 | + 9093 from `admin_cidr` only |

See [Alerts and SLOs](#alerts-and-slos), [Secrets](#secrets-alertmanager-delivery),
[The synthetic 14 days](#the-synthetic-14-days) and [The LTS VM](#the-lts-vm).

**What v1.3 added to v1.2** (still here):

| Area | v1.2 | v1.3 |
|---|---|---|
| Prometheus | Installed, default config (scrapes itself) | Config from the repo: EC2 SD jobs, blackbox jobs, Grafana and blackbox self-scrape; 15 d retention |
| Blackbox exporter | Not installed (`blackbox.yaml` unused) | Installed on the monitoring VM, :9115, modules from the repo |
| Grafana | Not installed | 13.3.2 on the monitoring VM, :3000, datasource + 3 dashboards provisioned |
| Swap | 2 GB `/swapfile` on `/` per VM | Removed: the AMI's 2 GB `RootVG-swapVol` is enough |
| Monitoring disk | 20 GB, `/` = 6 GB | 50 GB; userdata grows `/` to 16 GB and `/var` to 12 GB |
| Monitoring size | t3.micro | t3.small (Grafana 13 alone uses 200-300 MB) |
| Domains in config | hard-coded in the config files | Rendered from `var.domain_name` |
| Config changes | Edit on the VM by hand | Edit `config/` in the repo and apply: services reload, the VM is **not** replaced |

All VMs run the course AMI `Redhat-9-DevOps-Practice` (RHEL 9). It uses
**password SSH, no key pair**: user `ec2-user`, password `DevOps321` (practice
credentials, set by the `ssh_user` / `ssh_password` variables).

> **The ALB bills by the hour. Run `terraform destroy` at the end of every lab day.**
>
> v1, v1.2, v1.3, v1.4 and v1.5 create the same names (ALB, IAM role, Route53 records, VMs).
> Run only one of them at a time: destroy v1.4 before applying v1.5.

## Architecture

```
Internet ──HTTPS:443──▶ ALB  expense.<domain>  (ACM cert, HTTP→HTTPS redirect)
                          │ HTTP:80 (target group → frontend instance)
                          ▼
            expense-frontend   frontend.<domain>   nginx: React build, /api → backend.<domain>:8080
                          │                        + node_exporter :9100, nginx exporter :9113
                          ▼
            expense-backend    backend.<domain>    Node.js API (systemd), DB_HOST=mysql.<domain>
                          │                        + node_exporter :9100, app metrics :9101
                          ▼
            expense-mysql      mysql.<domain>      MySQL 8
                                                   + node_exporter :9100, mysqld_exporter :9104

            expense-monitoring (public IP)         Prometheus :9090, 15-day EDGE (config from config/)
                                                   blackbox_exporter :9115 (probes expense.<domain>
                                                     over HTTPS/HTTP, DNS via 8.8.8.8 and the VPC resolver)
                                                   Grafana :3000 (2-3 datasources + 4 dashboards)
                                                   Alertmanager :9093 (→ Slack, Gmail)
                                                   rules: recording, alerts, SLOs
                                                   + node_exporter :9100
                                                   discovers the VMs above via the EC2 API,
                                                   scrapes them over private IPs
                          │ remote_write :9009 (only with enable_remote_write = true)
                          ▼
            expense-lts (public IP, same subnet)   node_exporter :9100 (Terraform)
                                                   Grafana Mimir :9009 + S3 + IAM role:
                                                     installed BY HAND (install doc)
                                                   Mimir ruler → Alertmanager :9093 on monitoring
```

**The app VMs reach each other only through Route53 names.** Terraform creates
an A record per tier in your public hosted zone, pointing at the VM's private
IP (TTL 60 s):

| Record | Used by |
|---|---|
| `mysql.<domain>` | backend (`DB_HOST`) |
| `backend.<domain>` | frontend nginx (`proxy_pass`) |
| `frontend.<domain>` | nobody in the app; handy for SSH and static scrape configs |

No VM's userdata contains another VM's IP. So:
- Replacing one VM (for example `-replace=aws_instance.backend`) replaces **only that
  VM**. Its record is updated in place and the others keep working.
- nginx re-resolves `backend.<domain>` at request time (VPC resolver, variable
  `proxy_pass`), so it follows a replaced backend within about a minute.
- The records resolve to private addresses, so they only work inside the VPC.
- These record names belong to this stack. Terraform overwrites them if they
  already exist, so don't use them for anything else in the same zone.

The ALB is the only public entry point for the app. It targets the frontend
instance directly (target groups take instances, not names).

The monitoring VM is created **last**, after the three app VMs and the ALB
(`depends_on`). That only orders creation: replacing an app VM later does not
replace the monitoring VM, so the Prometheus data survives app redeploys.

## Monitoring config as code

Userdata only **installs** Prometheus, blackbox_exporter, Grafana and
Alertmanager, each with a minimal config so the service starts. Every real
config file lives in `config/`, which maps one-to-one onto the monitoring VM:

| In the repo | On the VM | Checked with | Then |
|---|---|---|---|
| `config/prometheus/rules/*.yml` | `/etc/prometheus/rules/` | `promtool check rules` | reload prometheus |
| `config/prometheus/tests/*.yml` | `/etc/prometheus/tests/` | **`promtool test rules`**: a failing unit test stops the apply before anything changes | – |
| `config/prometheus/prometheus.yml.tftpl` | `/etc/prometheus/prometheus.yml` | `promtool check config` | `systemctl reload prometheus` |
| `config/blackbox/blackbox.yml.tftpl` | `/etc/blackbox_exporter/blackbox.yml` | `blackbox_exporter --config.check` | `systemctl reload blackbox_exporter` |
| `config/alertmanager/alertmanager.yml.tftpl` | `/etc/alertmanager/alertmanager.yml` | `amtool check-config` | `POST /-/reload` |
| `config/alertmanager/templates/*.tmpl` | `/etc/alertmanager/templates/` | (by `check-config`) | `POST /-/reload` |
| `config/alertmanager/alertmanager.env.tftpl` | `/etc/default/alertmanager` (`--web.external-url`) | – | restart alertmanager |
| `secrets.auto.tfvars` (2 secrets) | `/etc/alertmanager/secrets/` | lengths only | restart alertmanager if changed |
| `config/grafana/grafana.ini.tftpl` | `/etc/grafana/grafana.ini` | - | restart grafana |
| `config/grafana/provisioning/**` | `/etc/grafana/provisioning/**` | YAML parses | restart grafana |
| `config/grafana/provisioning/datasources/mimir.yaml.tftpl` (v1.5) | `/etc/grafana/provisioning/datasources/mimir.yaml`, **only while `enable_remote_write = true`** (removed otherwise) | YAML parses | restart grafana if it was added, changed or removed |
| `config/grafana/dashboards/*.json` | `/var/lib/grafana/dashboards/` (files no longer in the repo are removed) | JSON parses | none (rescanned every 30 s) |

`terraform_data.monitoring_config` (`monitoring-config.tf`) renders the
`.tftpl` files with `templatefile()` (domain, region, VPC resolver and Grafana
password come from variables: nothing is hard-coded), uploads everything over
SSH, then runs `templates/apply-monitoring-config.sh` on the VM. That script
checks **every** file first and stops at the first failure without touching the
running config, then installs only the files that changed and reloads or
restarts only the services they belong to.

Its trigger is the SHA-256 of every config file plus the monitoring instance
id. So to change the monitoring config:

```bash
vi config/prometheus/prometheus.yml.tftpl    # or a dashboard JSON, ...
terraform apply                              # re-runs only monitoring_config + monitoring_ready
```

The VM is not replaced and the Prometheus history stays. A new dashboard is
just a new `config/grafana/dashboards/<name>.json` with a fixed `uid` and
datasource `{"type": "prometheus", "uid": "prometheus"}`. Don't edit the files
on the VM: the next apply that changes `config/` overwrites them.

| Prometheus job | Found by | Port | Targets |
|---|---|---|---|
| `prometheus` | static `localhost` | 9090 | 1 |
| `node` | EC2 SD, `Monitoring=true`, `Project=expense` | 9100 | 5 (the LTS VM included, `tier="lts"`) |
| `nginx` | EC2 SD, keep `Tier=frontend` | 9113 | 1 |
| `backend` | EC2 SD, keep `Tier=backend` | 9101 | 1 |
| `mysql` | EC2 SD, keep `Tier=db` | 9104 | 1 |
| `blackbox_exporter` | static `localhost` | 9115 | 1 |
| `grafana` | static `localhost` | 3000 | 1 |
| `alertmanager` | static `localhost` | 9093 | 1 |
| `blackbox_http` | static, via `localhost:9115` | - | 3: `https://expense.<domain>/` (`probe=alb`), `/api/health/ready` (`app_ready`), `http://` to `https://` redirect (`alb_redirect`) |
| `blackbox_dns` | static, via `localhost:9115` | - | 5: `expense.<domain>` via 8.8.8.8 and via the VPC resolver; `frontend`/`backend`/`mysql.<domain>` via the VPC resolver |
| `mimir` (v1.5) | static, LTS private IP, **only with `enable_remote_write = true`** | 9009 | 1 (down = a warning in `monitoring_ready`, never a failure) |

Every series this Prometheus stores or sends carries `external_labels`
`cluster="expense-vm"`, `env="lab"` (they tell Mimir where the data came
from). With `enable_remote_write = true`, `remote_write` (name `mimir`) sends
live samples to `http://<lts private ip>:9009/api/v1/push`, dropping `go_.*`,
as Mimir tenant **`expense-vm`** (`X-Scope-OrgID` header, variable
`mimir_tenant_id`). The `Mimir` Grafana datasource sends the same header, so it
reads the same tenant. Mimir runs with `multitenancy_enabled: true` (install
doc), so every push and query must carry the header; without it Mimir answers
`401 no org id`. Ruler rules are per tenant too: `mimirtool rules load --id=expense-vm ...`.

| Dashboard (uid) | Shows |
|---|---|
| `expense-panels` | 7 panel types on the backend's `http_request_duration_seconds`: stat, gauge, bar gauge, time series, table, heatmap, state timeline |
| `node-use` | USE per host: CPU %, memory %, disk % per mount, hours until disk full, load 1/5/15, network RX/TX, disk I/O busy; variables `tier`, `instance` |
| `blackbox-probes` | probe up/down, certificate days left, HTTP status, DNS lookup time, HTTP request phases |
| `slo-vm` | "Expense SLOs (VM, edge: short windows + 15d)": per SLO the 15d SLI, the share of the 30-day budget spent in the last 15 days (approx., 50% = on pace), bad requests allowed vs spent (15d), burn rate now, burn rate by window (5m, 30m, 1h, 6h, 15d), the **alert pairs** panel (fast = lower of 5m/1h vs 14.4x, slow = lower of 30m/6h vs 6x), probe success (15d), active SLO alerts; the SLA panel is a note pointing to Mimir; default range 15 days |

All four are in the Grafana folder **Expense App**. `slo-vm` shows the
incidents as red regions (annotations tagged `synthetic-incident`). The SLA
report (`sla-report` in v1.4) is gone: an SLA is a calendar-month promise, so
it is rebuilt on Mimir by hand.
Grafana also gets an **Alertmanager** datasource (uid `alertmanager`, read-only
view of alerts and silences; Grafana's own alerting is not used).

## Alerts and SLOs

Prometheus evaluates every rule; Alertmanager only routes and delivers.

| File | Group | What |
|---|---|---|
| `recording.yml` | `node_recording_rules`, `backend_recording_rules` | CPU / memory / disk ratios per host; backend request rate, 5xx ratio, p99 |
| `alerts.yml` | `availability_alerts` | `TargetDown`, `MySQLDown`, `NginxDown`, `SiteDown` (critical); `TLSCertExpiringSoon` (warning) |
| | `host_alerts` | `HostHighCPU`, `HostHighMemory`, `HostDiskAlmostFull` (warning) |
| | `backend_alerts` | `BackendHighErrorRate` (critical), `BackendHighLatencyP99` (warning) |
| `slo-recording.yml` | `slo_recording_rules` (30 s) | objectives (99.5% availability, 99% under 500 ms), SLIs and burn rates over 5m / 30m / 1h / 6h |
| | `slo_recording_rules_15d` (1 m) | 15-day SLIs, `burn_rate15d`, and `budget_spent_15d:ratio` = share of the 30-day budget spent in 15 days (`burn_rate15d * 0.5`, assumes even traffic) |
| `slo-alerts.yml` | `slo_alerts` | `AvailabilitySLOFastBurn` / `LatencySLOFastBurn` (14.4x on 1h and 5m, critical), `...SlowBurn` (6x on 6h and 30m, warning), `AvailabilitySLO15dOverBudget` (15-day burn > 1x, warning) |

The 30-day rules (`slo_recording_rules_30d`, `AvailabilityErrorBudgetExhausted`)
are not on the edge any more: they belong in the Mimir ruler (install doc).

SLI: valid = backend API requests except `unmatched` and `/api/health/*`;
bad = 5xx only (a 4xx is the client's fault); slow = over 500 ms.

Routing (`alertmanager.yml.tftpl`): `severity=critical` → Slack **and** email,
`severity=warning` → Slack only; grouped by `alertname, job`, repeated every
4 h. Inhibit rules: `MySQLDown` and `AvailabilitySLOFastBurn` each silence
`BackendHighErrorRate` (one incident, one page). SLO alerts are never inhibited.

Unit tests (`config/prometheus/tests/`), run on the VM before every install:
`slo-tests.yml` (burn rates and the fast-burn page during a MySQL outage, health
checks ignored; the 15d group's arithmetic on 3 hours of data) and
`alerts-tests.yml` (live alerts ignore the synthetic history:
a stale `history="synthetic"` series does not fire `SiteDown`). To run them by
hand on the VM:

```bash
cd /etc/prometheus/tests && /opt/prometheus/promtool test rules *.yml
```

**Right after apply, `AvailabilitySLO15dOverBudget` fires** (warning, Slack
only). That is intended: the 14 synthetic days ran at 99.40% availability, a
15-day burn rate of 1.2x, so the last 15 days alone spent about 60% of the
30-day budget: on pace to break the SLO. The 30-day verdict lives in Mimir. It
repeats in `#aiops-alerts` every 4 hours (`repeat_interval`) until the
incidents age out of the 15-day window, or until someone silences it:

```bash
/opt/alertmanager/amtool --alertmanager.url=http://localhost:9093 silence add \
  alertname=AvailabilitySLO15dOverBudget --duration=24h --comment="error budget policy: release freeze"
```

Silencing it is part of the lesson too.

## Secrets (Alertmanager delivery)

```bash
cp secrets.auto.tfvars.example secrets.auto.tfvars   # git-ignored; Terraform loads *.auto.tfvars itself
```

| Variable | Sensitive | Rule |
|---|---|---|
| `slack_webhook_url` | yes | starts with `https://hooks.slack.com/services/` |
| `smtp_app_password` | yes | Gmail **app password**: exactly 16 letters/digits, no spaces |
| `smtp_from` | no | sender; also the SMTP login |
| `alert_email_to` | no | recipient of critical alerts |
| `slack_channel` | no | default `#aiops-alerts` |
| `smtp_smarthost` | no | default `smtp.gmail.com:587` |

How they travel, and what that means:
- **Never in userdata** (visible in the EC2 console). The two secrets go over
  SSH (file provisioners) into a 0700 folder in `/tmp`; the apply script
  installs them as `/etc/alertmanager/secrets/{slack_webhook,smtp_password}`
  (`root:alertmanager 0640`) and deletes the `/tmp` copies, even on failure.
  `alertmanager.yml` only points at them (`api_url_file`,
  `smtp_auth_password_file`).
- **State holds only their SHA-256** (in `triggers_replace`, so changing a
  secret re-runs `monitoring_config`). In plain text they exist only in your
  `secrets.auto.tfvars`.
- **A saved plan file (`terraform plan -out=...`) contains them.** Never commit
  or share one (`*.tfplan` is git-ignored).
- The email addresses are rendered into `alertmanager.yml` on the VM only,
  never into a committed file. The scripts never print a secret or that file.

## The synthetic 14 days

Before class, `apply` backfills **14 days** of believable backend traffic and
blackbox probes, ending one minute before Prometheus first started, with 4
incidents. 14, not 30: the edge keeps at most 15 days. The SLO recording rules
are backfilled too (`slo_recording_rules` every 5 min, `slo_recording_rules_15d`
every hour), so every 15-day panel and the burn-rate history is filled on day 1.

| Incident | When (IST) | What | Teaching story |
|---|---|---|---|
| `bad-deploy` | 12 days ago, 14:00, 40 min | 30% of requests return 500 | a release with a bug, rolled back |
| `mysql-down` | 9 days ago, 10:30, 25 min | every request 500, `app_ready` probe down | database outage: fast burn, page |
| `slow-db` | 6 days ago, 19:00, 4 h | median latency 0.35 s | missing index: latency budget, not availability |
| `flaky-dependency` | 4 to 2 days ago, 48 h | a few % of requests 500 (calibrated, about 2.2%) | slow burn: never pages, but quietly pushes the 15-day burn over 1x |

The 14 days end with availability at exactly **99.40%** (SLO 99.5%):
`burn_rate15d` ≈ 1.2, `budget_spent_15d` ≈ 0.6 (60% of the 30-day budget gone
in 15 days), so `AvailabilitySLO15dOverBudget` fires. Students also find that
the quiet 48-hour leak cost more budget than the loud 25-minute MySQL outage.

| What | Where |
|---|---|
| The incidents (single source of truth) | `config/prometheus/history/incidents.json` |
| Traffic model + calibration | `config/prometheus/history/generate_history.py` (stdlib only, fixed seed, `--days 14`: every apply gives the same history) |
| Rule passes for the backfill | `config/prometheus/history/split_rules.py` |
| Loader | step 4 of `templates/apply-monitoring-config.sh` |
| Numbers of the loaded history | `/var/lib/prometheus/.history-summary.json` on the VM (14-day SLIs, `burn_rate15d`, `budget_spent_15d` for both SLOs) |

- **Labelled honestly:** every synthetic raw series has `history="synthetic"`.
  The SLO rules sum the label away, so the history counts toward the SLO; raw
  panels show the label. Live alerts ignore it on their own: the synthetic
  series end before Prometheus starts, so they are stale (unit-tested).
- **It ages out, on purpose.** With 15-day retention the oldest synthetic day
  leaves the edge after about a day, and within about two weeks the 15d panels
  show only live data. That is the lesson: without long-term storage, history
  disappears.
- **It never reaches Mimir.** Remote write only sends live samples from the
  WAL; backfilled blocks are not sent. Mimir starts from the day remote write
  is switched on.
- **Loaded once:** the marker `/var/lib/prometheus/.history-loaded` stops later
  applies from loading it again. A failed load is retried from the start on the
  next apply, after deleting only the blocks it created.
- **Takes a few minutes** on the t3.small: generate about 0.4 GB of
  OpenMetrics, `promtool tsdb create-blocks-from openmetrics`, then
  `create-blocks-from rules` in 4 dependency passes, each loaded with
  Prometheus stopped and restarted. Progress is printed per step.
- **Switch it off** with `load_synthetic_history = false` in `terraform.tfvars`
  (Prometheus then starts empty). It is read at load time only: switching it
  off later does not remove history already loaded.

Example numbers (the script output is the source of truth): about 1.37 million
requests, availability SLI 99.40% (burn 1.2x, 60% of the 30-day budget spent),
latency SLI about 99.28% (burn 0.72x, 36% spent).

## Drills (SLO lab)

Run the load test from your machine first (see [loadtest/README.md](loadtest/README.md)):

```bash
BASE_URL=https://expense.<domain> VUS=20 DURATION=1800 node loadtest/expense-load.mjs
```

1. **MySQL outage.** On the mysql VM: `sudo systemctl stop mysqld`. Within a few
   minutes `MySQLDown` and `AvailabilitySLOFastBurn` fire (Slack + email; watch
   the fast pair cross 14.4x on the `slo-vm` *Alert pairs* panel);
   `BackendHighErrorRate` is **inhibited** (Alertmanager UI shows it as
   suppressed). `sudo systemctl start mysqld`: both resolve.
2. **Pipeline test, no outage.** On the monitoring VM:
   `/opt/alertmanager/amtool --alertmanager.url=http://localhost:9093 alert add PipelineTest severity=critical job=drill`
   arrives in Slack **and** email; with `severity=warning`, Slack only.
3. **Latency.** With `backend_extra_env = { ENABLE_DEBUG_API = "true", DEBUG_TOKEN = "<token>" }`:
   `curl -X POST https://expense.<domain>/api/debug/latency -H 'X-Debug-Token: <token>' -H 'Content-Type: application/json' -d '{"ms": 600}'`.
   Under load, `LatencySLOFastBurn` fires; the `slo-vm` latency budget drops.
   Reset with `-d '{"ms": 0}'`.
4. **Error budget policy.** Silence `AvailabilitySLO15dOverBudget` (above)
   and discuss what the team stops shipping until the budget recovers.

## Tags for EC2 service discovery

Every instance gets these tags (`Project=expense` comes from the provider's
`default_tags`, like `Environment=lab` and `ManagedBy=terraform`):

| Instance | `Monitoring` | `Project` | `Tier` | `Component` |
|---|---|---|---|---|
| `expense-mysql` | `true` | `expense` | `db` | `mysql` |
| `expense-backend` | `true` | `expense` | `backend` | `expense-service` |
| `expense-frontend` | `true` | `expense` | `frontend` | `nginx` |
| `expense-monitoring` | `true` | `expense` | `monitoring` | `prometheus` |
| `expense-lts` (v1.5) | `true` | `expense` | `lts` | `mimir` |

The `node` job has no `keep` rule: it scrapes every instance with
`Monitoring=true` and `Project=expense`. So the LTS VM appears there as
`tier="lts"` with **no change to the job**; the per-tier jobs (`nginx`,
`backend`, `mysql`) keep only their own `Tier` and ignore it.

In `ec2_sd_configs` they appear as `__meta_ec2_tag_Monitoring`,
`__meta_ec2_tag_Project`, `__meta_ec2_tag_Tier`, `__meta_ec2_tag_Component`
and `__meta_ec2_tag_Name` (tag keys are case-sensitive). They are also usable
as server-side `filters` (`tag:Monitoring`, `tag:Tier`, …).

`prometheus.yml.tftpl` filters on `tag:Monitoring=true` and
`tag:Project=<project>` server-side, then keeps per job on `Tier`. Credentials:
none in the file; the instance role `expense-prometheus` allows
`ec2:DescribeInstances` and `ec2:DescribeAvailabilityZones`.

## The LTS VM

| Setting | Value |
|---|---|
| Resource | `aws_instance.lts` (`lts.tf`) |
| Name / tags | `expense-lts`; `Monitoring=true`, `Project=expense`, `Tier=lts`, `Component=mimir`, plus `Environment`, `ManagedBy` |
| Type / disk | `lts_instance_type` (`t3.medium`), `lts_volume_size` (30 GB, at least 20) gp3 |
| Subnet | the monitoring VM's subnet (`expense-public-b`), public IP for SSH |
| IAM instance profile | **none**: attached by hand (install doc). `ignore_changes = [iam_instance_profile]` keeps a later apply from detaching it |
| Userdata (`templates/lts.sh.tftpl`) | AWS CLI and jq (skipped if present), node_exporter :9100, empty `/var/lib/mimir` and `/etc/mimir`, `/etc/motd` pointing to the install doc. **Nothing else**: no Mimir, no `mimirtool`, no unit |

Right after apply, from the monitoring VM: `nc -zv <lts private ip> 9009` is
**refused** (the port is open in the SG, nothing listens yet) and
`curl http://<lts private ip>:9100/metrics` works.

## What gets created

83 resources: 71 in AWS, 12 Terraform-only (4 passwords, 6 readiness checks, monitoring config, monitoring readiness).
Every taggable AWS resource gets `Project=expense`, `Environment=lab`,
`ManagedBy=terraform`, plus `Name` and `Tier`.

| Area | Terraform resource | AWS name / value | Tier tag | Count |
|---|---|---|---|---|
| **Network** | `aws_vpc.main` | `expense-vpc` (10.0.0.0/16, DNS support on) | `network` | 1 |
| | `aws_subnet.public["a"]`, `["b"]` | `expense-public-a` (10.0.1.0/24), `expense-public-b` (10.0.2.0/24), two AZs | `network` | 2 |
| | `aws_internet_gateway.main` | `expense-igw` | `network` | 1 |
| | `aws_route_table.public` | `expense-public-rt` (0.0.0.0/0 → IGW) | `network` | 1 |
| | `aws_route_table_association.public` | both subnets → `expense-public-rt` | | 2 |
| **Security groups** | `aws_security_group.alb` | `expense-alb-sg` | `edge` | 1 |
| | `aws_security_group.frontend` | `expense-frontend-sg` | `frontend` | 1 |
| | `aws_security_group.backend` | `expense-backend-sg` | `backend` | 1 |
| | `aws_security_group.mysql` | `expense-mysql-sg` | `db` | 1 |
| | `aws_security_group.monitoring` | `expense-monitoring-sg` | `monitoring` | 1 |
| | `aws_security_group.lts` (v1.5) | `expense-lts-sg` | `lts` | 1 |
| | `aws_vpc_security_group_ingress_rule.lts_ssh`, `.lts_from_monitoring` | 22 from `admin_cidr`; 9009 (Mimir) and 9100 from the monitoring SG | | 3 |
| | `aws_vpc_security_group_ingress_rule.monitoring_alertmanager_from_lts` | 9093 on the monitoring SG from `expense-lts-sg` (Mimir ruler → Alertmanager) | | 1 |
| | `aws_vpc_security_group_egress_rule.lts_all` | all outbound from `expense-lts-sg` (S3 over the internet: no gateway endpoint) | | 1 |
| | `aws_vpc_security_group_ingress_rule.*` | ALB 80, 443 from anywhere; frontend 80 from ALB SG; backend 8080 from frontend SG; mysql 3306 from backend SG; 22 from `admin_cidr` (your looked-up IP) on each of the 4 VMs | | 9 |
| | `aws_vpc_security_group_ingress_rule.monitoring` | 9100 on every VM, 9113 frontend, 9101 backend, 9104 mysql, 9090 monitoring; each from `admin_cidr`, the VPC CIDR and every `monitoring_cidrs` entry | | 16 (+8 per `monitoring_cidrs` entry) |
| | `aws_vpc_security_group_ingress_rule.monitoring_admin` | Grafana 3000, blackbox_exporter 9115 and Alertmanager 9093 on the monitoring VM, from `admin_cidr` **only** | | 3 |
| | `aws_vpc_security_group_egress_rule.all` | all outbound, one per SG | | 5 |
| **IAM** | `aws_iam_role.prometheus` | `expense-prometheus`, assumable by EC2 | `monitoring` | 1 |
| | `aws_iam_role_policy.prometheus_ec2_sd` | inline: `ec2:DescribeInstances`, `ec2:DescribeAvailabilityZones` | | 1 |
| | `aws_iam_instance_profile.prometheus` | `expense-prometheus`, attached to the monitoring VM | `monitoring` | 1 |
| **VMs** | `aws_instance.frontend` | `expense-frontend`, `t3.micro`, 20 GB gp3, nginx + React build, node + nginx exporters | `frontend` | 1 |
| | `aws_instance.backend` | `expense-backend`, `t3.micro`, 20 GB gp3, Node.js API, node_exporter | `backend` | 1 |
| | `aws_instance.mysql` | `expense-mysql`, `t3.micro`, 20 GB gp3, MySQL 8, node + mysqld exporters | `db` | 1 |
| | `aws_instance.monitoring` | `expense-monitoring`, `t3.small`, 60 GB gp3, Prometheus (15-day edge), blackbox_exporter, Grafana, Alertmanager, node_exporter | `monitoring` | 1 |
| | `aws_instance.lts` (v1.5) | `expense-lts`, `t3.medium`, 30 GB gp3, node_exporter only (Mimir by hand) | `lts` | 1 |
| **Load balancer** | `aws_lb.main` | `expense-alb` (internet-facing, both subnets) | `edge` | 1 |
| | `aws_lb_target_group.frontend` | `expense-frontend-tg` (HTTP 80, health check `/healthz`) | `edge` | 1 |
| | `aws_lb_target_group_attachment.frontend` | frontend instance → target group | | 1 |
| | `aws_lb_listener.https` | 443, TLS 1.3/1.2 policy, forwards to the target group | `edge` | 1 |
| | `aws_lb_listener.http` | 80, 301 redirect to HTTPS | `edge` | 1 |
| **TLS** | `aws_acm_certificate.app` | certificate for `expense.<domain>` | `edge` | 1 |
| | `aws_route53_record.cert_validation` | ACM DNS-validation CNAME | | 1 |
| | `aws_acm_certificate_validation.app` | waits until ACM issues the certificate | | 1 |
| **DNS** (in your existing zone) | `aws_route53_record.app` | `expense.<domain>` → ALB (alias) | | 1 |
| | `aws_route53_record.frontend` | `frontend.<domain>` → frontend private IP | | 1 |
| | `aws_route53_record.backend` | `backend.<domain>` → backend private IP | | 1 |
| | `aws_route53_record.mysql` | `mysql.<domain>` → mysql private IP | | 1 |
| **Secrets** (Terraform only, not in AWS) | `random_password.mysql_root`, `.db_app`, `.jwt_secret`, `.mysql_exporter` | MySQL root password, app DB password, JWT secret, mysqld_exporter's MySQL password | | 4 |
| **Readiness** (Terraform only) | `terraform_data.vm_ready["frontend"/"backend"/"mysql"/"monitoring"/"lts"]` | SSH in, wait for setup, fail on `FAILURE` | | 5 |
| | `terraform_data.app_ready` | `https://expense.<domain>/api/health/ready` must answer 200 | | 1 |
| **Monitoring config** (Terraform only) | `terraform_data.monitoring_config` | push `config/` and the 2 secrets, check + unit-test, install, reload; load the synthetic 14 days once; post the incident annotations | | 1 |
| | `terraform_data.monitoring_ready` | 20 targets up (the LTS node_exporter included), every probe succeeds, rules healthy (no 30d group), retention 15d, `external_labels` set, Alertmanager connected with the repo config, both Grafana datasources OK, 4 dashboards (`sla-report` absent), the synthetic 14 days verified, no unexpected alert firing | | 1 |

**Read, not created:** the Route53 hosted zone (`data.aws_route53_zone`), the
AMI (`data.aws_ami.joindevops`) and the availability zones.

**Not created on purpose:** no NAT gateway, no EC2 key pair (password SSH), no
Route53 record for Prometheus, Grafana or Alertmanager (open them by public
IP), no logs or traces, **no Mimir, S3 bucket or IAM role for the LTS VM**
(manual, install doc), no S3 gateway endpoint, no persistent
Prometheus volume (destroy loses the history; the next apply loads a fresh
synthetic 14 days), no TCP probe to
MySQL (its SG does not allow the monitoring VM on 3306), no Auto Scaling group,
no remote state.

**What costs money while it runs:** the ALB (hourly plus LCU), three t3.micro
instances, one t3.small (about twice a t3.micro's hourly price) and the
t3.medium LTS VM (about twice a t3.small), three 20 GB, one 30 GB and one 60 GB
gp3 volumes, and the public IPv4 addresses (ALB and instances). Once Mimir is
installed, its S3 bucket bills for storage and requests (small for this lab). Route53 queries are cents. ACM certificates and IAM are free.

## Prerequisites

- AWS credentials configured (`aws sts get-caller-identity` works), allowed to
  create IAM roles and instance profiles (new in v1.2).
- A **Route53 public hosted zone** for your domain, already delegated.
- Terraform ≥ 1.6.
- No SSH key needed: the course AMI uses `ec2-user` / `DevOps321`.
- The three app repos reachable over HTTPS (public), with the code on `main`.
- The VMs download the exporters and Prometheus from GitHub releases, and
  Grafana from `dl.grafana.com` (they have public IPs and full outbound access).

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars          # fill in domain, repo URLs/refs
cp secrets.auto.tfvars.example secrets.auto.tfvars    # Slack webhook, Gmail app password, addresses
terraform init
terraform apply
```

**`admin_cidr` is looked up, not typed.** Leave it unset and every plan/apply
reads this machine's public IP from `https://checkip.amazonaws.com` (the
`hashicorp/http` provider) and allows `<ip>/32` for SSH, Prometheus, Grafana,
blackbox and the exporters (`terraform output admin_cidr` shows it). If your IP
changes, the next `terraform apply` replaces just those security group rules,
nothing else. Set `admin_cidr = "<cidr>"` only to pin a fixed range (an office
network) or when the lookup can't work (HTTPS proxy, VPN with a different exit
IP than your browser).

Takes about 25–30 minutes (the synthetic 14 days add a few). Apply finishes in this order:
1. Network, security groups, IAM role, certificate (validated through Route53).
2. `mysql` VM → `mysql.<domain>` → `backend` VM → `backend.<domain>` →
   `frontend` VM. Each VM waits for its upstream's record to exist first:
   a lookup of a name that doesn't exist yet would be cached as "no such name"
   for up to 15 minutes.
3. `monitoring` VM, once the three app VMs and the ALB exist. Its userdata
   grows the disk, then installs node_exporter, Prometheus (15d / 8 GB
   retention; writes `/var/lib/prometheus/.first-start` on its first start),
   blackbox_exporter, Grafana and Alertmanager. The `lts` VM boots in
   parallel (node_exporter, AWS CLI, jq).
4. Readiness: per VM, SSH in, wait for setup, and fail if
   `/var/log/expense/setup.log` has a `FAILURE`. Each exporter must answer with
   real data (`node_load1`, `mysql_up 1`, `nginx_up 1`, the backend's
   `expense_backend_build_info`, Prometheus `/-/ready`).
5. `monitoring_config`: render `config/`, upload it with the secrets, check
   (including the rule unit tests and `amtool check-config`), install, reload;
   then load the synthetic 14 days (first apply only) and post the incident
   annotations.
6. End to end: from the frontend VM, `https://expense.<domain>/api/health/ready`
   must answer 200 within about 5 minutes, or the apply fails.
7. `monitoring_ready`: on the monitoring VM, every 10 s for up to 10 minutes:
   all 20 targets up (21 with remote write; a down `mimir` target only warns),
   `min(probe_success) == 1`, every rule healthy, groups `slo_recording_rules`,
   `slo_recording_rules_15d`, `slo_alerts` present and `slo_recording_rules_30d`
   absent, retention flag `15d`, `cluster: expense-vm` in the running config,
   Alertmanager healthy, connected to Prometheus and running the repo's config,
   both Grafana datasources working, the 4 dashboards present and `sla-report`
   absent; after a fresh load also: the 15-day SLIs in Prometheus within
   0.0005 of the summary's 14-day SLIs, the burn-rate history backfilled
   (> 3800 samples in 14d, the `mysql-down` spike > 100x), 4 incident
   annotations; and no alert firing except `AvailabilitySLO15dOverBudget`.
   With `enable_remote_write = true` it also checks remote write, but only
   **warns** ("Mimir not reachable yet? Follow the install doc.") if samples
   fail or none were sent. Otherwise the apply fails and prints the last check.

Outputs: `app_url`, `prometheus_url`, `grafana_url`, `alertmanager_url`,
`slo_dashboard_url`, `blackbox_url`, `ssh_commands`, `tier_hostnames`,
`private_ips`, `instance_tags`, `lts_private_ip`, `lts_public_ip`, `lts_ssh`,
`mimir_push_url`, `mimir_query_url`, and
(sensitive) `grafana_admin_password`, `db_password`, `mysql_root_password`,
`jwt_secret`, `mysql_exporter_password`:

```bash
terraform output prometheus_url    # http://<public ip>:9090, from admin_cidr only
terraform output grafana_url       # http://<public ip>:3000, from admin_cidr only
terraform output alertmanager_url  # http://<public ip>:9093, from admin_cidr only
terraform output slo_dashboard_url # http://<public ip>:3000/d/slo-vm
terraform output lts_ssh           # ssh ec2-user@<lts public ip>, password DevOps321
terraform output mimir_push_url    # http://<lts private ip>:9009/api/v1/push (inside the VPC)
terraform output blackbox_url      # http://<public ip>:9115, from admin_cidr only
terraform output ssh_commands      # ssh ec2-user@<public ip>, password DevOps321
terraform output -raw db_password
```

**Grafana login:** `admin` / `admin` (lab only, like the SSH password); Grafana
offers to change it at the first login. The password in `grafana.ini` is only
applied when Grafana creates its database on first start. If you change it (in
the UI, or with
`sudo -u grafana /opt/grafana/bin/grafana cli --homepath /opt/grafana --config /etc/grafana/grafana.ini admin reset-admin-password <new>`),
set `grafana_admin_password = "<new>"` in `terraform.tfvars` too:
`monitoring_ready` logs in with it.

Then put load on the app so the dashboards fill: see [loadtest/README.md](loadtest/README.md).

## Deploy new app code

Each VM clones its repo's `main` branch (`*_repo_ref`) once, when it is
created. New commits on `main` are **not** picked up automatically: Terraform
only sees that `"main"` hasn't changed. To redeploy a tier with the latest
`main`, rebuild just that VM:

```bash
terraform apply -replace=aws_instance.backend    # or .frontend / .mysql
```

Its Route53 record follows the new private IP and the other VMs are untouched.
Service discovery picks up the new instance on its next refresh (60 s by
default); the old one disappears from the targets. Counters on the new VM start
from 0, which `rate()` / `increase()` handle as a reset.

Changing a `*_repo_ref` to another branch (or tag) and applying does the same.
So does changing an exporter, Prometheus or Grafana version variable: it
re-renders that VM's userdata, which replaces the VM (on the monitoring VM, that
loses the Prometheus history). Monitoring **config** changes never do that: see
[Monitoring config as code](#monitoring-config-as-code).

Extra backend settings go in `backend_extra_env` (written as-is into
`/etc/expense/backend.env`, overriding earlier values):

```hcl
backend_extra_env = {
  ENABLE_DEBUG_API = "true"
  DEBUG_TOKEN      = "change-me-please"
}
```

The backend env file always gets `APP_REF=<backend_repo_ref>`, which the app
reports in `expense_backend_build_info`. If you set `METRICS_PORT` here, the
security group and the setup check follow it.

## On the VMs

| | frontend | backend | mysql | monitoring | lts (v1.5) |
|---|---|---|---|---|---|
| Hostname | `expense-frontend` | `expense-backend` | `expense-mysql` | `expense-monitoring` | `expense-lts` |
| App directory | `/opt/expense/frontend` (build), `/usr/share/nginx/html` (served) | `/opt/expense/backend` | `/opt/expense/mysql` (migrations) | | |
| Service | `nginx` | `expense-backend` (user `expense`) | `mysqld` | `prometheus`, `blackbox_exporter`, `grafana`, `alertmanager` (each its own user) | none from Terraform (Mimir by hand) |
| Config | `/etc/nginx/conf.d/expense.conf` | `/etc/expense/backend.env` (600) | `/etc/my.cnf.d/zz-expense.cnf` | `/etc/prometheus` (+ `rules/`, `tests/`), `/etc/blackbox_exporter`, `/etc/grafana`, `/etc/alertmanager` (+ `secrets/`, 0750), `/etc/default/alertmanager` (from `config/`) | `/etc/mimir` (empty) |
| Data | | | | `/var/lib/prometheus` (+ `.first-start`, `.history-loaded`, `.history-summary.json`), `/var/lib/grafana`, `/var/lib/alertmanager` | `/var/lib/mimir` (empty) |
| Exporters | `node_exporter`, `nginx_exporter` | `node_exporter` | `node_exporter`, `mysqld_exporter` | `node_exporter` | `node_exporter` |
| Setup log | `/var/log/expense/setup.log` | same | same | same, plus `/var/log/expense/monitoring-config.log` | same |
| Disk | 20 GB | 20 GB | 20 GB | 60 GB: `/` 16 GB, `/var` 22 GB (Prometheus TSDB ≤ 8 GB) | 30 GB |
| Swap | the AMI's `RootVG-swapVol`, 2 GB | same | same | same | same |

Exporters and Prometheus come from the GitHub release tarballs, checked
against the release's SHA-256 checksums file. Grafana publishes no checksums
file, so its SHA-256 is pinned in `grafana_sha256`. All are laid out like the
manual scripts in `docs/` and the Grafana manual install doc:

```
/opt/<name>-<version>/   the release, owned by system user <name>
/opt/<name>              symlink to it; the systemd unit runs /opt/<name>/...
```

| Port | What | VM | Version variable | Checked at setup |
|---|---|---|---|---|
| 9100 | node_exporter | all | `node_exporter_version` (1.12.1) | `node_load1` present |
| 9101 | backend app metrics (built into the app) | backend | – | `expense_backend_build_info` present |
| 9104 | mysqld_exporter | mysql | `mysqld_exporter_version` (0.21.0) | `mysql_up 1` |
| 9113 | NGINX Prometheus exporter | frontend | `nginx_exporter_version` (1.5.3) | `nginx_up 1` |
| 9090 | Prometheus | monitoring | `prometheus_version` (3.16.0) | `/-/ready` |
| 9115 | blackbox_exporter | monitoring | `blackbox_exporter_version` (0.29.1) | `blackbox_exporter_build_info` present |
| 9093 | Alertmanager | monitoring | `alertmanager_version` (0.34.1) | `/-/healthy` |
| 9009 | Grafana Mimir (installed **by hand**) | lts | – (install doc) | – (`monitoring_ready` warns only) |
| 3000 | Grafana | monitoring | `grafana_version` (13.3.2), `grafana_build` (44555861735), `grafana_sha256` | `/api/health` shows `"database": "ok"` |

Details:
- **mysqld_exporter** logs in as `'exporter'@'127.0.0.1'` (`PROCESS`,
  `REPLICATION CLIENT`, `SELECT`, max 3 connections), password from
  `random_password.mysql_exporter`, stored in `/etc/mysqld_exporter/.my.cnf`
  (600).
- **nginx exporter** reads `http://127.0.0.1:8081/stub_status`, a separate
  nginx server bound to localhost only (`/etc/nginx/conf.d/stub_status.conf`,
  `access_log off`). Each scrape still adds 1 to nginx's request counter, as
  do the ALB health checks.
- Monitoring ports are open from `admin_cidr`, the VPC CIDR (10.0.0.0/16) and
  any `monitoring_cidrs`. From your machine:
  `curl http://<public ip>:9100/metrics`. Grafana (3000), blackbox_exporter
  (9115) and Alertmanager (9093) are open from `admin_cidr` only. On the LTS
  VM, 9009 and 9100 are open **from the monitoring SG only** (not from your
  machine); 9093 on the monitoring VM is also open from the LTS SG.
- firewalld is inactive on this AMI. If it is running, the scripts open each
  port there too.

## Destroy

```bash
terraform destroy
```

Removes everything Terraform created, including the LTS VM, the Route53
records and the IAM role it created. The hosted zone itself is untouched.

**Not removed:** the S3 bucket, IAM role, policy and instance profile you
created by hand for Mimir. Delete them by hand (install doc, *Clean up*); the
S3 bucket bills for its storage until then. Terminating the LTS VM releases
the hand-attached role; it does not delete it.

## Troubleshooting

| Symptom | Look at |
|---|---|
| Apply fails at `terraform_data.vm_ready["<tier>"]` | The output shows the tail of that VM's `setup.log`. SSH in: `sudo less /var/log/expense/setup.log`, `sudo cloud-init status --long` |
| `download ... FAILURE` / `verify SHA-256 ... FAILURE` | The version variable names a release that doesn't exist, or GitHub was unreachable. Check the URL in the log |
| `... answers on :<port> ... FAILURE` | `systemctl status <name>`, `journalctl -u <name> -n 50`. mysqld_exporter: `mysql_up 0` means its login failed. nginx exporter: `curl http://127.0.0.1:8081/stub_status` |
| `clone ... FAILURE` | The repo URL is wrong or private, or the `*_repo_ref` branch doesn't exist on GitHub |
| Backend never ready | On the backend: `journalctl -u expense-backend -n 100`; `getent hosts mysql.<domain>`; on mysql: `systemctl status mysqld` |
| 502 from the app | On the frontend: `getent hosts backend.<domain>`, `curl -v http://backend.<domain>:8080/api/health/live`, `sudo tail /var/log/nginx/error.log` |
| Apply fails at `app_ready` | DNS or the ALB: `dig expense.<domain>`, target group health in the console |
| EC2 SD finds nothing | Prometheus log: `journalctl -u prometheus -n 50` (`UnauthorizedOperation` = role not attached; check `region`). Status → Service Discovery in the UI shows the discovered labels before relabelling |
| Apply fails at `monitoring_config` | The output names the failed check (`promtool check rules` / `test rules`, `promtool check config`, `amtool check-config`, `--config.check`, a secret's length, YAML/JSON parse). Nothing was installed; fix the file in `config/` (or `secrets.auto.tfvars`) and apply again. On the VM: `sudo less /var/log/expense/monitoring-config.log` |
| Apply fails in the history step | The log names the step (`generate_history.py`, `create-blocks-from openmetrics`, a rules pass). `.history-loaded` was not written and the failed provisioner tainted `monitoring_config`, so the next `terraform apply` retries it, after removing only the blocks the failed run created. Disk: `df -h /var /var/tmp` |
| Slack or email never arrives | Alertmanager UI → Status shows the loaded config; `journalctl -u alertmanager -n 50` shows delivery errors (`invalid_token` / `no_service` = webhook, `535` = Gmail app password or `smtp_from`). Test with drill 2 |
| `AvailabilitySLO15dOverBudget` every 4 hours | Intended after the synthetic 14 days: silence it (see [Alerts and SLOs](#alerts-and-slos)) |
| `prometheus_retention_time` validation error | The edge keeps at most 15 days (`1d` to `15d`). Longer history belongs in Mimir |
| `monitoring_ready` prints `WARNING ... Mimir not reachable yet?` | `enable_remote_write = true` but Mimir is not answering on `expense-lts:9009`. Not a failure: finish the install doc. On the LTS VM: `systemctl status mimir`, `curl localhost:9009/ready` |
| Apply fails at `monitoring_ready` | The last check lists each target that is not up with its `lastError`, the failing probes, unhealthy rules, Alertmanager status, the datasource health, missing dashboards, the history numbers and any unexpected firing alert. Prometheus: Status > Targets; the blackbox page (`blackbox_url`) shows each probe's debug log |
| `GROW_DISK` / `lvextend` fails | `monitoring_volume_size` too small (50 or more), or the AMI's LVM layout changed: `lsblk`, `sudo vgs`, `sudo lvs` |
| Grafana login fails / `monitoring_ready` gets 401 | The admin password was changed: set `grafana_admin_password` to match |
| Certificate validation hangs | The hosted zone isn't the one your registrar delegates to (NS records mismatch) |
| `Error: no matching Route 53 Hosted Zone` | `domain_name` must be an existing public hosted zone in this account |
