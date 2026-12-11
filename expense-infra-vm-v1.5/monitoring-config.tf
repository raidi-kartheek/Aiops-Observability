# Monitoring stack configuration as code.
#
# Userdata (templates/monitoring.sh.tftpl) only INSTALLS Prometheus,
# blackbox_exporter, Grafana and Alertmanager. Every config file lives in
# config/ (one-to-one with /etc on the VM) and is pushed here over SSH. Editing
# one re-runs only monitoring_config (and monitoring_ready): the services
# reload, the VM is NOT replaced, and the Prometheus history survives.
#
#   config/prometheus/prometheus.yml.tftpl          -> /etc/prometheus/prometheus.yml
#   config/prometheus/rules/*.yml                   -> /etc/prometheus/rules/
#   config/prometheus/tests/*.yml                   -> /etc/prometheus/tests/  (promtool test rules)
#   config/prometheus/history/*                     -> the synthetic 14 days, loaded once
#   config/blackbox/blackbox.yml.tftpl              -> /etc/blackbox_exporter/blackbox.yml
#   config/alertmanager/alertmanager.yml.tftpl      -> /etc/alertmanager/alertmanager.yml
#   config/alertmanager/templates/*.tmpl            -> /etc/alertmanager/templates/
#   config/alertmanager/alertmanager.env.tftpl      -> /etc/default/alertmanager
#   var.slack_webhook_url, var.smtp_app_password    -> /etc/alertmanager/secrets/
#   config/grafana/grafana.ini.tftpl                -> /etc/grafana/grafana.ini
#   config/grafana/provisioning/<kind>/*.yaml       -> /etc/grafana/provisioning/<kind>/
#   config/grafana/provisioning/datasources/mimir.yaml.tftpl
#                                                   -> /etc/grafana/provisioning/datasources/mimir.yaml
#                                                      (v1.5, only while enable_remote_write = true)
#   config/grafana/dashboards/*.json                -> /var/lib/grafana/dashboards/

locals {
  # Values the templates need. Nothing in config/ hard-codes a domain, region
  # or email address.
  monitoring_template_vars = {
    project                = var.project
    aws_region             = var.aws_region
    app_fqdn               = local.app_fqdn
    frontend_fqdn          = local.tier_hostnames.frontend
    backend_fqdn           = local.tier_hostnames.backend
    mysql_fqdn             = local.tier_hostnames.mysql
    vpc_resolver           = cidrhost(aws_vpc.main.cidr_block, 2) # Amazon-provided DNS: VPC base + 2
    backend_metrics_port   = local.backend_metrics_port
    grafana_admin_password = var.grafana_admin_password
    monitoring_public_ip   = aws_instance.monitoring.public_ip
    smtp_smarthost         = var.smtp_smarthost
    smtp_from              = var.smtp_from
    alert_email_to         = var.alert_email_to
    slack_channel          = var.slack_channel
    # v1.5: remote write to Mimir on the LTS VM (off until Mimir is installed by hand)
    enable_remote_write = var.enable_remote_write
    lts_private_ip      = aws_instance.lts.private_ip
    mimir_tenant_id     = var.mimir_tenant_id
  }

  # Rendered in memory and uploaded with `content`: no rendered copies on disk
  # (alertmanager.yml holds the email addresses).
  monitoring_rendered = {
    "prometheus/prometheus.yml"     = templatefile("${path.module}/config/prometheus/prometheus.yml.tftpl", local.monitoring_template_vars)
    "blackbox/blackbox.yml"         = templatefile("${path.module}/config/blackbox/blackbox.yml.tftpl", local.monitoring_template_vars)
    "alertmanager/alertmanager.yml" = templatefile("${path.module}/config/alertmanager/alertmanager.yml.tftpl", local.monitoring_template_vars)
    "alertmanager/alertmanager.env" = templatefile("${path.module}/config/alertmanager/alertmanager.env.tftpl", local.monitoring_template_vars)
    "grafana/grafana.ini"           = templatefile("${path.module}/config/grafana/grafana.ini.tftpl", local.monitoring_template_vars)
    # Always rendered and uploaded; apply-monitoring-config.sh installs it only
    # when ENABLE_REMOTE_WRITE=true and removes it otherwise.
    "grafana/mimir.yaml" = templatefile("${path.module}/config/grafana/provisioning/datasources/mimir.yaml.tftpl", local.monitoring_template_vars)
  }

  # Static files, uploaded as folders (a new rule file or dashboard JSON needs
  # no Terraform change).
  monitoring_static_files = concat(
    [for f in sort(fileset("${path.module}/config", "prometheus/rules/*.yml")) : "config/${f}"],
    [for f in sort(fileset("${path.module}/config", "prometheus/tests/*.yml")) : "config/${f}"],
    [for f in sort(fileset("${path.module}/config", "prometheus/history/*")) : "config/${f}"],
    [for f in sort(fileset("${path.module}/config", "alertmanager/templates/*.tmpl")) : "config/${f}"],
    [for f in sort(fileset("${path.module}/config", "grafana/provisioning/**")) : "config/${f}" if !endswith(f, ".tftpl")],
    [for f in sort(fileset("${path.module}/config", "grafana/dashboards/*.json")) : "config/${f}"],
    ["templates/apply-monitoring-config.sh", "templates/monitoring-ready.sh"],
  )

  # Changes whenever any rendered or static file changes.
  monitoring_config_hash = sha256(join("\n", concat(
    [for k in sort(keys(local.monitoring_rendered)) : "${k}=${sha256(local.monitoring_rendered[k])}"],
    [for f in local.monitoring_static_files : "${f}=${filesha256("${path.module}/${f}")}"],
    ["load_synthetic_history=${var.load_synthetic_history}"],
    ["enable_remote_write=${var.enable_remote_write}"],
  )))

  # What monitoring_ready expects to find in Prometheus: active targets per job.
  # v1.5: node includes the LTS VM; the mimir job (only with remote write) may
  # be down without failing the apply, because Mimir is installed by hand.
  monitoring_expected_targets = merge({
    prometheus        = 1
    node              = length(local.instances) # every VM, expense-lts included
    nginx             = 1
    backend           = 1
    mysql             = 1
    blackbox_exporter = 1
    grafana           = 1
    alertmanager      = 1
    blackbox_http     = 3 # https /, https /api/health/ready, http -> https redirect
    blackbox_dns      = 5 # app via public + VPC resolver, frontend/backend/mysql via VPC
  }, var.enable_remote_write ? { mimir = 1 } : {})
}

# 4. Push config/ (and the two secrets) to the monitoring VM, check it, install
#    it, reload; load the synthetic 14 days once.
resource "terraform_data" "monitoring_config" {
  # Secrets: only their SHA-256 goes into state, never the value. Provisioner
  # arguments (the file `content` below) are not stored in state.
  triggers_replace = [
    aws_instance.monitoring.id,
    local.monitoring_config_hash,
    sha256(var.slack_webhook_url),
    sha256(var.smtp_app_password),
  ]

  connection {
    type     = "ssh"
    host     = aws_instance.monitoring.public_ip
    user     = var.ssh_user
    password = var.ssh_password
    timeout  = "5m"
  }

  provisioner "remote-exec" {
    inline = [
      "rm -rf /tmp/expense-config && mkdir -p /tmp/expense-config/prometheus/rules /tmp/expense-config/prometheus/tests /tmp/expense-config/prometheus/history /tmp/expense-config/blackbox /tmp/expense-config/alertmanager/templates /tmp/expense-config/grafana/provisioning /tmp/expense-config/grafana/dashboards",
      "mkdir -m 0700 /tmp/expense-config/secrets",
    ]
  }

  provisioner "file" {
    content     = local.monitoring_rendered["prometheus/prometheus.yml"]
    destination = "/tmp/expense-config/prometheus/prometheus.yml"
  }

  # Trailing slash: upload the folder's CONTENTS into the destination folder.
  provisioner "file" {
    source      = "${path.module}/config/prometheus/rules/"
    destination = "/tmp/expense-config/prometheus/rules"
  }

  provisioner "file" {
    source      = "${path.module}/config/prometheus/tests/"
    destination = "/tmp/expense-config/prometheus/tests"
  }

  provisioner "file" {
    source      = "${path.module}/config/prometheus/history/"
    destination = "/tmp/expense-config/prometheus/history"
  }

  provisioner "file" {
    content     = local.monitoring_rendered["blackbox/blackbox.yml"]
    destination = "/tmp/expense-config/blackbox/blackbox.yml"
  }

  provisioner "file" {
    content     = local.monitoring_rendered["alertmanager/alertmanager.yml"]
    destination = "/tmp/expense-config/alertmanager/alertmanager.yml"
  }

  provisioner "file" {
    content     = local.monitoring_rendered["alertmanager/alertmanager.env"]
    destination = "/tmp/expense-config/alertmanager/alertmanager.env"
  }

  provisioner "file" {
    source      = "${path.module}/config/alertmanager/templates/"
    destination = "/tmp/expense-config/alertmanager/templates"
  }

  # The two secrets, into the 0700 folder. apply-monitoring-config.sh moves them
  # to /etc/alertmanager/secrets/ and deletes these copies, even when it fails.
  provisioner "file" {
    content     = var.slack_webhook_url
    destination = "/tmp/expense-config/secrets/slack_webhook"
  }

  provisioner "file" {
    content     = var.smtp_app_password
    destination = "/tmp/expense-config/secrets/smtp_password"
  }

  provisioner "file" {
    content     = local.monitoring_rendered["grafana/grafana.ini"]
    destination = "/tmp/expense-config/grafana/grafana.ini"
  }

  provisioner "file" {
    source      = "${path.module}/config/grafana/provisioning/"
    destination = "/tmp/expense-config/grafana/provisioning"
  }

  provisioner "file" {
    content     = local.monitoring_rendered["grafana/mimir.yaml"]
    destination = "/tmp/expense-config/grafana/mimir.yaml"
  }

  provisioner "file" {
    source      = "${path.module}/config/grafana/dashboards/"
    destination = "/tmp/expense-config/grafana/dashboards"
  }

  provisioner "file" {
    source      = "${path.module}/templates/apply-monitoring-config.sh"
    destination = "/tmp/expense-config/apply-monitoring-config.sh"
  }

  # `sudo env ...`: env runs as root, so the variables always reach the script.
  provisioner "remote-exec" {
    inline = [
      "sudo env GRAFANA_PASSWORD='${var.grafana_admin_password}' LOAD_HISTORY='${var.load_synthetic_history}' APP_FQDN='${local.app_fqdn}' ENABLE_REMOTE_WRITE='${var.enable_remote_write}' bash /tmp/expense-config/apply-monitoring-config.sh",
    ]
  }

  depends_on = [terraform_data.vm_ready]
}

# 6. End to end for monitoring: every target up, every probe succeeds, rules
#    healthy, Alertmanager connected with the real config, Grafana datasources
#    healthy, the 4 dashboards present (sla-report gone), retention 15d, the
#    synthetic 14 days in Prometheus, and no unexpected alert firing. The apply
#    FAILS otherwise. Remote write to Mimir only ever warns.
resource "terraform_data" "monitoring_ready" {
  triggers_replace = [
    terraform_data.monitoring_config.id,
    terraform_data.app_ready.id,
  ]

  connection {
    type     = "ssh"
    host     = aws_instance.monitoring.public_ip
    user     = var.ssh_user
    password = var.ssh_password
    timeout  = "5m"
  }

  provisioner "file" {
    source      = "${path.module}/templates/monitoring-ready.sh"
    destination = "/tmp/monitoring-ready.sh"
  }

  provisioner "remote-exec" {
    inline = [
      "GRAFANA_PASSWORD='${var.grafana_admin_password}' LOAD_HISTORY='${var.load_synthetic_history}' ENABLE_REMOTE_WRITE='${var.enable_remote_write}' bash /tmp/monitoring-ready.sh '${jsonencode(local.monitoring_expected_targets)}'",
    ]
  }

  depends_on = [
    terraform_data.monitoring_config,
    terraform_data.app_ready,
  ]
}
