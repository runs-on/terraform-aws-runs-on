# Linux runners in Nitro Sandboxes on your own EC2 instances

Runs a RunsOn v4 stack's Linux jobs on EC2 instances you launch with Terraform, x86_64 or Graviton. Each instance is an enrolled BYOC host of the stack (`byoc = true`): it enrolls itself at boot and runs each job in a fresh Firecracker microVM that is an AWS Nitro Sandbox, a child VM of the Nitro hypervisor. It needs no KVM, no nested virtualization and no bare metal, and a job starts in seconds because the instance is already up.

The guests are RunsOn's Ubuntu 26 image, the one its EC2 runners boot: the same files, the same kernel, the same systemd. A job that passes on a RunsOn EC2 runner finds the same tools, `systemctl` and Docker here.

RunsOn does not launch, scale or stop these instances. They are fixed capacity that you size here and pay for whether jobs run or not; jobs that find them full wait for a slot.

## What it creates

For each entry of `hosts`:

- an instance of its `instance_type` with Nitro Enclaves on, from Amazon Linux 2023 with the 6.18 kernel, in `subnet_id`;
- an instance role confined to that host's id in the stack bucket: it downloads `runs-on-hostd`, writes its own invitation and certificate request, and reads its certificate. It finds the guests' AMI, and makes, attaches to itself and deletes the volume it copies the image from: volumes tagged as its own, and no other. It holds no other permission but Session Manager's;
- user data that makes one filesystem of the instance's NVMe drives for the guests (Sizing), installs Firecracker and its jailer (checked against a SHA-256), reserves the guests' memory with kernel boot arguments and restarts the instance once, imports the guests' image from a volume of the AMI's snapshot, enrolls the host (`runs-on-hostd enroll -host`) and installs the daemon (`runs-on-hostd install -driver firecracker -firecracker-backend nitro-direct -jailer ...`), then runs every hour to import a newer image.

No token or secret is in the user data.

## Before you apply

- The stack has BYOC on (`byoc = true` in the Terraform module, or the CloudFormation parameter `BYOC=true`) and runs a controller release that publishes `runs-on-hostd` in its bucket (`bin/hostd-linux-x86_64`, `bin/hostd-linux-aarch64`).
- The subnet reaches the internet, and the instance types support Nitro Enclaves and have NVMe drives (Sizing).

## Usage

```hcl
aws_region  = "us-east-1"
stack_name  = "runs-on-v4"
bucket_name = "runs-on-v4-bucket-abc123" # the stack's BucketName output
subnet_id   = "subnet-0123456789abcdef0"

hosts = {
  "nitro-x64-1"   = { labels = ["nitro"] }
  "nitro-arm64-1" = { instance_type = "m8gd.2xlarge", labels = ["nitro"] }
}
```

Each host enrolls into its `group` (`nitro` by default). Then give the stack a runner and a fleet for each architecture, in its config (applied with `roc stack config apply`):

```yaml
runners:
  nitro-x64:
    backend: byoc/nitro
    platform: linux/x64
    cpu: 2
    ram: 4
  nitro-arm64:
    backend: byoc/nitro
    platform: linux/arm64
    cpu: 2
    ram: 4
github:
  fleets:
    nitro-x64:
      runner: nitro-x64
      max_concurrency: 20
    nitro-arm64:
      runner: nitro-arm64
      max_concurrency: 20
```

Jobs ask for a fleet with its label: `runs-on: runs-on/fleet=nitro-x64/env=<env>`. Each takes a guest of `cpu` vCPUs and `ram` GiB on a host of the group, of the runner's platform, that has the room. A job that finds every host full waits for a slot, and the stack's `hosts-full` alarm fires after five minutes of that.

A host is ready three to four minutes after `terraform apply`: the instance restarts once, then makes a volume of the guests' image and copies it (31 GiB, about two minutes). `roc stack byoc ls` shows it `ready`; the `setup_log_command` output follows its setup.

## Spot instances

This example launches on-demand instances, because nothing here replaces an instance EC2 takes back. For spot hosts use [`ec2-nitro-hosts-autoscaling`](../ec2-nitro-hosts-autoscaling) with `spot = true`: its group replaces an interrupted host.

RunsOn itself supports a host on a spot instance however it was launched: the host reads its interruption notice, its jobs fail within seconds and rerun on-demand, as the jobs of an interrupted RunsOn spot runner do. That example's README has the detail.

## Sizing

- `guests_memory_mib` is reserved at boot and is the guests' alone: the host keeps the rest. Leave it 4 GiB or more.
- `guests_vcpus` is what the guests may use together. They float over the instance's vCPUs, so it may exceed them: the default 12 on a 2xlarge (8 vCPUs) runs six guests of 2 vCPUs.
- `slots` bounds the guests at once, whatever their size.
- The guests' image and disks go on the instance's NVMe drives (instance store): user data makes one XFS of them at boot and mounts it on `/var/lib/runs-on-hostd/firecracker`. Guests start faster from them than from EBS, so the default `instance_type` is a type with such drives (a `d` in its name: `m8id.2xlarge` has one of 474 GB). The root volume (`root_volume_gb`, 30 GiB) keeps the host's system and enrollment.
- A guest's disk is the image plus 16 GiB (about 46 GiB for `ubuntu26-full`) and takes space only as the job writes, but the host keeps room for all of it. It starts a guest only when that room is free on top of what its running guests may still write, and offers only the slots that fit (`roc stack byoc ls` shows them). Count the image twice (a new one is imported next to it) plus 46 GiB per slot: 474 GB fits 8.
- A stop and start empties the drives (a reboot does not): the host makes the filesystem again and imports the image again before it takes jobs (ready 2 min 45 s after the start on our test stack).
- On a type without NVMe drives the guests stay on the root volume: size `root_volume_gb` at 72 GiB (the host's system, and the image twice) plus 46 GiB per slot, 350 for the default 6.

## The guests' image

By default each host follows RunsOn's newest `ubuntu26-full` AMI for its architecture, as the stack's EC2 runners do. The host makes a volume of the AMI's snapshot, copies its root filesystem and its kernel, deletes the volume, adds the RunsOn agent and gives each guest a copy; a guest boots that kernel and the image's systemd. Units that belong to an EC2 instance (SSH, the SSM and CloudWatch agents, RunsOn's launch helpers) are off in a guest.

The host looks for a newer AMI every hour. It imports one while its guests run: they keep the image they booted, and the next guests boot the new one (the first of them waits about 12 s for its disk). No host is replaced, and no job is lost.

To pin an image, or to use one of your own built from RunsOn's, set `guest_image.ami_ids`. A host's role makes volumes of the snapshots of `guest_image.owner` only (RunsOn's account by default): for an image of your own, set `owner` to its account id. When `guest_image.owner` is your own AWS account id, the host's `VolumeOfAnImageSnapshot` policy also requires the `runs-on-nitro-guest-image = true` tag on the AMI's EBS snapshot, so tag your guest image snapshots with `runs-on-nitro-guest-image=true` (that way a compromised host cannot create volumes from unrelated snapshots in the same account). The choice is a tag on the instance (`runs-on-guest-image`), so `terraform apply` changes it in place and the host follows within the hour; `sudo systemctl start runs-on-host-setup` on the host does it at once.

## Confidential sandboxes

By default the sandboxes run in direct mode: the host can read a guest's memory. The instances and their jobs are yours, so that crosses no boundary of RunsOn's.

A confidential sandbox, whose memory the host cannot read, needs a guest kernel with virtio DMB support, which Ubuntu's kernel does not have (it is in Amazon Linux's 6.18 kernel, not in mainline Linux). No setting of the image's kernel changes that. With `confidential_kernel` set for an architecture, the hosts of that architecture run confidential sandboxes, and their guests boot that kernel instead of the image's:

```hcl
confidential_kernel = {
  x86_64 = { url = "https://example.com/bzImage-6.18", sha256 = "..." }
  arm64  = { url = "https://example.com/Image-6.18", sha256 = "..." }
}
```

The guests keep the image's files and systemd, but `uname -r` is your kernel's and none of the image's kernel modules load: build in what your jobs need (Docker's netfilter and overlay filesystem, as Firecracker's guest configuration does). RunsOn publishes no such kernel. It is read when a host is launched: replace the hosts to change it.

## Upgrades

Once installed, `runs-on-hostd` follows the stack's release by itself: after a stack upgrade each host installs the new daemon and the agent for its guests within a couple of minutes. Running jobs are kept. The setup itself runs again at every boot and every hour, for the guests' image only.

## Replacing or removing a host

The stack binds a host id to the first key that enrolls under it, so a replaced instance needs a new id:

```sh
terraform apply -replace='random_id.host["nitro-x64-1"]'
```

The old host shows `silent`, `lost` after 15 minutes, then `expired`; `roc stack byoc rm` takes it off the list at once. A job it was starting gets another sandbox within a few minutes. Drain a host first (`roc stack byoc drain`) to let its jobs finish. A new Amazon Linux AMI or a change to the user data replaces no host by itself.

## Security

- Each role reaches one host id's objects. The stack keeps an enrolled host's name, labels and key whatever its role writes later, and refuses an ended one.
- A guest is a VM with its own kernel. It reaches the internet and the host's DNS servers, never the host, the VPC, the instance metadata service or another guest.
- Each guest's Firecracker runs under Firecracker's jailer: a user of its own, in a directory that holds that guest's disk and nothing of the host's.
- Whoever is root on a host can stop its guests and read their disks and memory. Keep Session Manager access to these instances for operators.
