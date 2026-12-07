terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

# Data sources
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  # AMI owner IDs by partition
  ami_owner_ids = {
    aws        = "643313122712"
    aws-us-gov = "092348861888"
  }
  image_tag_ssm_param_arn  = var.agent_image_tag_ssm_param == null ? aws_ssm_parameter.agent_image_tag[0].arn : var.agent_image_tag_ssm_param.arn
  image_tag_ssm_param_name = var.agent_image_tag_ssm_param == null ? aws_ssm_parameter.agent_image_tag[0].name : var.agent_image_tag_ssm_param.name

  # Graviton instance types only support arm64; everything else runs x86_64.
  ami_architecture = contains(data.aws_ec2_instance_type.agent.supported_architectures, "arm64") ? "arm64" : "x86_64"

  # With public IPs, agents sit in the public subnets and egress through the
  # Internet Gateway, so the module-created VPC needs no NAT gateway.
  public_networking      = var.network_mode == "public"
  created_vpc_subnet_ids = var.reuse_vpc_id == null ? (local.public_networking ? module.vpc[0].public_subnets : module.vpc[0].private_subnets) : null

  create_registry_credentials_secret = nonsensitive(var.registry_credentials != null)
  registry_credentials_secret_arn    = local.create_registry_credentials_secret ? aws_secretsmanager_secret.registry_credentials[0].arn : var.existing_registry_credentials_secret_arn
  registry_host                      = var.agent_image != null ? split("/", var.agent_image)[0] : null
  secret_kms_key_arns                = distinct(compact([var.credentials_secret_kms_key_arn, var.registry_credentials_secret_kms_key_arn]))
}

data "aws_ec2_instance_type" "agent" {
  instance_type = var.agent_instance_type
}

data "aws_ami" "worker" {
  most_recent = true
  name_regex  = "^spacelift-\\d{10}-${local.ami_architecture}$"
  owners      = [local.ami_owner_ids[data.aws_partition.current.partition]]

  filter {
    name   = "root-device-type"
    values = ["ebs"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }

  filter {
    name   = "architecture"
    values = [local.ami_architecture]
  }
}

# Launch template tag specifications. Instances always get the module's
# default tags; caller tags override them on matching keys.
locals {
  custom_tags_by_resource_type = { for spec in var.tag_specifications : spec.resource_type => spec.tags }

  launch_template_tags = merge(local.custom_tags_by_resource_type, {
    instance = merge({
      Name = "${var.name}-agent"
      Type = "agent-pool"
    }, lookup(local.custom_tags_by_resource_type, "instance", {}))
  })
}

# Agent credentials secret
locals {
  create_credentials_secret = var.create_credentials_secret
  credentials_secret_id     = local.create_credentials_secret ? aws_secretsmanager_secret.agent_credentials[0].name : var.existing_credentials_secret_arn
  credentials_secret_arn    = local.create_credentials_secret ? aws_secretsmanager_secret.agent_credentials[0].arn : var.existing_credentials_secret_arn
}

resource "aws_secretsmanager_secret" "agent_credentials" {
  count = local.create_credentials_secret ? 1 : 0

  name        = "${var.name}-agent-pool-credentials"
  description = "Credentials for Flows agent pool"

  tags = merge({
    Purpose = "Agent pool authentication"
  }, var.additional_tags)
}

resource "aws_secretsmanager_secret_version" "agent_credentials" {
  count = local.create_credentials_secret ? 1 : 0

  secret_id = aws_secretsmanager_secret.agent_credentials[0].id
  secret_string = jsonencode({
    FLOWS_AGENT_POOL_ID    = var.agent_pool_id
    FLOWS_AGENT_POOL_TOKEN = var.agent_pool_token
  })
}

# IAM instance profile
resource "aws_iam_instance_profile" "agent_instance" {
  depends_on = [aws_iam_role_policy_attachment.this]

  name = "${var.name}-agent-instance-profile"
  role = aws_iam_role.agent_instance.name
  tags = var.additional_tags
}

# Launch template for agent instances
resource "aws_launch_template" "agent_pool" {
  name_prefix = "${var.name}-agent-"

  image_id      = data.aws_ami.worker.id
  instance_type = var.agent_instance_type

  iam_instance_profile {
    arn = aws_iam_instance_profile.agent_instance.arn
  }

  network_interfaces {
    security_groups             = [aws_security_group.agent_pool.id]
    associate_public_ip_address = local.public_networking
    delete_on_termination       = true
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "enabled"
  }

  block_device_mappings {
    device_name = "/dev/xvda"

    ebs {
      volume_type           = "gp3"
      volume_size           = 50
      encrypted             = true
      delete_on_termination = true
    }
  }

  user_data = base64encode(templatefile("${path.module}/user_data.tftpl", {
    gateway_endpoint               = var.gateway_endpoint
    backend_endpoint               = var.backend_endpoint
    credentials_secret_id          = local.credentials_secret_id
    region                         = data.aws_region.current.name
    ecr_repository                 = var.ecr_repository_url
    private_ecr_repository         = var.ecr_repository_arn != null ? var.ecr_repository_url : ""
    image_tag_ssm_param            = local.image_tag_ssm_param_name
    agent_image                    = var.agent_image != null ? var.agent_image : ""
    registry_host                  = local.registry_host != null ? local.registry_host : ""
    registry_credentials_secret_id = local.registry_credentials_secret_arn != null ? local.registry_credentials_secret_arn : ""
    flows_docker_runtime_image     = var.flows_docker_runtime_image
    custom_ca_certificates         = var.custom_ca_certificates
    http_proxy                     = var.http_proxy
    custom_userdata_inject         = var.custom_userdata_inject
    cloudwatch_log_retention_days  = var.cloudwatch_log_retention_days
  }))

  dynamic "tag_specifications" {
    for_each = local.launch_template_tags
    content {
      resource_type = tag_specifications.key
      tags          = tag_specifications.value
    }
  }

  tags = var.additional_tags

  lifecycle {
    precondition {
      condition     = var.create_credentials_secret ? (var.agent_pool_id != null && var.agent_pool_token != null) : var.existing_credentials_secret_arn != null
      error_message = "Set agent_pool_id and agent_pool_token, or set create_credentials_secret = false and provide existing_credentials_secret_arn."
    }

    precondition {
      condition     = local.registry_credentials_secret_arn == null || var.agent_image != null
      error_message = "Registry credentials only apply to agent_image. Set agent_image, or remove registry_credentials and existing_registry_credentials_secret_arn."
    }

    precondition {
      condition     = !(local.create_registry_credentials_secret && var.existing_registry_credentials_secret_arn != null)
      error_message = "Set either registry_credentials or existing_registry_credentials_secret_arn, not both."
    }
  }
}


resource "aws_ssm_parameter" "agent_image_tag" {
  count = var.agent_image_tag_ssm_param == null ? 1 : 0
  name  = "/${var.name}/agent-pool/ImageTag"
  type  = "String"
  value = var.agent_image_tag
  tags  = var.additional_tags
}

# Auto Scaling Group
resource "aws_autoscaling_group" "agent_pool" {
  name                = "${var.name}-agent-pool"
  vpc_zone_identifier = var.reuse_vpc_id == null ? local.created_vpc_subnet_ids : var.reuse_vpc_subnet_ids
  min_size            = var.min_size
  max_size            = var.max_size
  desired_capacity    = var.desired_capacity

  launch_template {
    id      = aws_launch_template.agent_pool.id
    version = "$Latest"
  }

  health_check_type         = "EC2"
  health_check_grace_period = 30
  default_cooldown          = 10

  termination_policies = [
    "OldestLaunchTemplate",
    "OldestInstance"
  ]

  enabled_metrics = [
    "GroupDesiredCapacity",
    "GroupInServiceInstances",
    "GroupMaxSize",
    "GroupMinSize",
    "GroupPendingInstances",
    "GroupStandbyInstances",
    "GroupTerminatingInstances",
    "GroupTotalInstances"
  ]

  # Name is not propagated: instances get it from the launch template, where
  # tag_specifications can override it.
  dynamic "tag" {
    for_each = merge({
      Name        = "${var.name}-agent"
      AgentPoolID = "flows"
    }, var.additional_tags)
    content {
      key                 = tag.key
      value               = tag.value
      propagate_at_launch = tag.key != "Name"
    }
  }

  lifecycle {
    # desired_capacity is only honoured when the pool is first created. From
    # then on, the size is owned by AWS, so an apply never resizes a running
    # pool back to the module default.
    ignore_changes = [desired_capacity]
  }
}

# Lifecycle hook to allow graceful shutdown during instance termination
resource "aws_autoscaling_lifecycle_hook" "agent_termination" {
  name                   = "${var.name}-agent-termination-hook"
  autoscaling_group_name = aws_autoscaling_group.agent_pool.name
  lifecycle_transition   = "autoscaling:EC2_INSTANCE_TERMINATING"
  heartbeat_timeout      = 300 # 5 minutes for graceful shutdown
  default_result         = "CONTINUE"
}

# Lifecycle hook to gate instance readiness on a successful agent start.
# Instance stays in Pending:Wait until user_data confirms the agent is alive,
# so an ASG instance refresh won't retire the next old instance too early.
resource "aws_autoscaling_lifecycle_hook" "agent_launch" {
  name                   = "flows-agent-launch-hook"
  autoscaling_group_name = aws_autoscaling_group.agent_pool.name
  lifecycle_transition   = "autoscaling:EC2_INSTANCE_LAUNCHING"
  heartbeat_timeout      = 600 # 10 minutes — image pull + start can be slow
  default_result         = "ABANDON"
}
