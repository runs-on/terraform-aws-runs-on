# The isolated roles' policies and the EFS file system may come from the
# same plan, their ARNs and id unknown until it applies
# (tests/fixtures/computed-policy-arns).
resource "terraform_data" "policy" {
  input = "bedrock"
}

resource "terraform_data" "file_system" {}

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
}

resource "aws_efs_mount_target" "this" {
  count          = length(module.v4.public_subnet_ids)
  file_system_id = module.v4.efs_file_system_id
  subnet_id      = module.v4.public_subnet_ids[count.index]
}
