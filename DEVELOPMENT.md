# Terraform development

Make changes in `runs-on/monorepo`. The Terraform repository is a release
mirror. Install the root mise toolchain, then run these commands from
`terraform/` in the monorepo:

```bash
mise exec opentofu go -- make test-plan
mise exec opentofu tflint -- make fmt-check lint
mise exec opentofu -- make fmt
mise exec terraform-docs -- make docs
```

Use `make help` for individual checks. The plan harness runs native suites
with pinned providers and runs structured Go checks against a local STS
adapter. Keep native suites independent of live AWS credentials.

## IAM Policy Notes

- `modules/control_plane/runtime` is shared by Flex and Fleet. Task-role IAM
  changes there affect both products.
- The EC2 launch policy lists allowed resource types. When enabling launch
  features that use a new resource type, update the list and policy-shape
  tests together.
- Keep IAM policy changes in sync with the monorepo's
  `cloudformation/template.yaml`.

## Live Tests

See the [Terratest harness](modules/flex/test/README.md) for credentials,
scenario scope, and cleanup. `make test-*-ci-image` builds and pushes a fresh
image before running a scenario. Use a raw `make test-*` scenario if you
already have the image and test variables. Configure remote state before
running a live scenario so the janitor can recover if the test is interrupted.

Run releases from the monorepo. Mirror publication inserts the released image
and tag into module defaults.
