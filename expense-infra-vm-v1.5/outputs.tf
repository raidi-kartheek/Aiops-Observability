output "app_url" {
  description = "The app, over HTTPS."
  value       = "https://${local.app_fqdn}"
}

output "ssh_commands" {
  description = "SSH into each VM (password: the ssh_password variable, DevOps321 by default)."
  value = {
    for tier, inst in local.instances :
    tier => "ssh ${var.ssh_user}@${inst.public_ip}"
  }
}

output "tier_hostnames" {
  description = "Route53 names the VMs use to reach each other (resolve to private IPs, inside the VPC only)."
  value       = local.tier_hostnames
}

output "private_ips" {
  description = "Private IP per VM (what EC2 service discovery returns as __meta_ec2_private_ip)."
  value       = { for tier, inst in local.instances : tier => inst.private_ip }
}

output "admin_cidr" {
  description = "The CIDR the admin security group rules allow (your looked-up public IP /32 unless admin_cidr is set)."
  value       = local.admin_cidr
}

output "prometheus_url" {
  description = "Prometheus UI (open from admin_cidr). Status > Targets lists what it scrapes."
  value       = "http://${aws_instance.monitoring.public_ip}:9090"
}

output "grafana_url" {
  description = "Grafana (open from admin_cidr). Folder Expense App holds the 4 provisioned dashboards."
  value       = "http://${aws_instance.monitoring.public_ip}:3000"
}

output "blackbox_url" {
  description = "blackbox_exporter (open from admin_cidr). The page lists recent probes and their debug logs."
  value       = "http://${aws_instance.monitoring.public_ip}:9115"
}

output "alertmanager_url" {
  description = "Alertmanager UI (open from admin_cidr): alerts, silences, the routing tree."
  value       = "http://${aws_instance.monitoring.public_ip}:9093"
}

output "slo_dashboard_url" {
  description = "Grafana SLO dashboard on the 15-day edge (alert windows, 15d SLI and budget spent)."
  value       = "http://${aws_instance.monitoring.public_ip}:3000/d/slo-vm"
}

# ---- v1.5: LTS VM (Mimir is installed on it by hand) ------------------------------

output "lts_private_ip" {
  description = "LTS VM private IP (Mimir listens here on :9009 once installed)."
  value       = aws_instance.lts.private_ip
}

output "lts_public_ip" {
  description = "LTS VM public IP (SSH from admin_cidr only)."
  value       = aws_instance.lts.public_ip
}

output "lts_ssh" {
  description = "SSH into the LTS VM (password: ssh_password)."
  value       = "ssh ${var.ssh_user}@${aws_instance.lts.public_ip}"
}

output "mimir_push_url" {
  description = "Mimir remote-write endpoint (from inside the VPC)."
  value       = "http://${aws_instance.lts.private_ip}:9009/api/v1/push"
}

output "mimir_query_url" {
  description = "Mimir PromQL endpoint for Grafana (from inside the VPC)."
  value       = "http://${aws_instance.lts.private_ip}:9009/prometheus"
}

output "grafana_admin_password" {
  description = "Grafana login for user admin: terraform output -raw grafana_admin_password (lab default admin)."
  value       = var.grafana_admin_password
  sensitive   = true
}

output "instance_tags" {
  description = "Tags per VM that EC2 service discovery can filter / relabel on (plus Project from default_tags)."
  value       = { for tier, inst in local.instances : tier => { for k, v in inst.tags : k => v if k != "Name" } }
}

output "mysql_exporter_password" {
  description = "MySQL password of 'exporter'@'127.0.0.1' (mysqld_exporter only)."
  value       = random_password.mysql_exporter.result
  sensitive   = true
}

output "db_password" {
  description = "MySQL application user password."
  value       = random_password.db_app.result
  sensitive   = true
}

output "mysql_root_password" {
  description = "MySQL root password (root@localhost on the mysql VM)."
  value       = random_password.mysql_root.result
  sensitive   = true
}

output "jwt_secret" {
  description = "Backend JWT signing secret."
  value       = random_password.jwt_secret.result
  sensitive   = true
}
