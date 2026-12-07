# Terraform AWS Spacelift Flows Agent Pool (EC2)

Terraform module for running a Spacelift Flows agent pool on AWS EC2 instances.

## What this does

This module sets up an auto-scaling group of EC2 instances that run Flows agents. The agents connect to the Flows backend and execute workflow tasks. It handles the networking, IAM permissions, secrets management, and instance lifecycle.

The module can either create a new VPC or use an existing one. By default, instances run in private subnets with NAT gateway access for pulling container images and connecting to Flows endpoints. Alternatively, they can run in public subnets with public IPs, which avoids the cost of a NAT gateway.

## Usage

```hcl
module "flows_agent_pool" {
  source = "github.com/spacelift-io/terraform-aws-spacelift-flows-agentpool-ec2?ref=main"

  agent_pool_id    = "your-agent-pool-id"
  agent_pool_token = "your-agent-pool-token"
  backend_endpoint = "https://useflows.eu"
  gateway_endpoint = "https://gateway.useflows.eu"

  agent_instance_type = "c7i.xlarge"
  min_size            = 1
  max_size            = 10
}
```

### Instance type

The default is `c7i.xlarge`. Avoid burstable instance families (`t2`, `t3`,
`t4g`): agents frequently start up new Node.js runtimes, which can exhaust the
CPU credit balance and throttle the instance. Pick a general-purpose or
compute-optimized instance instead.

### CPU architecture (amd64 and arm64)

Both amd64 (`x86_64`) and arm64 (AWS Graviton) instances are supported. The
module detects the architecture of `agent_instance_type` and selects the
matching Spacelift AMI automatically, so switching to arm64 only requires an
arm64 instance type:

```hcl
agent_instance_type = "c7g.xlarge"
```

The default agent image is published for both architectures. If you use your
own image via `ecr_repository_url`, make sure it is built for the architecture
of your instance type (or as a multi-arch image).

### Runtime sandboxing with gVisor

Each runtime container runs under [gVisor](https://gvisor.dev/) (`runsc`),
which intercepts system calls in user space instead of passing them to the
host kernel. This provides safe sandboxing for app code and flow evaluations.

### Using an existing VPC

```hcl
module "flows_agent_pool" {
  source = "github.com/spacelift-io/terraform-aws-spacelift-flows-agentpool-ec2?ref=main"

  agent_pool_id    = "your-agent-pool-id"
  agent_pool_token = "your-agent-pool-token"
  backend_endpoint = "https://useflows.eu"
  gateway_endpoint = "https://gateway.useflows.eu"

  reuse_vpc_id         = "vpc-12345678"
  reuse_vpc_subnet_ids = ["subnet-abc", "subnet-def", "subnet-ghi"]
}
```

When `reuse_vpc_id` is set, the module does not create any networking
resources: no VPC, subnets, NAT gateway, Elastic IP, Internet Gateway, route
tables, or route table associations. Agents are launched directly into
`reuse_vpc_subnet_ids`, and the module only creates its security group
(`<name>-agent-pool-sg`, all outbound traffic allowed, no inbound rules) in the
existing VPC.

Requirements for the existing network:

- `reuse_vpc_subnet_ids` must be set whenever `reuse_vpc_id` is set, and every
  subnet must belong to that VPC.
- The subnets must match `network_mode`:
  - `"private"` (default): instances get no public IP, so pass private subnets
    whose route tables provide outbound access, typically
    `0.0.0.0/0 -> existing NAT gateway`. Public subnets that only route through
    an Internet Gateway will not work in this mode.
  - `"public"`: pass public subnets with a `0.0.0.0/0 -> Internet Gateway`
    route. See [Public networking instead of a NAT gateway](#public-networking-instead-of-a-nat-gateway).
- The VPC must have DNS support enabled (`enableDnsSupport`), and DNS hostnames
  enabled if you rely on private DNS for interface VPC endpoints.

The agents need outbound HTTPS (443) access to:

| Destination                                                | Used for                                                          |
| ---------------------------------------------------------- | ----------------------------------------------------------------- |
| `backend_endpoint` and `gateway_endpoint`                  | Connecting the agent to Flows                                     |
| `public.ecr.aws` and the `ecr-public` API in `us-east-1`   | Pulling the default agent image                                   |
| ECR API and registry in your region (`ecr_repository_url`) | Pulling the agent image, only when using a private ECR repository |
| Secrets Manager                                            | Reading the agent pool credentials                                |
| SSM (`ssm`, `ssmmessages`, `ec2messages`)                  | Reading the image tag parameter and SSM Session Manager access    |
| CloudWatch Logs                                            | Shipping agent logs                                               |

Any images, packages, or endpoints used by your flows or by
`custom_userdata_inject` must be reachable too.

### Public networking instead of a NAT gateway

By default (`network_mode = "private"`), agents have no public IP and reach the
internet through a NAT gateway (or your own proxy). Set `network_mode = "public"`
to give each instance a public IP instead. When the module creates the VPC, the
agents are then placed in its public subnets and no NAT gateway is created. When
reusing a VPC, pass public subnets that route to an Internet Gateway.

```hcl
module "flows_agent_pool" {
  source = "github.com/spacelift-io/terraform-aws-spacelift-flows-agentpool-ec2?ref=main"

  agent_pool_id    = "your-agent-pool-id"
  agent_pool_token = "your-agent-pool-token"
  backend_endpoint = "https://useflows.eu"
  gateway_endpoint = "https://gateway.useflows.eu"

  network_mode = "public"
}
```

The security group allows no inbound traffic, so instances stay unreachable
from the internet either way.

### Using an existing credentials secret

By default the module stores `agent_pool_id` and `agent_pool_token` in a new
Secrets Manager secret named `<name>-agent-pool-credentials`. If you already keep
the credentials in Secrets Manager, set `create_credentials_secret = false` and
pass its ARN instead. The module then skips creating its own secret and the token never passes through Terraform. The
secret must be a JSON object with `FLOWS_AGENT_POOL_ID` and
`FLOWS_AGENT_POOL_TOKEN` keys.

```hcl
module "flows_agent_pool" {
  source = "github.com/spacelift-io/terraform-aws-spacelift-flows-agentpool-ec2?ref=main"

  create_credentials_secret       = false
  existing_credentials_secret_arn = "arn:aws:secretsmanager:eu-central-1:123456789012:secret:prod/flows-worker-AbCdEf"
  backend_endpoint                = "https://useflows.eu"
  gateway_endpoint                = "https://gateway.useflows.eu"
}
```

If the secret is encrypted with a customer-managed KMS key, also set
`credentials_secret_kms_key_arn` so the instances can decrypt it.

### Pulling the agent image from another registry

By default the instances pull the agent image from the public ECR repository,
or from your private one when `ecr_repository_arn` is set. To pull it from
any other registry, set `agent_image` to the repository and pass the
credentials. The instances log in to the registry at boot and pull
`<agent_image>:<agent_image_tag>`.

```hcl
module "flows_agent_pool" {
  source = "github.com/spacelift-io/terraform-aws-spacelift-flows-agentpool-ec2?ref=main"

  # ...

  agent_image     = "oci.spacelift.io/flows/agent"
  agent_image_tag = "v4.6.0"

  registry_credentials = {
    username = "your-username"
    password = "your-password"
  }
}
```

To keep the password out of Terraform, store it yourself and pass
`existing_registry_credentials_secret_arn` instead. If that secret is
encrypted with a customer-managed KMS key, also set
`registry_credentials_secret_kms_key_arn` so the instances can decrypt it.

The instances only pull the image when they boot, so replace them after
changing `agent_image_tag`, for example with an instance refresh.

### Tags

Use `additional_tags` to tag every resource the module creates, for ownership,
cost allocation, or inventory. The Auto Scaling Group propagates them to the
instances at launch.

Use `tag_specifications` to tag the resources the launch template creates
(`instance`, `volume`, `network-interface`, ...). Instances get `Name` and
`Type` by default; instance tags with the same key override them. When a key
is set in both `additional_tags` and an `instance` tag specification, the
value from `additional_tags` wins on the instance, because AWS applies the Auto
Scaling Group's tags last.

```hcl
module "flows_agent_pool" {
  source = "github.com/spacelift-io/terraform-aws-spacelift-flows-agentpool-ec2?ref=main"

  # ...

  additional_tags = {
    CostCenter  = "SRE"
    Environment = "Prototype"
    Owner       = "SRE"
  }

  tag_specifications = [
    {
      resource_type = "volume"
      tags = {
        CostCenter = "SRE"
      }
    },
  ]
}
```

## Requirements

- Terraform >= 1.2
- AWS provider ~> 6.0

## Inputs

| Name                                     | Description                                                                                                                                                                                        | Type                                                                         | Default                                           | Required |
| ---------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------- | ------------------------------------------------- | :------: |
| agent_pool_id                            | ID of the agent pool. Required when `create_credentials_secret` is `true`                                                                                                                          | `string`                                                                     | `null`                                            |    no    |
| agent_pool_token                         | Token for the agent pool. Required when `create_credentials_secret` is `true`                                                                                                                      | `string`                                                                     | `null`                                            |    no    |
| create_credentials_secret                | Whether to create a Secrets Manager secret from `agent_pool_id` and `agent_pool_token`                                                                                                             | `bool`                                                                       | `true`                                            |    no    |
| existing_credentials_secret_arn          | ARN of an existing Secrets Manager secret with `FLOWS_AGENT_POOL_ID` and `FLOWS_AGENT_POOL_TOKEN` keys. Required when `create_credentials_secret` is `false`                                       | `string`                                                                     | `null`                                            |    no    |
| credentials_secret_kms_key_arn           | ARN of the customer-managed KMS key encrypting the existing credentials secret                                                                                                                     | `string`                                                                     | `null`                                            |    no    |
| backend_endpoint                         | Backend endpoint URL for agents to connect                                                                                                                                                         | `string`                                                                     | n/a                                               |   yes    |
| gateway_endpoint                         | Gateway endpoint URL for agents to connect                                                                                                                                                         | `string`                                                                     | n/a                                               |   yes    |
| agent_instance_type                      | EC2 instance type for agents (amd64 or arm64; the matching AMI is selected automatically)                                                                                                          | `string`                                                                     | `"c7i.xlarge"`                                    |    no    |
| min_size                                 | Minimum number of agent instances                                                                                                                                                                  | `number`                                                                     | `1`                                               |    no    |
| max_size                                 | Maximum number of agent instances                                                                                                                                                                  | `number`                                                                     | `10`                                              |    no    |
| agent_image                              | Repository of the agent image in a registry other than ECR, pulled as `<agent_image>:<agent_image_tag>`. When set, `ecr_repository_url` is ignored                                                 | `string`                                                                     | `null`                                            |    no    |
| registry_credentials                     | Username and password for the registry of `agent_image`, stored in a new Secrets Manager secret                                                                                                    | `object({ username = string, password = string })`                           | `null`                                            |    no    |
| existing_registry_credentials_secret_arn | ARN of an existing Secrets Manager secret with `username` and `password` keys for the registry of `agent_image`                                                                                    | `string`                                                                     | `null`                                            |    no    |
| registry_credentials_secret_kms_key_arn  | ARN of the customer-managed KMS key encrypting the existing registry credentials secret                                                                                                            | `string`                                                                     | `null`                                            |    no    |
| ecr_repository_url                       | ECR repository URL for Flows images                                                                                                                                                                | `string`                                                                     | `"public.ecr.aws/w5z2f6e8/spacelift-flows-agent"` |    no    |
| ecr_repository_arn                       | ECR repository ARN for Flows images (optional, for private ECR)                                                                                                                                    | `string`                                                                     | `null`                                            |    no    |
| reuse_vpc_id                             | Existing VPC ID to deploy into. When set, the module creates no VPC, NAT gateway, or routing; see [Using an existing VPC](#using-an-existing-vpc)                                                  | `string`                                                                     | `null`                                            |    no    |
| reuse_vpc_subnet_ids                     | Existing subnet IDs in `reuse_vpc_id` with outbound access: private subnets for `network_mode = "private"`, public subnets for `"public"`. Required when `reuse_vpc_id` is set                     | `list(string)`                                                               | `null`                                            |    no    |
| network_mode                             | How agents reach the internet: `"private"` (private subnets with a NAT gateway or your own proxy) or `"public"` (public IP per instance, public subnets of the module-created VPC, no NAT gateway) | `string`                                                                     | `"private"`                                       |    no    |
| additional_tags                          | Additional tags to apply to all resources the module creates. The Auto Scaling Group propagates them to instances at launch                                                                        | `map(string)`                                                                | `{}`                                              |    no    |
| tag_specifications                       | Tag specifications to set on the launch template. Instance tags override the default `Name` and `Type` tags. Each `resource_type` may appear once                                                  | `list(object({ resource_type = string, tags = optional(map(string), {}) }))` | `[]`                                              |    no    |
| agent_image_tag                          | Docker image tag for the agent                                                                                                                                                                     | `string`                                                                     | `"latest"`                                        |    no    |
| agent_image_tag_ssm_param                | SSM parameter for agent image tag. If provided, will use this instead of creating a new one                                                                                                        | `object({ arn = string, name = string })`                                    | `null`                                            |    no    |

## Outputs

| Name                   | Description                              |
| ---------------------- | ---------------------------------------- |
| autoscaling_group_name | Name of the agent pool autoscaling group |
| autoscaling_group_arn  | ARN of the agent pool autoscaling group  |

## What gets created

- Auto Scaling Group with EC2 instances running the Flows agent
- Launch template with the Spacelift AMI matching the instance architecture (amd64 or arm64)
- IAM role and instance profile for agent permissions
- Secrets Manager secret for agent credentials (optional, if not providing an existing secret)
- Secrets Manager secret for registry credentials (optional, only with `registry_credentials`)
- Security group allowing outbound traffic (created in the existing VPC when reusing one)
- VPC with public/private subnets, Internet Gateway, and route tables, plus a single NAT gateway with Elastic IP unless `network_mode = "public"` (optional, skipped entirely when `reuse_vpc_id` is set)
- SSM parameter for agent image tag (optional, if not providing existing parameter)
