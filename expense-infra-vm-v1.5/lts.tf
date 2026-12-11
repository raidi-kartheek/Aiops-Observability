# ---- v1.5: the LTS (long-term storage) VM ----------------------------------------
# The monitoring VM's Prometheus is a 15-day "edge". Everything longer (30-day
# SLO, error budget, SLA, month-to-month) goes to Grafana Mimir on this VM.
#
# Terraform creates ONLY the VM, its security group and node_exporter. Mimir,
# the S3 bucket and the IAM role/instance profile are installed BY HAND in class
# (mimir-install-vm-v1.5.md). Then enable_remote_write = true + apply points the
# edge Prometheus and Grafana at it.
#
# Ports (expense-lts-sg):
#   22    SSH                   from admin_cidr
#   9009  Mimir push + query    from the monitoring SG (remote write, Grafana)
#   9100  node_exporter         from the monitoring SG
# and on the monitoring SG (security.tf): 9093 from this SG, for the Mimir
# ruler -> Alertmanager.

resource "aws_instance" "lts" {
  ami                         = data.aws_ami.joindevops.id
  instance_type               = var.lts_instance_type
  subnet_id                   = aws_subnet.public["b"].id # same subnet as the monitoring VM (ec2.tf)
  vpc_security_group_ids      = [aws_security_group.lts.id]
  user_data_replace_on_change = true

  user_data = templatefile("${path.module}/templates/lts.sh.tftpl", {
    hostname              = "${var.project}-lts"
    monitoring_lib        = local.monitoring_lib
    node_exporter_version = var.node_exporter_version
  })

  root_block_device {
    volume_type = "gp3"
    volume_size = var.lts_volume_size
  }

  lifecycle {
    # The IAM role (S3 access for Mimir) is attached BY HAND (install doc). A
    # later apply must not detach it.
    ignore_changes = [iam_instance_profile]
  }

  tags        = merge({ Name = "${var.project}-lts", Monitoring = "true" }, local.instance_tags.lts)
  volume_tags = merge({ Name = "${var.project}-lts", Project = var.project, Environment = "lab", ManagedBy = "terraform" }, local.instance_tags.lts)
}

resource "aws_security_group" "lts" {
  name        = "${var.project}-lts-sg"
  description = "Mimir (9009) and node_exporter from monitoring, SSH from admin"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "${var.project}-lts-sg", Tier = "lts" }
}

resource "aws_vpc_security_group_ingress_rule" "lts_ssh" {
  security_group_id = aws_security_group.lts.id
  description       = "SSH from admin_cidr"
  cidr_ipv4         = local.admin_cidr
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_ingress_rule" "lts_from_monitoring" {
  for_each = {
    mimir         = 9009 # remote write push + PromQL query (Grafana)
    node_exporter = 9100
  }

  security_group_id            = aws_security_group.lts.id
  description                  = "${each.key} from the monitoring SG"
  referenced_security_group_id = aws_security_group.monitoring.id
  ip_protocol                  = "tcp"
  from_port                    = each.value
  to_port                      = each.value
}

# Egress: all (dnf, GitHub releases, S3 over the internet: the VPC has no
# gateway endpoint and v1.5 does not add one).
resource "aws_vpc_security_group_egress_rule" "lts_all" {
  security_group_id = aws_security_group.lts.id
  description       = "All outbound"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}
