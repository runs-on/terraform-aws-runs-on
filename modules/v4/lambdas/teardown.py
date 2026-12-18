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
import json, os, time, urllib.parse, urllib.request, uuid
from concurrent.futures import ThreadPoolExecutor
import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

ecs = boto3.client("ecs", config=Config(connect_timeout=3, read_timeout=10, retries={"mode": "standard", "total_max_attempts": 3}))
s3, cfn = boto3.client("s3"), boto3.client("cloudformation")
STARTED_BY = "runs-on-teardown"
CONTROLLER_SERVICE = "controller"

def valid_response_url(url):
    u = urllib.parse.urlsplit(url or "")
    host = (u.hostname or "").lower()
    return u.scheme == "https" and (host.endswith(".amazonaws.com") or host.endswith(".amazonaws.com.cn"))

def handler(event, context):
    if os.environ.get("MODE", "cfn") == "tf":  # Terraform: an error fails the destroy
        if isinstance(event.get("tf"), dict) and event["tf"].get("action") == "delete":
            cluster = os.environ.get("CLUSTER") or event.get("Cluster") or ""
            if service_gone(cluster):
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

def service_gone(cluster):
    # Terraform destroys the controller ECS service before this invocation
    # (aws_ecs_service.controller depends_on aws_lambda_invocation.teardown).
    # Refuse while the service is still active, even at desired_count = 0 in
    # maintenance mode, so replacing the invocation or a stray delete call
    # never destroys a live stack.
    try:
        out = ecs.describe_services(cluster=cluster, services=[CONTROLLER_SERVICE])
    except ClientError as e:
        if e.response["Error"]["Code"] == "ClusterNotFoundException":
            return True
        raise
    for svc in out.get("services") or []:
        if svc.get("status") != "INACTIVE":
            print("refusing teardown: service %s in cluster %s has status %s" % (
                CONTROLLER_SERVICE, cluster, svc.get("status")))
            return False
    for fail in out.get("failures") or []:
        if fail.get("reason") != "MISSING":
            raise Exception("cannot check service %s in cluster %s: %s" % (
                CONTROLLER_SERVICE, cluster, fail.get("reason")))
    return True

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
    task = start(p, context)
    wait(p, task, context)
    assert_cluster_idle(p["Cluster"])
    for bucket in [p["Bucket"], p.get("CacheBucket")]:
        if bucket:
            empty(bucket, context)

def task_request(context, call):
    # Leave time to report failure even if the SDK uses all its retries.
    for delay in (1, 2, 4, None):
        if context.get_remaining_time_in_millis() < 120000:
            raise TimeoutError("teardown task not confirmed in time: retry deletion")
        try:
            return call()
        except (ClientError, RuntimeError):
            if delay is None:
                raise
            time.sleep(delay)

def start(p, context):
    # Reuse a running task on deletion retries and the same token on an
    # ambiguous RunTask result. Only a rejected placement needs a new token.
    token = uuid.uuid4().hex
    def launch():
        nonlocal token
        running = ecs.list_tasks(cluster=p["Cluster"], startedBy=STARTED_BY)["taskArns"]
        if running:
            return running[0]
        out = ecs.run_task(
            cluster=p["Cluster"], taskDefinition=p["TaskDefinition"], launchType="FARGATE", startedBy=STARTED_BY,
            clientToken=token,
            networkConfiguration={"awsvpcConfiguration": {
                "subnets": p["Subnets"], "securityGroups": p["SecurityGroups"], "assignPublicIp": p["AssignPublicIp"]}},
            overrides={"containerOverrides": [{"name": "runs-ond", "command": ["-stack", p["Stack"], "-teardown"]}]})
        if out.get("failures") or not out.get("tasks"):
            token = uuid.uuid4().hex
            raise RuntimeError("teardown task not started: %s" % json.dumps(out.get("failures")))
        return out["tasks"][0]["taskArn"]
    return task_request(context, launch)

def wait(p, task, context):
    log = "log group /runs-on/%s/controller, stream runs-ond/runs-ond/%s" % (p["Stack"], task.rsplit("/", 1)[-1])
    def describe():
        out = ecs.describe_tasks(cluster=p["Cluster"], tasks=[task])
        if out.get("tasks"):
            return out["tasks"][0]
        # A task just started can be MISSING for a while (eventual
        # consistency): wait for it like a running one.
        if all(f.get("reason") == "MISSING" for f in out.get("failures") or [{}]):
            return {}
        raise RuntimeError("teardown task not found: %s" % log)
    while True:
        result = task_request(context, describe)
        if result.get("lastStatus") == "STOPPED":
            c = next((c for c in result.get("containers", []) if c["name"] == "runs-ond"), {})
            if c.get("exitCode") != 0:
                raise RuntimeError("teardown task exit code %s: %s: see %s" % (
                    c.get("exitCode"), result.get("stoppedReason", ""), log))
            print("teardown task done")
            return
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
