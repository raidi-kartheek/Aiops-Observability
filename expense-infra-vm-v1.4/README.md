# expense-infra-vm-v1.4

One `terraform apply` brings up the 3-tier Expense app on EC2, reachable over
HTTPS at `https://expense.<your-domain>`, **with the complete monitoring lab**:
Prometheus scraping every exporter through EC2 service discovery, blackbox
probes, recording and alerting rules (SLO burn-rate alerts included),
Alertmanager delivering to Slack and Gmail, Grafana with 5 dashboards, and a
**30-day synthetic history** loaded before class. Students open Grafana and see
a full month right away: budget burn-down, SLA verdict, incident days. Live
traffic continues on top of it. The apply returns only when all of it works,
with no manual step. `terraform destroy` removes everything.

Built as an exact copy of `expense-infra-vm-v1.3` plus the files below; v1.3
stays unchanged. Ships as tag `session-NN` (TBD).

**What v1.4 adds to v1.3:**

| Area | v1.3 | v1.4 |
|---|---|---|
| Prometheus retention | 15 d | **35 d + 8 GB cap** (30-day SLO window + margin) |
| Monitoring disk | 50 GB, `/var` 12 GB | **60 GB, `/var` 22 GB**: the 8 GB TSDB + 6 GB headroom (WAL, history work dir, Grafana); plan fails if the cap does not fit |
| Prometheus rules | None | node/backend recording rules, availability/host/backend alerts, SLO recording rules + multi-window burn-rate alerts; unit-tested with `promtool test rules` on the VM before every install |
| Alertmanager | Not installed | 0.34.1 on the monitoring VM, :9093; critical → Slack + email, warning → Slack; inhibit rules |
| Secrets | – | 4 variables from the git-ignored `secrets.auto.tfvars`, pushed over SSH to `/etc/alertmanager/secrets/` |
| History | Starts empty | 30 days of synthetic traffic with 4 incidents, backfilled once; the SLO rules backfilled too |
| Grafana | 3 dashboards, Prometheus datasource | + `slo-vm`, `sla-report`; Alertmanager datasource; incident annotations |
| Ports | 9090, 3000, 9115 | + 9093 from `admin_cidr` only |

See [Alerts and SLOs](#alerts-and-slos), [Secrets](#secrets-alertmanager-delivery)
and [The synthetic month](#the-synthetic-month).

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
> v1, v1.2, v1.3 and v1.4 create the same names (ALB, IAM role, Route53 records, VMs).
> Run only one of them at a time: destroy v1.3 before applying v1.4.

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

            expense-monitoring (public IP)         Prometheus :9090 (config from config/)
                                                   blackbox_exporter :9115 (probes expense.<domain>
                                                     over HTTPS/HTTP, DNS via 8.8.8.8 and the VPC resolver)
                                                   Grafana :3000 (2 datasources + 5 dashboards)
                                                   Alertmanager :9093 (→ Slack, Gmail)
                                                   rules: recording, alerts, SLOs
                                                   + node_exporter :9100
                                                   discovers the VMs above via the EC2 API,
                                                   scrapes them over private IPs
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
| `config/grafana/dashboards/*.json` | `/var/lib/grafana/dashboards/` | JSON parses | none (rescanned every 30 s) |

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
| `node` | EC2 SD, `Monitoring=true`, `Project=expense` | 9100 | 4 |
| `nginx` | EC2 SD, keep `Tier=frontend` | 9113 | 1 |
| `backend` | EC2 SD, keep `Tier=backend` | 9101 | 1 |
| `mysql` | EC2 SD, keep `Tier=db` | 9104 | 1 |
| `blackbox_exporter` | static `localhost` | 9115 | 1 |
| `grafana` | static `localhost` | 3000 | 1 |
| `alertmanager` | static `localhost` | 9093 | 1 |
| `blackbox_http` | static, via `localhost:9115` | - | 3: `https://expense.<domain>/` (`probe=alb`), `/api/health/ready` (`app_ready`), `http://` to `https://` redirect (`alb_redirect`) |
| `blackbox_dns` | static, via `localhost:9115` | - | 5: `expense.<domain>` via 8.8.8.8 and via the VPC resolver; `frontend`/`backend`/`mysql.<domain>` via the VPC resolver |

| Dashboard (uid) | Shows |
|---|---|
| `expense-panels` | 7 panel types on the backend's `http_request_duration_seconds`: stat, gauge, bar gauge, time series, table, heatmap, state timeline |
| `node-use` | USE per host: CPU %, memory %, disk % per mount, hours until disk full, load 1/5/15, network RX/TX, disk I/O busy; variables `tier`, `instance` |
| `blackbox-probes` | probe up/down, certificate days left, HTTP status, DNS lookup time, HTTP request phases |
| `slo-vm` | availability and latency SLOs: SLI, error budget gauge and burn-down, burn rate by window, blackbox SLI, SLA verdict, active SLO alerts; default range 30 days |
| `sla-report` | the customer view: rolling 30 days ("SLA MET" / "SLA BREACHED"), calendar month to date, last 7 days, daily availability and daily p99 bars, both budgets left, the credit table, the incident list; default range 30 days |

All five are in the Grafana folder **Expense App**. `slo-vm` and `sla-report`
show the incidents as red regions (annotations tagged `synthetic-incident`).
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
| | `slo_recording_rules_30d` (1 m) | 30-day SLIs and error budget remaining |
| `slo-alerts.yml` | `slo_alerts` | `AvailabilitySLOFastBurn` / `LatencySLOFastBurn` (14.4x on 1h and 5m, critical), `...SlowBurn` (6x on 6h and 30m, warning), `AvailabilityErrorBudgetExhausted` (warning) |

SLI: valid = backend API requests except `unmatched` and `/api/health/*`;
bad = 5xx only (a 4xx is the client's fault); slow = over 500 ms.

Routing (`alertmanager.yml.tftpl`): `severity=critical` → Slack **and** email,
`severity=warning` → Slack only; grouped by `alertname, job`, repeated every
4 h. Inhibit rules: `MySQLDown` and `AvailabilitySLOFastBurn` each silence
`BackendHighErrorRate` (one incident, one page). SLO alerts are never inhibited.

Unit tests (`config/prometheus/tests/`), run on the VM before every install:
`slo-tests.yml` (burn rates and the fast-burn page during a MySQL outage, health
checks ignored) and `alerts-tests.yml` (live alerts ignore the synthetic month:
a stale `history="synthetic"` series does not fire `SiteDown`). To run them by
hand on the VM:

```bash
cd /etc/prometheus/tests && /opt/prometheus/promtool test rules *.yml
```

**Right after apply, `AvailabilityErrorBudgetExhausted` fires** (warning, Slack
only). That is intended: after the synthetic month the 30-day availability
budget really is negative (−20%). It is the hook for the error budget policy
lesson. It repeats in `#aiops-alerts` every 4 hours (`repeat_interval`) until
the incidents age out of the 30-day window, or until someone silences it:

```bash
/opt/alertmanager/amtool --alertmanager.url=http://localhost:9093 silence add \
  alertname=AvailabilityErrorBudgetExhausted --duration=24h --comment="error budget policy: release freeze"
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

## The synthetic month

Before class, `apply` backfills 30 days of believable backend traffic and
blackbox probes, ending one minute before Prometheus first started, with 4
incidents. The SLO recording rules are backfilled too, so every 30-day panel
and the burn-rate history is filled on day 1.

| Incident | When (IST) | What | Teaching story |
|---|---|---|---|
| `bad-deploy` | 24 days ago, 14:00, 40 min | 30% of requests return 500 | a release with a bug, rolled back |
| `mysql-down` | 17 days ago, 10:30, 25 min | every request 500, `app_ready` probe down | database outage: fast burn, page |
| `slow-db` | 9 days ago, 19:00, 4 h | median latency 0.35 s | missing index: latency budget, not availability |
| `flaky-dependency` | 6 to 3 days ago, 72 h | a few % of requests 500 (calibrated, about 4.6%) | slow burn: never pages, but quietly breaks the SLO |

The month ends with the **SLO broken while the SLA holds**: availability
99.40% (SLO 99.5%, budget −20%), SLA 99.0% met. The team must act; the customer
contract is safe. That gap is what the SLO is for. Students also find that the
quiet 72-hour leak cost more budget than the loud 25-minute MySQL outage.

| What | Where |
|---|---|
| The incidents (single source of truth) | `config/prometheus/history/incidents.json` |
| Traffic model + calibration | `config/prometheus/history/generate_history.py` (stdlib only, fixed seed: every apply gives the same month) |
| Rule passes for the backfill | `config/prometheus/history/split_rules.py` |
| Loader | step 4 of `templates/apply-monitoring-config.sh` |
| Numbers of the loaded month | `/var/lib/prometheus/.history-summary.json` on the VM |

- **Labelled honestly:** every synthetic raw series has `history="synthetic"`.
  The SLO rules sum the label away, so the month counts toward the SLO; raw
  panels show the label. Live alerts ignore it on their own: the synthetic
  series end before Prometheus starts, so they are stale (unit-tested).
- **Loaded once:** the marker `/var/lib/prometheus/.history-loaded` stops later
  applies from loading it again. A failed load is retried from the start on the
  next apply, after deleting only the blocks it created.
- **Takes several minutes** on the t3.small: generate about 0.8 GB of
  OpenMetrics, `promtool tsdb create-blocks-from openmetrics`, then
  `create-blocks-from rules` in 3 dependency passes, each loaded with
  Prometheus stopped and restarted. Progress is printed per step.
- **Switch it off** with `load_synthetic_history = false` in `terraform.tfvars`
  (Prometheus then starts empty, as in v1.3). It is read at load time only:
  switching it off later does not remove a month already loaded.

Example numbers (the script output is the source of truth): about 2.95 million
requests, availability SLI 99.40%, availability budget −20%, latency SLI about
99.44%, latency budget about 44% left.

## Drills (SLO lab)

Run the load test from your machine first (see [loadtest/README.md](loadtest/README.md)):

```bash
BASE_URL=https://expense.<domain> VUS=20 DURATION=1800 node loadtest/expense-load.mjs
```

1. **MySQL outage.** On the mysql VM: `sudo systemctl stop mysqld`. Within a few
   minutes `MySQLDown` and `AvailabilitySLOFastBurn` fire (Slack + email);
   `BackendHighErrorRate` is **inhibited** (Alertmanager UI shows it as
   suppressed). `sudo systemctl start mysqld`: both resolve.
2. **Pipeline test, no outage.** On the monitoring VM:
   `/opt/alertmanager/amtool --alertmanager.url=http://localhost:9093 alert add PipelineTest severity=critical job=drill`
   arrives in Slack **and** email; with `severity=warning`, Slack only.
3. **Latency.** With `backend_extra_env = { ENABLE_DEBUG_API = "true", DEBUG_TOKEN = "<token>" }`:
   `curl -X POST https://expense.<domain>/api/debug/latency -H 'X-Debug-Token: <token>' -H 'Content-Type: application/json' -d '{"ms": 600}'`.
   Under load, `LatencySLOFastBurn` fires; the `slo-vm` latency budget drops.
   Reset with `-d '{"ms": 0}'`.
4. **Error budget policy.** Silence `AvailabilityErrorBudgetExhausted` (above)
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

In `ec2_sd_configs` they appear as `__meta_ec2_tag_Monitoring`,
`__meta_ec2_tag_Project`, `__meta_ec2_tag_Tier`, `__meta_ec2_tag_Component`
and `__meta_ec2_tag_Name` (tag keys are case-sensitive). They are also usable
as server-side `filters` (`tag:Monitoring`, `tag:Tier`, …).

`prometheus.yml.tftpl` filters on `tag:Monitoring=true` and
`tag:Project=<project>` server-side, then keeps per job on `Tier`. Credentials:
none in the file; the instance role `expense-prometheus` allows
`ec2:DescribeInstances` and `ec2:DescribeAvailabilityZones`.

## What gets created

75 resources: 64 in AWS, 11 Terraform-only (4 passwords, 5 readiness checks, monitoring config, monitoring readiness).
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
| | `aws_instance.monitoring` | `expense-monitoring`, `t3.small`, 60 GB gp3, Prometheus, blackbox_exporter, Grafana, Alertmanager, node_exporter | `monitoring` | 1 |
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
| **Readiness** (Terraform only) | `terraform_data.vm_ready["frontend"/"backend"/"mysql"/"monitoring"]` | SSH in, wait for setup, fail on `FAILURE` | | 4 |
| | `terraform_data.app_ready` | `https://expense.<domain>/api/health/ready` must answer 200 | | 1 |
| **Monitoring config** (Terraform only) | `terraform_data.monitoring_config` | push `config/` and the 2 secrets, check + unit-test, install, reload; load the synthetic month once; post the incident annotations | | 1 |
| | `terraform_data.monitoring_ready` | 19 targets up, every probe succeeds, rules healthy, Alertmanager connected with the repo config, both Grafana datasources OK, 5 dashboards, the synthetic month verified, no unexpected alert firing | | 1 |

**Read, not created:** the Route53 hosted zone (`data.aws_route53_zone`), the
AMI (`data.aws_ami.joindevops`) and the availability zones.

**Not created on purpose:** no NAT gateway, no EC2 key pair (password SSH), no
Route53 record for Prometheus, Grafana or Alertmanager (open them by public
IP), no logs or traces, no long-term storage or remote_write, no persistent
Prometheus volume (destroy loses the history; the next apply loads a fresh
synthetic month), no TCP probe to
MySQL (its SG does not allow the monitoring VM on 3306), no Auto Scaling group,
no remote state.

**What costs money while it runs:** the ALB (hourly plus LCU), three t3.micro
instances and one t3.small (about twice a t3.micro's hourly price), three 20 GB
and one 60 GB gp3 volumes, and the public IPv4 addresses (ALB and instances). Route53 queries are cents. ACM certificates and IAM are free.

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

Takes about 25–30 minutes (the synthetic month adds several). Apply finishes in this order:
1. Network, security groups, IAM role, certificate (validated through Route53).
2. `mysql` VM → `mysql.<domain>` → `backend` VM → `backend.<domain>` →
   `frontend` VM. Each VM waits for its upstream's record to exist first:
   a lookup of a name that doesn't exist yet would be cached as "no such name"
   for up to 15 minutes.
3. `monitoring` VM, once the three app VMs and the ALB exist. Its userdata
   grows the disk, then installs node_exporter, Prometheus (35 d / 8 GB
   retention; writes `/var/lib/prometheus/.first-start` on its first start),
   blackbox_exporter, Grafana and Alertmanager.
4. Readiness: per VM, SSH in, wait for setup, and fail if
   `/var/log/expense/setup.log` has a `FAILURE`. Each exporter must answer with
   real data (`node_load1`, `mysql_up 1`, `nginx_up 1`, the backend's
   `expense_backend_build_info`, Prometheus `/-/ready`).
5. `monitoring_config`: render `config/`, upload it with the secrets, check
   (including the rule unit tests and `amtool check-config`), install, reload;
   then load the synthetic month (first apply only) and post the incident
   annotations.
6. End to end: from the frontend VM, `https://expense.<domain>/api/health/ready`
   must answer 200 within about 5 minutes, or the apply fails.
7. `monitoring_ready`: on the monitoring VM, every 10 s for up to 10 minutes:
   all 19 targets up, `min(probe_success) == 1`, every rule healthy,
   Alertmanager healthy, connected to Prometheus and running the repo's config,
   both Grafana datasources working, the 5 dashboards present; after a fresh
   month also: the 30-day SLIs in Prometheus within 0.0005 of
   `.history-summary.json`, the burn-rate history backfilled (> 8000 samples,
   the `mysql-down` spike > 100x), 4 incident annotations; and no alert firing
   except `AvailabilityErrorBudgetExhausted`. Otherwise the apply fails and
   prints the last check.

Outputs: `app_url`, `prometheus_url`, `grafana_url`, `alertmanager_url`,
`sla_dashboard_url`, `slo_dashboard_url`, `blackbox_url`,
`ssh_commands`, `tier_hostnames`, `private_ips`, `instance_tags`, and
(sensitive) `grafana_admin_password`, `db_password`, `mysql_root_password`,
`jwt_secret`, `mysql_exporter_password`:

```bash
terraform output prometheus_url    # http://<public ip>:9090, from admin_cidr only
terraform output grafana_url       # http://<public ip>:3000, from admin_cidr only
terraform output alertmanager_url  # http://<public ip>:9093, from admin_cidr only
terraform output sla_dashboard_url # http://<public ip>:3000/d/sla-report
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

| | frontend | backend | mysql | monitoring |
|---|---|---|---|---|
| Hostname | `expense-frontend` | `expense-backend` | `expense-mysql` | `expense-monitoring` |
| App directory | `/opt/expense/frontend` (build), `/usr/share/nginx/html` (served) | `/opt/expense/backend` | `/opt/expense/mysql` (migrations) | |
| Service | `nginx` | `expense-backend` (user `expense`) | `mysqld` | `prometheus`, `blackbox_exporter`, `grafana`, `alertmanager` (each its own user) |
| Config | `/etc/nginx/conf.d/expense.conf` | `/etc/expense/backend.env` (600) | `/etc/my.cnf.d/zz-expense.cnf` | `/etc/prometheus` (+ `rules/`, `tests/`), `/etc/blackbox_exporter`, `/etc/grafana`, `/etc/alertmanager` (+ `secrets/`, 0750), `/etc/default/alertmanager` (from `config/`) |
| Data | | | | `/var/lib/prometheus` (+ `.first-start`, `.history-loaded`, `.history-summary.json`), `/var/lib/grafana`, `/var/lib/alertmanager` |
| Exporters | `node_exporter`, `nginx_exporter` | `node_exporter` | `node_exporter`, `mysqld_exporter` | `node_exporter` |
| Setup log | `/var/log/expense/setup.log` | same | same | same, plus `/var/log/expense/monitoring-config.log` |
| Disk | 20 GB | 20 GB | 20 GB | 60 GB: `/` 16 GB, `/var` 22 GB (Prometheus TSDB ≤ 8 GB) |
| Swap | the AMI's `RootVG-swapVol`, 2 GB | same | same | same |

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
  (9115) and Alertmanager (9093) are open from `admin_cidr` only.
- firewalld is inactive on this AMI. If it is running, the scripts open each
  port there too.

## Destroy

```bash
terraform destroy
```

Removes everything, including the Route53 records and the IAM role it created.
The hosted zone itself is untouched.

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
| `AvailabilityErrorBudgetExhausted` every 4 hours | Intended after the synthetic month: silence it (see [Alerts and SLOs](#alerts-and-slos)) |
| Apply fails at `monitoring_ready` | The last check lists each target that is not up with its `lastError`, the failing probes, unhealthy rules, Alertmanager status, the datasource health, missing dashboards, the history numbers and any unexpected firing alert. Prometheus: Status > Targets; the blackbox page (`blackbox_url`) shows each probe's debug log |
| `GROW_DISK` / `lvextend` fails | `monitoring_volume_size` too small (50 or more), or the AMI's LVM layout changed: `lsblk`, `sudo vgs`, `sudo lvs` |
| Grafana login fails / `monitoring_ready` gets 401 | The admin password was changed: set `grafana_admin_password` to match |
| Certificate validation hangs | The hosted zone isn't the one your registrar delegates to (NS records mismatch) |
| `Error: no matching Route 53 Hosted Zone` | `domain_name` must be an existing public hosted zone in this account |
