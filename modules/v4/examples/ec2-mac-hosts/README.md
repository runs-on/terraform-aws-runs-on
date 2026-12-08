# macOS runners on EC2 Mac Dedicated Hosts

Runs a RunsOn v4 stack's macOS jobs on EC2 Macs you allocate with Terraform. Each Mac is an enrolled BYOC host of the stack (`byoc = true`): it enrolls itself at first boot and runs each job in a fresh macOS VM, two at most per Mac (Apple's licence).

Status (2026-11-13): the configuration validates; it has not been applied against a real Dedicated Host yet.

RunsOn does not allocate or release Mac Dedicated Hosts itself. A Mac host is billed for 24 hours at least and is scrubbed for one to three hours after its instance stops, so it is fixed capacity that you size here, not capacity a controller scales.

## What it creates

For each entry of `hosts`:

- a Dedicated Host of `instance_type` and its instance, from Amazon's latest macOS AMI, in `subnet_id`;
- an instance role confined to that Mac's host id in the stack bucket: it downloads `runs-on-hostd`, writes its own invitation and certificate request, and reads its certificate. It holds no other permission but Session Manager's;
- user data that enrolls the Mac (`runs-on-hostd enroll -host`), installs the daemon (`runs-on-hostd install -driver vz`, which makes the VM account and logs it in at boot) and restarts the Mac once.

No token or secret is in the user data.

## Before you apply

- The stack has BYOC on (`byoc = true` in the Terraform module, or the CloudFormation parameter `BYOC=true`) and runs a controller release that publishes `runs-on-hostd` in its bucket (`bin/hostd-darwin-arm64`).
- The account's quota of Dedicated Hosts for the instance type is above zero in the region (Service Quotas, "Running Dedicated mac2 Hosts" and the like: zero by default).
- The subnet's Availability Zone offers the instance type, and the subnet reaches the internet.

## Usage

```hcl
aws_region  = "us-east-1"
stack_name  = "runs-on-v4"
bucket_name = "runs-on-v4-bucket-abc123" # the stack's BucketName output
subnet_id   = "subnet-0123456789abcdef0"

guest_image = "ghcr.io/cirruslabs/macos-tahoe-xcode:27.2"

hosts = {
  "mac-1" = { group = "xcode" }
}
```

Then give the stack a runner on that group and a fleet for it, in its config:

```yaml
runners:
  ios:
    backend: byoc/xcode
    platform: macos/arm64
    cpu: 4
    ram: 6
github:
  fleets:
    ios:
      runner: ios
      schedule:
        - name: default
          hot: 2
```

Jobs ask for the fleet with its label: `runs-on: runs-on/fleet=ios/env=<env>`.

A Mac takes its first job once its instance is up (EC2 Macs take several minutes to launch), it has restarted, and it has pulled the guest image (15 minutes for the Xcode image). `roc stack byoc ls` shows it `ready`; the `setup_log_command` output follows its setup.

## Saved VMs

With `internal_disk` (the mount point of the Mac's internal SSD, `/Volumes/Data` on mac2.metal), the VMs live on that disk and guests are restored from saved VMs in a few seconds instead of booted in about 35. Without it, the VMs live on the EBS root volume, where a restore is slower than a boot, so saved VMs are off. The internal SSD is erased when the instance stops or terminates: the images are pulled again.

## Replacing or removing a Mac

The stack binds a host id to the first key that enrolls under it, so a replaced instance needs a new id:

```sh
terraform apply -replace='random_id.host["mac-1"]'
```

The apply waits on the Dedicated Host's scrubbing before the new instance starts, and may time out: apply again. The old host shows `lost`, then `expired`; `roc stack byoc rm` takes it off the list at once. A new macOS AMI or a change to the user data replaces no Mac by itself.

To remove a Mac, `roc stack byoc rm` it, then delete its entry. A Dedicated Host allocated less than 24 hours ago cannot be released yet.

## Security

- Each role reaches one host id's objects. The stack keeps an enrolled host's name, labels and key whatever its role writes later, and refuses an ended one.
- Guests cannot reach the instance metadata service, the VPC or the Mac itself (`runs-on-hostd`'s packet filter rules); the instance requires IMDSv2 with a hop limit of 1.
- Whoever is root on a Mac sees its guests' jobs. Keep Session Manager access to these instances for operators.
