# Stack teardown: what a stack being deleted removes besides its template's
# resources, so that it leaves nothing. The template knows nothing of what
# the controller makes while it runs (instances, stopped standbys, MicroVM
# images, sticky disks' volumes and snapshots, the hosts' queues, the pools'
# scale sets on GitHub), so on deletion this runs the controller's own image
# once more, as a task with -teardown (cmd/runs-ond/teardown.go), and waits
# for it; then it empties the stack's buckets, the cache's included, which
# the template then deletes.
#
# Invoked by CloudFormation as the Teardown custom resource, which the
# controller's service depends on: a deletion stops the service first, then
# comes here, then deletes what the task needs. The Terraform module invokes
# it the same way on destroy (aws_lambda_invocation, lifecycle_scope CRUD).
import json, os, time, urllib.parse, urllib.request
from concurrent.futures import ThreadPoolExecutor
import boto3
from botocore.exceptions import ClientError

ecs, s3, cfn = boto3.client("ecs"), boto3.client("s3"), boto3.client("cloudformation")
STARTED_BY = "runs-on-teardown"

def valid_response_url(url):
    u = urllib.parse.urlsplit(url or "")
    host = (u.hostname or "").lower()
    return u.scheme == "https" and (host.endswith(".amazonaws.com") or host.endswith(".amazonaws.com.cn"))

def handler(event, context):
    if os.environ.get("MODE", "cfn") == "tf":  # Terraform: an error fails the destroy
        if isinstance(event.get("tf"), dict) and event["tf"].get("action") == "delete":
            teardown(event, context)
        return {}
    if "RequestType" not in event:
        raise ValueError("unexpected event for CloudFormation teardown")
    status, reason = "SUCCESS", ""
    try:
        stack_id = os.environ.get("STACK") or event["StackId"]
        if event["RequestType"] == "Delete" and leaving(stack_id):
            teardown(event["ResourceProperties"], context)
    except Exception as e:
        print("teardown failed:", e)
        status, reason = "FAILED", str(e)[:800]
    body = json.dumps({
        "Status": status, "Reason": reason, "StackId": event["StackId"], "RequestId": event["RequestId"],
        "LogicalResourceId": event["LogicalResourceId"],
        # One id for the resource's life: a new one on an update would have
        # CloudFormation delete the old.
        "PhysicalResourceId": event.get("PhysicalResourceId") or "teardown",
    }).encode()
    url = event.get("ResponseURL") or ""
    if not valid_response_url(url):
        raise ValueError("refused ResponseURL")
    req = urllib.request.Request(url, data=body, method="PUT", headers={"Content-Type": ""})
    urllib.request.urlopen(req, timeout=30)
    return {}

def leaving(stack):
    # CloudFormation also deletes this resource when an update drops it or
    # rolls back the update that added it: the stack stays, and so does
    # everything it runs.
    status = cfn.describe_stacks(StackName=stack)["Stacks"][0]["StackStatus"]
    print("stack status:", status)
    return status in ("DELETE_IN_PROGRESS", "ROLLBACK_IN_PROGRESS")

def assert_cluster_idle(cluster):
    # Before emptying the stack's buckets, refuse if the controller cluster
    # still has running tasks (or cannot be checked), so a failed task start,
    # image pull failure, or stray invocation never wipes a live stack.
    try:
        running = ecs.list_tasks(cluster=cluster, desiredStatus="RUNNING").get("taskArns") or []
    except ClientError as e:
        if e.response["Error"]["Code"] == "ClusterNotFoundException":
            return
        raise
    if running:
        raise Exception("refusing to empty buckets: cluster %s still has %d running task(s)" % (cluster, len(running)))

def teardown(p, context):
    # Prefer the Lambda's own environment over caller-supplied event fields.
    p = {**p}
    for env_k, prop_k in (("STACK", "Stack"), ("CLUSTER", "Cluster"), ("BUCKET", "Bucket"), ("CACHE_BUCKET", "CacheBucket")):
        if os.environ.get(env_k):
            p[prop_k] = os.environ[env_k]
    task = start(p)
    if task:
        wait(p, task, context)
    assert_cluster_idle(p["Cluster"])
    for bucket in [p["Bucket"], p.get("CacheBucket")]:
        if bucket:
            empty(bucket, context)

def start(p):
    # A task of an earlier attempt that still runs (this function timed
    # out, the deletion was retried) is waited for: never two at once.
    try:
        running = ecs.list_tasks(cluster=p["Cluster"], startedBy=STARTED_BY, desiredStatus="RUNNING")["taskArns"]
        if running:
            return running[0]
        out = ecs.run_task(
            cluster=p["Cluster"], taskDefinition=p["TaskDefinition"], launchType="FARGATE", startedBy=STARTED_BY,
            networkConfiguration={"awsvpcConfiguration": {
                "subnets": p["Subnets"], "securityGroups": p["SecurityGroups"], "assignPublicIp": p["AssignPublicIp"]}},
            overrides={"containerOverrides": [{"name": "runs-ond", "command": ["-stack", p["Stack"], "-teardown"]}]})
    except ClientError as e:
        return skipped("not started: %s" % e)
    if out.get("failures") or not out.get("tasks"):
        return skipped("not started: %s" % json.dumps(out.get("failures")))
    return out["tasks"][0]["taskArn"]

def skipped(why):
    # A stack whose controller cannot run (its image is gone, its creation
    # failed half way) must still delete: what the task would have removed
    # then fails the deletion at the resource it holds, as before.
    print("teardown task", why)
    return None

def wait(p, task, context):
    log = "log group /runs-on/%s/controller, stream runs-ond/runs-ond/%s" % (p["Stack"], task.rsplit("/", 1)[-1])
    while True:
        tasks = ecs.describe_tasks(cluster=p["Cluster"], tasks=[task])["tasks"]
        if tasks and tasks[0]["lastStatus"] == "STOPPED":
            c = next(c for c in tasks[0]["containers"] if c["name"] == "runs-ond")
            if c.get("exitCode") is None:
                return skipped("did not run: %s %s" % (tasks[0].get("stoppedReason", ""), c.get("reason", "")))
            if c["exitCode"] != 0:
                raise Exception("the teardown task exited %d: see %s" % (c["exitCode"], log))
            print("teardown task done")
            return
        if context.get_remaining_time_in_millis() < 120000:
            raise Exception("the teardown task still runs: delete again once it has stopped (%s)" % log)
        time.sleep(5)

# A cache bucket holds millions of objects: the listing feeds eight deletes
# at a time. What the function's 15 minutes leave is deleted by the next
# attempt at the stack's deletion.
def empty(bucket, context):
    def delete(objs):
        errs = s3.delete_objects(Bucket=bucket, Delete={"Objects": objs, "Quiet": True}).get("Errors")
        if errs:
            raise Exception("bucket %s: %s: %s" % (bucket, errs[0]["Key"], errs[0]["Message"]))
    try:
        with ThreadPoolExecutor(8) as pool:
            running = []
            for page in s3.get_paginator("list_object_versions").paginate(Bucket=bucket):
                objs = [{"Key": o["Key"], "VersionId": o["VersionId"]}
                        for o in page.get("Versions", []) + page.get("DeleteMarkers", [])]
                if objs:
                    running.append(pool.submit(delete, objs))
                while len(running) >= 16:
                    running.pop(0).result()
                if context.get_remaining_time_in_millis() < 30000:
                    raise Exception("bucket %s is not empty yet: delete again to go on" % bucket)
            for f in running:
                f.result()
    except ClientError as e:
        if e.response["Error"]["Code"] != "NoSuchBucket":
            raise
