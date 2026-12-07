# The v4 module with an assignable policy and an EFS file system made in
# the same plan (terraform_data's id is unknown until it applies), its mount
# targets made from the module's efs_file_system_id, as the README's example.
resource "terraform_data" "policy" {
  input = "bedrock"
}

resource "terraform_data" "file_system" {}

module "v4" {
  source                 = "../../.."
  name                   = "runs-on-v4-test"
  controller_image       = "public.ecr.aws/example/runs-on-v4@sha256:0000000000000000000000000000000000000000000000000000000000000000"
  github_organization    = "runs-on"
  products               = ["github", "sandbox", "claude_code"]
  vpc_id                 = "vpc-0123456789abcdef0"
  public_subnet_ids      = ["subnet-0123456789abcdef0"]
  assignable_policy_arns = ["arn:aws:iam::123456789012:policy/${terraform_data.policy.id}"]
  efs                    = { file_system_id = terraform_data.file_system.id }
}

resource "aws_efs_mount_target" "this" {
  count          = length(module.v4.public_subnet_ids)
  file_system_id = module.v4.efs_file_system_id
  subnet_id      = module.v4.public_subnet_ids[count.index]
}
