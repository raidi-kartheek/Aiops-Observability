# Local values for this stack. git-ignored (see .gitignore).

# Existing Route53 PUBLIC hosted zone. The stack creates in it:
#   expense.<domain>                         -> ALB (the app)
#   frontend.<domain>, backend.<domain>,
#   mysql.<domain>                           -> private IPs (VM-to-VM traffic)
# Change this if the course domain is a different zone.
#domain_name = "daws90s.shop"

# Leave unset: Terraform looks up your public IP on every plan/apply.
# Uncomment only to pin a fixed CIDR:
# admin_cidr = "87.200.145.90/32"

# Extra CIDRs that may scrape the exporter ports (admin_cidr and the VPC are
# always allowed). E.g. a Prometheus server outside this VPC: ["198.51.100.7/32"]
monitoring_cidrs = []

mysql_repo_url    = "https://github.com/aiops-v2/expense-mysql-v1.git"
backend_repo_url  = "https://github.com/aiops-v2/expense-backend-v1.git"
frontend_repo_url = "https://github.com/aiops-v2/expense-frontend-v1.git"

# Git branch to deploy.
mysql_repo_ref    = "main"
backend_repo_ref  = "main"
frontend_repo_ref = "main"

aws_region   = "us-east-1"
app_hostname = "expense"

# SSH login of the course AMI (password-based, practice only).
ssh_user     = "ec2-user"
ssh_password = "DevOps321"

# Extra backend env vars, written as-is into /etc/expense/backend.env.
backend_extra_env = {}
# backend_extra_env = {
#   ENABLE_DEBUG_API = "true"
#   DEBUG_TOKEN      = "change-me-please"
# }

# ---- v1.4: SLOs, alerting, the synthetic month ----
# Disk: 60 GiB volume; userdata grows / to 16 GiB and /var to 22 GiB.
# /var holds the TSDB (capped below) + 6 GiB headroom; plan fails if the cap
# does not fit (at most 16GB with this layout).
monitoring_volume_size    = 60
prometheus_retention_time = "15d"
prometheus_retention_size = "8GB"
alertmanager_version      = "0.34.1"
load_synthetic_history    = true
smtp_smarthost            = "smtp.gmail.com:587"
# Alerting (practice: kept here instead of secrets.auto.tfvars; this file is
# git-ignored). The REPLACE-ME values fail validation on purpose: plan stops
# until each one is filled in.
slack_webhook_url = "SLACK_URL" # https://hooks.slack.com/services/...
smtp_app_password = "app_password" #Gmail app password, 16 chars, no spaces
smtp_from         = "from_email" # the Gmail address the app password belongs to
alert_email_to    = "to_email" # where critical alerts go
slack_channel     = "#channel_name"
# Change this if the course domain is a different zone.
domain_name = "domain.com"

