# Linux runners in Nitro Sandboxes on an Auto Scaling group

The hosts of the [ec2-nitro-hosts](../ec2-nitro-hosts) example, launched and taken back by an EC2 Auto Scaling group that follows a host pool's load. Jobs start in seconds on a host that is up, the group adds hosts while the pool's jobs fill them, and it removes hosts that run nothing.

RunsOn itself scales nothing: the group, its sizes and its scaling policies are yours, in this example. The stack publishes one metric and each host looks after its own jobs.

## Usage

```hcl
aws_region  = "us-east-1"
stack_name  = "runs-on-v4"
bucket_name = "runs-on-v4-bucket-abc123" # the stack's BucketName output
subnet_ids  = ["subnet-0123456789abcdef0", "subnet-0fedcba9876543210", "subnet-0a1b2c3d4e5f60718"] # one per zone: the stack's SubnetIds output

pool      = "nitro"
min_hosts = 1
max_hosts = 4
```

Apply it, then add the runner and fleet the `pool_config` output prints to the stack's config (`roc stack config apply`), and send jobs to it with `runs-on: runs-on/fleet=nitro/env=<env>`. That is all.

Before you apply: the stack has BYOC on (`byoc = true` in the Terraform module, or the CloudFormation parameter `BYOC=true`, which also turns on the alarms and the metric the group follows), the subnets reach the internet, and the instance type supports Nitro Enclaves and has NVMe drives, where the guests' image and disks go (ec2-nitro-hosts' Sizing). For an arm64 pool set a Graviton `instance_type` (`m8gd.2xlarge`) and apply the example a second time under another `pool`. One instance type can run out in a zone (a group of 400 `m8g.large` stalled on one zone in our test): list others of the same size and architecture, with NVMe drives, in `fallback_instance_types` (`["m7gd.2xlarge", "r8gd.2xlarge"]`), and the group launches them, in that order, when the first has no capacity.

## How it scales

- The stack's controller publishes to CloudWatch, every minute, the guests each BYOC fleet's jobs want: running on hosts, or waiting for a slot (`RunsOn` / `HostPoolGuests`, by `Stack` and `Pool`).
- The group's target tracking policy keeps that number, per host in service, at `target_utilization` (70%) of the `slots` a host has. A burst brings as many hosts as it needs at once, three to four minutes after it starts (1 to 3 hosts in 3.5 minutes on our test stack): jobs waiting for a slot count as wanted.
- When the jobs are gone the group takes back the hosts that run nothing, after about 15 quiet minutes (target tracking's own pace: 3 hosts to 1 in 16 minutes on our test stack).
- A host is ready three to four minutes after its launch: until then the jobs that do not fit wait for a slot. Keep `min_hosts` high enough for your usual load.

## No job is lost to a scale-in

- A host holds scale-in protection on its own instance from before a job starts until `scale_in_after` (5 minutes) after its last one ends, so the group only ever picks hosts that run nothing.
- A host the group terminates all the same (an instance refresh, a rebalance, a scale-in that crossed a job's start) is held by the group's termination hook: it takes no new job, lets its jobs finish, tells the stack it left, and completes the hook itself. The stack drops it from `roc stack byoc ls` at once.
- The group keeps at least one host (`min_hosts`): target tracking has nothing to multiply at zero.

## Spot hosts

`spot = true` runs the hosts on spot instances, which RunsOn supports:

```hcl
instance_type           = "m8id.2xlarge"
fallback_instance_types = ["m6id.2xlarge", "r8id.2xlarge"]
spot                    = true
```

Nothing changes in the stack's config or in the workflows. EC2 may take a spot host back on two minutes' notice, and its jobs are then treated as the jobs of an interrupted RunsOn spot runner:

- The host reads the notice within 5 seconds and tells the stack and its guests. Each job fails within seconds with GitHub's "The runner has received a shutdown signal", and its sandbox ends `interrupted`.
- Once the workflow run has ended, RunsOn asks GitHub to rerun its failed jobs (twice at most, and never for a runner that says `retry=false`). In our test the rerun was asked 2 minutes after the notice.
- The rerun prefers on-demand: a host of the BYOC group that is not a spot instance. With `spot = true` every host of the Auto Scaling group is a spot instance, so the rerun goes to a spot host, unless you enroll an on-demand host into the same BYOC group.
- The host leaves `roc stack byoc ls` within a minute, and the group launches its replacement.

Every job on a host is lost at once, so prefer smaller hosts, and keep jobs too long to rerun on an on-demand fleet. List `fallback_instance_types`: the group then picks the spot pools least likely to be interrupted (`price-capacity-optimized`) among them. `apply` does not wait for the first spot host, which EC2 may refuse for a while.

The group's termination hook waits 30 minutes on an interrupted instance that is already gone. It costs nothing and delays nothing: the replacement launches meanwhile.

## What it creates

- One role and instance profile for the group's instances. An instance makes its own host id at its first boot, under a prefix that is the group's, and the role may enroll under ids of that prefix only. The stack gives every host of the prefix the labels of the group's record (`hosts/groups/<prefix>.json` in the stack's bucket, which this example writes and the role cannot), whatever the host asks for. So an instance that is taken over can enroll more hosts of this pool, and never one that takes another pool's jobs. The role also makes the guests' image volumes (tagged as the group's, attached to the group's instances only; when `guest_image.owner` is your own AWS account id, its `VolumeOfAnImageSnapshot` policy also requires the `runs-on-nitro-guest-image=true` tag on the AMI's EBS snapshot so hosts cannot create volumes from unrelated snapshots), and sets its own scale-in protection and completes its own termination hook on this group and no other.
- The group's record in the stack's bucket: its id prefix and its labels.
- A launch template with Nitro Enclaves on and the setup script of ec2-nitro-hosts, and the group with its termination hook.
- One target tracking policy on the pool's metric, with the two CloudWatch alarms Auto Scaling makes for it.

## Cost

A host costs its instance whether its guests are used or not. On on-demand instances that is more than one spot instance per job unless the jobs are short and the hosts well used: use hosts for the start time, and size `min_hosts` and `target_utilization` for it. Sizing (`slots`, `guests_vcpus`, `guests_memory_mib`), the guests' image and upgrades are as in ec2-nitro-hosts.

Spot hosts cost less: see Spot hosts, above.
