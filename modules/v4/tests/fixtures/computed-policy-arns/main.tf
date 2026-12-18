# The isolated roles' policies, the EFS file system and a security group the
# config names may come from the same plan, their ARNs and ids unknown until
# it applies (tests/fixtures/computed-policy-arns). terraform_data stands for
# them: the mocked provider knows its own resources' ids at plan.
resource "terraform_data" "policy" {
  input = "bedrock"
}

resource "terraform_data" "file_system" {}

resource "terraform_data" "egress_group" {}

module "v4" {
  source           = "../../.."
  name             = "runs-on-v4-test"
  controller_image = "public.ecr.aws/example/runs-on-v4@sha256:0000000000000000000000000000000000000000000000000000000000000000"
  products         = ["github", "sandbox", "claude_code"]
  github = {
    organization = "runs-on"
  }
  network = {
    vpc_id            = "vpc-0123456789abcdef0"
    public_subnet_ids = ["subnet-0123456789abcdef0"]
  }
  iam = {
    assignable_policy_arns = ["arn:aws:iam::123456789012:policy/${terraform_data.policy.id}"]
  }
  efs = { file_system_id = terraform_data.file_system.id }
  config = { content = yamlencode({
    github = {
      fleets = {
        ci = {
          runner = "2cpu-linux-x64"
          egress = { security_groups = ["sg-${terraform_data.egress_group.id}"] }
        }
      }
    }
  }) }
}

resource "aws_efs_mount_target" "this" {
  count          = length(module.v4.public_subnet_ids)
  file_system_id = module.v4.efs_file_system_id
  subnet_id      = module.v4.public_subnet_ids[count.index]
}
