resource "aws_secretsmanager_secret" "registry_credentials" {
  count = local.create_registry_credentials_secret ? 1 : 0

  name        = "${var.name}-agent-pool-registry-credentials"
  description = "Registry credentials for the Flows agent image"

  tags = merge({
    Purpose = "Agent image pull"
  }, var.additional_tags)
}

resource "aws_secretsmanager_secret_version" "registry_credentials" {
  count = local.create_registry_credentials_secret ? 1 : 0

  secret_id = aws_secretsmanager_secret.registry_credentials[0].id
  secret_string = jsonencode({
    username = var.registry_credentials.username
    password = var.registry_credentials.password
  })
}
