import base64
import datetime
import hashlib
import io
import json
import os
import sys
import types
import unittest
from pathlib import Path

# Stub boto3 before importing sandbox_api / resolver so tests run without AWS SDK or credentials.
if "boto3" not in sys.modules:
    fake_boto3 = types.ModuleType("boto3")
    fake_boto3.client = lambda *_args, **_kwargs: None
    sys.modules["boto3"] = fake_boto3

os.environ.setdefault("TABLE", "test-table")
os.environ.setdefault("QUEUE_URL", "https://sqs.us-east-1.amazonaws.com/123456789012/test-q")
os.environ.setdefault("STACK", "runs-on-v4-test")
os.environ.setdefault("AWS_REGION", "us-east-1")
os.environ.setdefault("BUCKET", "test-substrate-bucket")
os.environ.setdefault("ROLE_ID", "AROAINSTANCE")
os.environ.setdefault("ISOLATED_ROLE_ID", "AROAISOLATED")
os.environ.setdefault("MICROVM_ROLE_ID", "AROAMICROVM")
os.environ.setdefault("ISOLATED_MICROVM_ROLE_ID", "AROAISOLATEDMV")
os.environ.setdefault("HOST_GUEST_ROLE_ID", "AROAHOSTGUEST")
os.environ.setdefault("ISOLATED_HOST_GUEST_ROLE_ID", "AROAISOLATEDHG")
os.environ.setdefault("USER_ROLE_ARN", "arn:aws:iam::123456789012:role/runs-on/runs-on-v4-test/runs-on-v4-test-user-0001")
os.environ.setdefault("AGENT_ROLE_ID", "AROAAGENT")
os.environ.setdefault("AGENT_HOST_GUEST_ROLE_ID", "AROAAGENTHG")
os.environ.setdefault("HOST_ROLE_ID", "AROAHOST")
os.environ.setdefault("MICROVM_BUILD_ROLE_ID", "AROAMVBUILD")

sys.path.insert(0, str(Path(__file__).resolve().parent))
import resolver  # noqa: E402
import sandbox_api  # noqa: E402

USER_ARN = "arn:aws:sts::123456789012:assumed-role/developer/sess-1"
USER_OWNER = "arn:aws:sts::123456789012:assumed-role/developer"
OTHER_ARN = "arn:aws:sts::123456789012:assumed-role/other/sess-2"
OP_ROLE_ARN = "arn:aws:iam::123456789012:role/runs-on-v4-test-operator"
OP_CALLER_ARN = "arn:aws:sts::123456789012:assumed-role/runs-on-v4-test-operator/roc"
ALICE_ARN = "arn:aws:sts::123456789012:assumed-role/runs-on-v4-test-user-0001/claude.user_01ALICE"
BOB_ARN = "arn:aws:sts::123456789012:assumed-role/runs-on-v4-test-user-0001/claude.user_01BOB"


class ConditionalCheckFailed(Exception):
    pass


class FakeDDB:
    def __init__(self):
        self.items = {}
        self.get_calls = []
        self.exceptions = types.SimpleNamespace(ConditionalCheckFailedException=ConditionalCheckFailed)
        self.fail_delete_conditional = False

    def put_doc(self, pk, doc, shard=None):
        item = {"pk": {"S": pk}, "doc": {"S": json.dumps(doc)}}
        if shard is not None:
            item["shard"] = {"S": shard}
        self.items[pk] = item

    def get_item(self, TableName, Key, ConsistentRead=True):
        pk = Key["pk"]["S"]
        self.get_calls.append(pk)
        if pk in self.items:
            return {"Item": self.items[pk]}
        return {}

    def put_item(self, TableName, Item, ConditionExpression=None):
        pk = Item["pk"]["S"]
        if ConditionExpression == "attribute_not_exists(pk)" and pk in self.items:
            raise ConditionalCheckFailed("exists")
        self.items[pk] = Item

    def delete_item(self, TableName, Key, ConditionExpression=None, ExpressionAttributeValues=None):
        if self.fail_delete_conditional:
            raise ConditionalCheckFailed("changed")
        pk = Key["pk"]["S"]
        self.items.pop(pk, None)

    def query(self, TableName, IndexName, KeyConditionExpression, ExpressionAttributeNames, ExpressionAttributeValues, **_kw):
        want = ExpressionAttributeValues[":s"]["S"]
        matched = [it for it in self.items.values() if it.get("shard", {}).get("S") == want]
        return {"Items": matched}

    def batch_get_item(self, RequestItems):
        table = next(iter(RequestItems))
        keys = RequestItems[table]["Keys"]
        res = [self.items[k["pk"]["S"]] for k in keys if k["pk"]["S"] in self.items]
        return {"Responses": {table: res}}


class FakeSQS:
    def __init__(self):
        self.messages = []
        self.fail_next = False

    def send_message(self, QueueUrl, MessageBody):
        if self.fail_next:
            self.fail_next = False
            raise RuntimeError("sqs down")
        self.messages.append(json.loads(MessageBody))
        return {"MessageId": "m-1"}


class InvocationDoesNotExist(Exception):
    pass


class AccessDenied(Exception):  # S3's answer to a missing key without a bucket-wide ListBucket
    pass


class NoSuchKey(Exception):
    pass


class FakeSSM:
    def __init__(self):
        self.exceptions = types.SimpleNamespace(InvocationDoesNotExist=InvocationDoesNotExist)
        self.online = {}  # instance id -> platform
        self.sent, self.started, self.terminated = [], [], []
        self.invocations = {}
        self.sessions = []

    def get_parameter(self, Name):
        return {"Parameter": {"Value": json.dumps({"roles": {"operator": OP_ROLE_ARN}})}}

    def describe_instance_information(self, Filters):
        iid = Filters[0]["Values"][0]
        if iid not in self.online:
            return {"InstanceInformationList": []}
        return {"InstanceInformationList": [{"InstanceId": iid, "PingStatus": "Online", "PlatformType": self.online[iid]}]}

    def send_command(self, **kw):
        self.sent.append(kw)
        return {"Command": {"CommandId": "0b0e2b4c-1d2f-4a5b-8c9d-0e1f2a3b4c5d"}}

    def get_command_invocation(self, CommandId, InstanceId):
        if (CommandId, InstanceId) not in self.invocations:
            raise InvocationDoesNotExist()
        return self.invocations[(CommandId, InstanceId)]

    def start_session(self, **kw):
        self.started.append(kw)
        return {"SessionId": "fn-0abc", "TokenValue": "tok", "StreamUrl": "wss://ssmmessages/x"}

    def describe_sessions(self, State, Filters):
        sid = Filters[0]["value"]
        return {"Sessions": [x for x in self.sessions if x["SessionId"] == sid]}

    def terminate_session(self, SessionId):
        self.terminated.append(SessionId)
        return {"SessionId": SessionId}


class FakeS3:
    def __init__(self):
        self.objects = {}
        self.exceptions = types.SimpleNamespace(NoSuchKey=NoSuchKey)

    def put_object(self, Bucket, Key, Body):
        self.objects[Key] = Body if isinstance(Body, bytes) else Body.encode()

    def get_object(self, Bucket, Key):
        if Key not in self.objects:
            raise AccessDenied(Key)
        return {"Body": io.BytesIO(self.objects[Key])}

    def list_objects_v2(self, Bucket, Prefix, MaxKeys, StartAfter=""):
        keys = sorted(k for k in self.objects if k.startswith(Prefix) and k > StartAfter)
        return {"Contents": [{"Key": k, "Size": len(self.objects[k])} for k in keys[:MaxKeys]], "IsTruncated": len(keys) > MaxKeys}


def make_event(method, path, body=None, owner=USER_ARN, qs=None, user_id=None, headers=None):
    iam = {"userArn": owner} if owner else {}
    if user_id is not None:
        iam["userId"] = user_id
    ev = {
        "rawPath": path,
        "requestContext": {
            "http": {"method": method},
            "authorizer": {"iam": iam} if iam else {},
        },
    }
    if body is not None:
        ev["body"] = body if isinstance(body, str) else json.dumps(body)
    if qs is not None:
        ev["queryStringParameters"] = qs
    if headers is not None:
        ev["headers"] = headers
    return ev


def sample_ctl_fleets():
    return {
        "at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "fleets": [
            {
                "id": "api-fleet:python",
                "product": "sandbox",
                "name": "python",
                "state": "ready",
                "runner": "python-micro",
                "backend": "lambda",
                "max_concurrency": 30,
                "max_ttl": "15m",
                "default_ttl": "15m",
                "counts": {"live": 4, "warm": 3, "queued": 0},
                "error": None,
            },
            {
                "id": "api-fleet:devbox",
                "product": "sandbox",
                "name": "devbox",
                "state": "ready",
                "runner": "ec2-dev",
                "backend": "ec2",
                "max_concurrency": 10,
                "max_ttl": "4h",
                "default_ttl": "4h",
                "counts": {"live": 1, "warm": 0, "queued": 0},
                "error": None,
                "people": True,
            },
            {
                "id": "api-fleet:mac-broken",
                "product": "sandbox",
                "name": "mac-broken",
                "state": "broken",
                "runner": "mac-m4",
                "backend": "byoc/m4-studio",
                "max_concurrency": 2,
                "max_ttl": "2h",
                "default_ttl": "2h",
                "counts": {"live": 0, "warm": 0, "queued": 0},
                "error": "unknown image",
            },
            {
                "id": "scaleset:1/ci-small",
                "product": "github",
                "key": "ci-small",
                "name": "ci-small",
                "state": "ready",
                "runner": "2cpu-linux-x64",
                "backend": "ec2",
                "max_concurrency": 20,
                "max_ttl": "6h",
                "default_ttl": "6h",
                "counts": {"live": 2, "warm": 1, "queued": 0},
                "error": None,
                "target": "acme",
                "label": "runs-on/fleet=ci-small/env=test",
            },
            {
                "id": "cc:backend",
                "product": "claude_code",
                "name": "backend",
                "state": "ready",
                "runner": "cc-ec2",
                "backend": "ec2",
                "max_concurrency": 5,
                "max_ttl": "8h",
                "default_ttl": "8h",
                "counts": {"live": 1, "warm": 1, "queued": 0},
                "error": None,
            },
        ],
        "flex": {
            "sandbox": {
                "allow": {"ec2": ["*.large", "*.xlarge", "c8g.2xlarge"], "lambda": ["512mb", "2gb"]},
                "max_concurrency": 20,
                "max_ttl": "12h",
                "default_ttl": "1h",
                "counts": {"live": 2, "queued": 0},
            },
            "github": {
                "allow": {"ec2": ["*"], "lambda": ["*"]},
                "allowed_organizations": ["acme"],
                "max_concurrency": 50,
                "max_ttl": "12h",
                "default_ttl": "12h",
                "counts": {"live": 3, "queued": 0},
            },
        },
    }


class SandboxAPITest(unittest.TestCase):
    def setUp(self):
        self.ddb = FakeDDB()
        self.sqs = FakeSQS()
        self.ssm = FakeSSM()
        self.s3 = FakeS3()
        sandbox_api.ddb = self.ddb
        sandbox_api.sqs = self.sqs
        sandbox_api.ssm = self.ssm
        sandbox_api.s3 = self.s3
        sandbox_api._operator.clear()
        sandbox_api._account.clear()
        sandbox_api.MICROVM_ROLES[False] = "AROAMICROVM"
        sandbox_api.MICROVM_ROLES[True] = "AROAISOLATEDMV"
        resolver.ddb = self.ddb
        self.ctx = types.SimpleNamespace(invoked_function_arn="arn:aws:lambda:us-east-1:123456789012:function:runs-on-v4-test-sandbox-api")
        self.ddb.put_doc("CTL#fleets", sample_ctl_fleets())
        orig_monotonic, orig_sleep = sandbox_api.monotonic, sandbox_api.sleep
        def restore_clock():
            sandbox_api.monotonic = orig_monotonic
            sandbox_api.sleep = orig_sleep
        self.addCleanup(restore_clock)

    def resolve(self, alias, event):
        arn = "arn:aws:lambda:us-east-1:123456789012:function:resolver"
        if alias:
            arn += ":" + alias
        return resolver.handler(event, types.SimpleNamespace(invoked_function_arn=arn))

    def test_resolver_rejects_unknown_qualifiers(self):
        for alias in ("logs", "logs-other", "1", "$LATEST", "logs-github:other"):
            self.assertEqual(self.resolve(alias, {"fleets": True}), {"error": "not found"})

    def test_log_reader_matrix(self):
        github, api, agent = ("sb-" + str(n) * 16 for n in range(3))
        rq, key = "rq-" + "0" * 16, "a" * 24
        session = "session_" + key
        for sb, product in ((github, "github"), (api, "api"), (agent, "claude-code")):
            self.ddb.put_doc("SB#" + sb, {
                "id": sb, "isolated": product != "github", "agent_session": product == "claude-code",
                "instance": {"id": "i-1", "log_prefix": "logs/%s/ROLE:i-1/" % product},
                "binding": {"external_id": "api:" + rq} if sb == api else {},
            })
        self.ddb.put_doc("R#" + rq, {"id": rq, "sandbox": api, "status": "succeeded", "command": "private",
                                    "owner": "person", "env": {"TOKEN": "private"}})
        self.ddb.put_doc("J#42", {"id": 42, "runner_name": github, "sandbox": agent})
        self.ddb.items["CS#" + key] = {"values": {"SS": [github, agent]}}
        cases = (("logs-github", github, "42"), ("logs-sandbox", api, rq),
                 ("logs-claude-code", agent, session))
        for reader, own, target in cases:
            for _, sb, ref in cases:
                for i in (sb, ref):
                    with self.subTest(role=reader, target=i):
                        result = self.resolve(reader, {"id": i, "product": "github", "role": "logs"})
                        if sb != own:
                            self.assertEqual(result, {"error": "not found"})
                            continue
                        self.assertEqual([row["id"] for row in result["sandboxes"]], [own])
                        self.assertNotIn("group", result["sandboxes"][0]["logs"])
                        if target == rq:
                            self.assertEqual(result["request"], {"id": rq, "status": "succeeded", "uri": resolver.uri(rq)})
            for action in ("list", "fleets"):
                self.assertEqual(self.resolve(reader, {action: True, "id": own}), {"error": "not found"})
        # The global role retains the original resolver, including request
        # details and the CloudWatch group. No resolver returns env values.
        result = self.resolve("", {"id": rq})
        self.assertEqual(result["request"]["command"], "private")
        self.assertEqual(result["request"]["env"], ["TOKEN"])
        self.assertTrue(result["sandboxes"][0]["logs"]["group"].endswith("/sandboxes/api"))

    def test_readers_see_why_work_waits_or_failed(self):
        rq = "rq-" + "0" * 16
        wait = {"reason": "backoff", "held": 2}
        self.ddb.put_doc("CTL#waiting", {"at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                                        "groups": {"g": wait}})
        row = {"id": rq, "group": "g", "status": "queued", "command": "private",
               "owner": "person", "env": {"TOKEN": "private"}, "exit_code": None}
        self.ddb.put_doc("R#" + rq, row)
        self.ddb.put_doc("J#42", {"id": 42, "status": "queued", "group": "g"})
        result = self.resolve("logs-sandbox", {"id": rq})
        self.assertEqual(result, {"request": {"id": rq, "uri": resolver.uri(rq), "status": "queued",
                                              "waiting": wait}, "sandboxes": []})
        self.assertEqual(self.resolve("logs-github", {"id": "42"})["job"]["waiting"], wait)
        row.update(status="error", error="unknown fleet")
        self.ddb.put_doc("R#" + rq, row)
        self.assertEqual(self.resolve("logs-sandbox", {"id": rq})["request"],
                         {"id": rq, "uri": resolver.uri(rq), "status": "error", "error": "unknown fleet"})
        row.update(status="succeeded", error="", exit_code=0)
        self.ddb.put_doc("R#" + rq, row)
        self.assertEqual(self.resolve("logs-sandbox", {"id": rq})["request"],
                         {"id": rq, "uri": resolver.uri(rq), "status": "succeeded", "exit_code": 0})

    def test_product_reader_sees_launch_and_failure_before_logs_exist(self):
        sb = "sb-" + "0" * 16
        roles = (("logs-github", {}), ("logs-sandbox", {"isolated": True}),
                 ("logs-claude-code", {"isolated": True, "agent_session": True}))
        for owner, flags in roles:
            for state in ("requested", "ended"):
                row = {"id": sb, "state": state, **flags}
                if state == "ended":
                    row["end"] = {"code": "launch_failed"}
                self.ddb.put_doc("SB#" + sb, row)
                for reader, _ in roles:
                    result = self.resolve(reader, {"id": sb})
                    if reader != owner:
                        self.assertEqual(result, {"error": "not found"})
                        continue
                    view, = result["sandboxes"]
                    self.assertEqual(view["state"], state)
                    self.assertEqual(view.get("end"), row.get("end"))
                    self.assertNotIn("logs", view)

    def test_product_reader_checks_both_the_role_and_the_stored_prefix(self):
        sb, rq = "sb-" + "1" * 16, "rq-" + "1" * 16
        self.ddb.put_doc("R#" + rq, {"id": rq, "sandbox": sb})
        for prefix in ("logs/ROLE:i-1/", "logs/api-other/ROLE:i-1/", "logs/github/ROLE:i-1/"):
            self.ddb.put_doc("SB#" + sb, {"id": sb, "isolated": True, "instance": {"log_prefix": prefix}})
            for reader in ("logs-github", "logs-sandbox", "logs-claude-code"):
                self.assertEqual(self.resolve(reader, {"id": sb}), {"error": "not found"})
            self.assertEqual(self.resolve("logs-sandbox", {"id": rq})["sandboxes"], [])
            # The global resolver still follows the location stored at launch.
            self.assertEqual(self.resolve("", {"id": sb})["sandboxes"][0]["id"], sb)

    def test_log_locations_use_the_stamped_role(self):
        for instance, session in (("i-1", "i-1"), ("host-abc.1", "host-abc.1"),
                                  ("microvm-abc", "Lambda-microvmsExecutor-microvm-abc")):
            sb = {"id": "sb-1", "isolated": True, "instance": {"id": instance}}
            request = {"id": "rq-1", "instance": {"id": instance}}
            self.assertIsNone(sandbox_api.view(request)["logs"])
            self.assertNotIn("logs", resolver.sandbox(sb))
            prefix = "logs/api/AROAFLEET:" + session + "/"
            sb["instance"]["log_prefix"] = prefix
            self.assertEqual(resolver.sandbox(sb)["logs"]["prefix"], prefix)
            self.assertEqual(sandbox_api.view(request, sb)["logs"]["prefix"], prefix)
            request["log_prefix"] = prefix
            self.assertEqual(sandbox_api.view(request)["logs"]["prefix"], prefix)

    def call(self, method, path, body=None, owner=USER_ARN, qs=None, headers=None):
        res = sandbox_api.handler(make_event(method, path, body=body, owner=owner, qs=qs, headers=headers), self.ctx)
        parsed = json.loads(res["body"]) if res["body"] else None
        return res["statusCode"], parsed, res["headers"]

    def test_auth_and_routing(self):
        code, body, _ = self.call("GET", "/v1/sandboxes", owner="")
        self.assertEqual(code, 403)
        self.assertEqual(body["code"], "forbidden")

        code, body, _ = self.call("GET", "/v1/unknown")
        self.assertEqual(code, 404)
        self.assertEqual(body["code"], "not_found")

        code, body, headers = self.call("POST", "/v1/fleets")
        self.assertEqual(code, 405)
        self.assertEqual(body["code"], "invalid_request")
        self.assertEqual(headers["allow"], "GET")

    def test_create_oneof_and_validation(self):
        # Neither fleet nor flex
        code, body, _ = self.call("POST", "/v1/sandboxes", {"command": "echo hi"})
        self.assertEqual((code, body["code"]), (400, "invalid_request"))

        # Both fleet and flex
        code, body, _ = self.call("POST", "/v1/sandboxes", {"fleet": "devbox", "flex": {}})
        self.assertEqual((code, body["code"]), (400, "invalid_request"))

        # Payload too large
        code, body, _ = self.call("POST", "/v1/sandboxes", "x" * 70000)
        self.assertEqual((code, body["code"]), (413, "payload_too_large"))

        # Missing CTL#fleets -> 503 unavailable
        self.ddb.items.pop("CTL#fleets")
        code, body, _ = self.call("POST", "/v1/sandboxes", {"fleet": "devbox"})
        self.assertEqual((code, body["code"]), (503, "unavailable"))

    def test_create_fleet_mode(self):
        # Fleet not found
        code, body, _ = self.call("POST", "/v1/sandboxes", {"fleet": "nope"})
        self.assertEqual((code, body["code"]), (400, "fleet_not_found"))

        # Fleet unavailable (broken)
        code, body, _ = self.call("POST", "/v1/sandboxes", {"fleet": "mac-broken"})
        self.assertEqual((code, body["code"]), (400, "fleet_unavailable"))
        self.assertIn("unknown image", body["error"])

        # Lambda fleet requires command
        code, body, _ = self.call("POST", "/v1/sandboxes", {"fleet": "python"})
        self.assertEqual((code, body["code"]), (400, "invalid_request"))

        # TTL exceeds fleet max_ttl
        code, body, _ = self.call("POST", "/v1/sandboxes", {"fleet": "python", "command": "pytest", "ttl": "2h"})
        self.assertEqual((code, body["code"]), (400, "ttl_exceeded"))

        # Valid fleet request (default_ttl applied, env names only)
        code, body, _ = self.call("POST", "/v1/sandboxes", {
            "fleet": "python",
            "command": "pytest -q",
            "env": {"SECRET_KEY": "topsecret", "CI": "true"},
        })
        self.assertEqual(code, 202)
        self.assertEqual(body["fleet"], "python")
        self.assertIsNone(body["flex"])
        self.assertEqual(body["ttl"], "15m")
        self.assertEqual(body["env"], ["CI", "SECRET_KEY"])
        self.assertEqual(body["status"], "queued")
        self.assertIsNone(body["sandbox_id"])
        self.assertIsNone(body["instance"])
        self.assertIsNone(body["logs"])
        self.assertIsNone(body["exit_code"])
        self.assertEqual(body["failures"], 0)
        self.assertIsNotNone(body["created_at"])
        self.assertIsNotNone(body["updated_at"])
        self.assertIsNone(body["started_at"])
        self.assertIsNone(body["ended_at"])
        self.assertEqual(len(self.sqs.messages), 1)
        self.assertEqual(self.sqs.messages[0], {"op": "create", "id": body["id"]})

    def test_create_flex_mode_and_label_shorthand(self):
        # Structured EC2 flex
        code, body, _ = self.call("POST", "/v1/sandboxes", {
            "flex": {"backend": "ec2", "family": ["c8g.2xlarge"], "spot": False, "extras": ["efs"]},
            "command": "make test",
            "ttl": "45m",
        })
        self.assertEqual(code, 202)
        self.assertIsNone(body["fleet"])
        self.assertEqual(body["flex"], {"backend": "ec2", "family": ["c8g.2xlarge"], "spot": False, "extras": ["efs"]})
        self.assertEqual(body["ttl"], "45m")

        # Label string shorthand normalized to object
        code, body, _ = self.call("POST", "/v1/sandboxes", {
            "flex": "backend=lambda/size=2gb/image=python",
            "command": "pytest",
        })
        self.assertEqual(code, 202)
        self.assertEqual(body["flex"], {"backend": "lambda", "size": "2gb", "image": "python"})
        self.assertEqual(body["ttl"], "1h")

        # Label string with lists and booleans
        code, body, _ = self.call("POST", "/v1/sandboxes", {
            "flex": "family=c8g.2xlarge+m7a.large/cpu=4+8/spot=false/nested-virt",
            "command": "uname -a",
        })
        self.assertEqual(code, 202)
        self.assertEqual(body["flex"], {
            "family": ["c8g.2xlarge", "m7a.large"],
            "cpu": [4, 8],
            "spot": False,
            "nested_virt": True,
        })

        # Disallowed EC2 family
        code, body, _ = self.call("POST", "/v1/sandboxes", {
            "flex": {"backend": "ec2", "family": ["p5.48xlarge"]},
            "command": "echo hi",
        })
        self.assertEqual((code, body["code"]), (400, "not_allowed"))

        # Disallowed Lambda size
        code, body, _ = self.call("POST", "/v1/sandboxes", {
            "flex": {"backend": "lambda", "size": "8gb"},
            "command": "pytest",
        })
        self.assertEqual((code, body["code"]), (400, "not_allowed"))

        # Lambda flex requires command
        code, body, _ = self.call("POST", "/v1/sandboxes", {
            "flex": {"backend": "lambda", "size": "2gb"},
        })
        self.assertEqual((code, body["code"]), (400, "invalid_request"))

        # Lambda flex rejects EC2-only fields (including explicit spot=false)
        for bad in ({"backend": "lambda", "size": "2gb", "extras": ["efs"]},
                    {"backend": "lambda", "size": "2gb", "spot": False}):
            code, body, _ = self.call("POST", "/v1/sandboxes", {"flex": bad, "command": "pytest"})
            self.assertEqual((code, body["code"]), (400, "invalid_request"))

        # Lambda flex caps TTL at 8h even though flex.max_ttl is 12h
        code, body, _ = self.call("POST", "/v1/sandboxes", {
            "flex": {"backend": "lambda", "size": "2gb"},
            "command": "pytest",
            "ttl": "9h",
        })
        self.assertEqual((code, body["code"]), (400, "ttl_exceeded"))

        # Flex disabled
        ctl = sample_ctl_fleets()
        ctl["flex"].pop("sandbox")
        self.ddb.put_doc("CTL#fleets", ctl)
        code, body, _ = self.call("POST", "/v1/sandboxes", {"flex": {"runner": "2cpu-linux-x64"}})
        self.assertEqual((code, body["code"]), (400, "flex_disabled"))

    def test_list_filters_and_instance_variants(self):
        r1 = {
            "id": "rq-01j9k8m2n4p6q8r1",
            "owner": USER_OWNER,
            "created": "2026-12-03T16:40:00.000000Z",
            "updated": "2026-12-03T16:40:02.000000Z",
            "started": "2026-12-03T16:40:02.000000Z",
            "expires_at": "2026-12-03T17:25:02Z",
            "status": "running",
            "fleet": "devbox",
            "sandbox": "sb-01j9k8m2v9x1z3b5",
            "instance": {"backend": "ec2", "id": "i-0abc123", "type": "c8g.2xlarge", "lifecycle": "on-demand", "zone": "us-east-1a"},
            "log_prefix": "logs/api/AROAISOLATED:i-0abc123/",
        }
        r2 = {
            "id": "rq-01j9k8m2n4p6q8r2",
            "owner": "arn:aws:sts::123456789012:assumed-role/other",
            "created": "2026-12-03T16:41:00.000000Z",
            "updated": "2026-12-03T16:41:05.000000Z",
            "status": "succeeded",
            "exit_code": 0,
            "fleet": "python",
            "sandbox": "sb-01j9k8m2v9x1z3b6",
            "instance": {"backend": "lambda", "id": "microvm-xyz", "size": "2gb"},
        }
        r3 = {
            "id": "rq-01j9k8m2n4p6q8r3",
            "owner": USER_OWNER,
            "created": "2026-12-03T16:42:00.000000Z",
            "updated": "2026-12-03T16:42:05.000000Z",
            "status": "running",
            "fleet": "mac",
            "sandbox": "sb-01j9k8m2v9x1z3b7",
            "instance": {"backend": "byoc/m4-studio", "id": "host-40bc252374679570.0001a2b3"},
        }
        for r in (r1, r2, r3):
            self.ddb.put_doc("R#" + r["id"], r, shard=sandbox_api.shard(r["id"]))

        # Own only
        code, body, _ = self.call("GET", "/v1/sandboxes")
        self.assertEqual(code, 200)
        self.assertEqual([s["id"] for s in body["sandboxes"]], [r3["id"], r1["id"]])
        self.assertEqual(body["sandboxes"][0]["instance"], {"backend": "byoc/m4-studio", "id": "host-40bc252374679570.0001a2b3"})
        self.assertEqual(body["sandboxes"][1]["expires_at"], "2026-12-03T17:25:02Z")
        self.assertEqual(body["sandboxes"][1]["logs"]["prefix"], "logs/api/AROAISOLATED:i-0abc123/")

        # Everyone's is the operator's alone
        code, body, _ = self.call("GET", "/v1/sandboxes", qs={"all": "true"})
        self.assertEqual((code, body["code"]), (403, "forbidden"))

        # All + fleet filter + exit_code 0 preserved
        code, body, _ = self.call("GET", "/v1/sandboxes", qs={"all": "true", "fleet": "python"}, owner=OP_CALLER_ARN)
        self.assertEqual(code, 200)
        self.assertEqual(len(body["sandboxes"]), 1)
        self.assertEqual(body["sandboxes"][0]["exit_code"], 0)
        self.assertEqual(body["sandboxes"][0]["instance"], {"backend": "lambda", "id": "microvm-xyz", "size": "2gb"})

        # Status filter
        code, body, _ = self.call("GET", "/v1/sandboxes", qs={"all": "true", "status": "succeeded"}, owner=OP_CALLER_ARN)
        self.assertEqual(code, 200)
        self.assertEqual([s["id"] for s in body["sandboxes"]], [r2["id"]])

        # Invalid status
        code, body, _ = self.call("GET", "/v1/sandboxes", qs={"status": "bogus"})
        self.assertEqual((code, body["code"]), (400, "invalid_request"))

    def test_patch_and_delete_rbac_and_errors(self):
        rid = "rq-01j9k8m2n4p6q8r9"
        self.ddb.put_doc("R#" + rid, {
            "id": rid, "owner": USER_OWNER, "status": "running",
            "created": "2026-12-03T16:40:00Z", "updated": "2026-12-03T16:40:00Z",
        }, shard=sandbox_api.shard(rid))

        # Another caller does not see it
        code, body, _ = self.call("PATCH", "/v1/sandboxes/" + rid, {"ttl": "2h"}, owner=OTHER_ARN)
        self.assertEqual((code, body["code"]), (404, "not_found"))
        code, body, _ = self.call("DELETE", "/v1/sandboxes/" + rid, owner=OTHER_ARN)
        self.assertEqual((code, body["code"]), (404, "not_found"))
        code, body, _ = self.call("GET", "/v1/sandboxes/" + rid, owner=OTHER_ARN)
        self.assertEqual((code, body["code"]), (404, "not_found"))
        code, body, _ = self.call("GET", "/v1/sandboxes/" + rid, owner=OP_CALLER_ARN)
        self.assertEqual(code, 200)

        # Operator allowed
        code, body, _ = self.call("PATCH", "/v1/sandboxes/" + rid, {"ttl": "2h"}, owner=OP_CALLER_ARN)
        self.assertEqual(code, 202)
        self.assertEqual(self.sqs.messages[-1], {"op": "extend", "id": rid, "ttl": "2h"})

        # Invalid PATCH body (extra key / short ttl)
        code, body, _ = self.call("PATCH", "/v1/sandboxes/" + rid, {"ttl": "2h", "extra": 1})
        self.assertEqual((code, body["code"]), (400, "invalid_request"))
        code, body, _ = self.call("PATCH", "/v1/sandboxes/" + rid, {"ttl": "30s"})
        self.assertEqual((code, body["code"]), (400, "invalid_request"))

        # Ended sandbox -> 409 sandbox_ended
        self.ddb.put_doc("R#" + rid, {
            "id": rid, "owner": USER_OWNER, "status": "succeeded", "exit_code": 0,
            "created": "2026-12-03T16:40:00Z", "updated": "2026-12-03T16:41:00Z",
        })
        code, body, _ = self.call("PATCH", "/v1/sandboxes/" + rid, {"ttl": "2h"})
        self.assertEqual((code, body["code"]), (409, "sandbox_ended"))

    def test_people_own_their_sandboxes(self):
        self.assertEqual(sandbox_api.caller(ALICE_ARN), "claude:user_01ALICE")
        self.assertEqual(sandbox_api.caller(USER_ARN), USER_OWNER)
        self.assertEqual(sandbox_api.caller("arn:aws:iam::123456789012:user/ci"), "arn:aws:iam::123456789012:user/ci")
        # A role of the same name in another account, or partition, is no person.
        for other in ("arn:aws:sts::999999999999:assumed-role/runs-on-v4-test-user-0001/claude.user_01ALICE",
                      "arn:aws-cn:sts::123456789012:assumed-role/runs-on-v4-test-user-0001/claude.user_01ALICE"):
            self.assertEqual(sandbox_api.caller(other), other.rsplit("/", 1)[0], other)
        # A UserRole session the broker did not name for a person is nobody's.
        for session in ("i-0123456789abcdef0", "github.6114", "claude.", "claude.a.b"):
            self.assertEqual(sandbox_api.caller(ALICE_ARN.rsplit("/", 1)[0] + "/" + session), "", session)
        code, body, _ = self.call("GET", "/v1/sandboxes", owner=ALICE_ARN.rsplit("/", 1)[0] + "/i-0123456789abcdef0")
        self.assertEqual((code, body["code"]), (403, "forbidden"))

        code, body, _ = self.call("POST", "/v1/sandboxes", {"fleet": "devbox"}, owner=ALICE_ARN)
        self.assertEqual(code, 202, body)
        self.assertEqual(body["owner"], "claude:user_01ALICE")
        rid = body["id"]
        # Another person, the role-owned caller and even another session of the
        # same role see nothing of it; Alice from any session does.
        for other in (BOB_ARN, USER_ARN):
            code, body, _ = self.call("GET", "/v1/sandboxes", owner=other)
            self.assertEqual([s["id"] for s in body["sandboxes"]], [], other)
            for method in ("GET", "DELETE"):
                code, body, _ = self.call(method, "/v1/sandboxes/" + rid, owner=other)
                self.assertEqual((code, body["code"]), (404, "not_found"), (other, method))
        code, body, _ = self.call("GET", "/v1/sandboxes", owner=ALICE_ARN)
        self.assertEqual([s["id"] for s in body["sandboxes"]], [rid])
        code, body, _ = self.call("DELETE", "/v1/sandboxes/" + rid, owner=ALICE_ARN)
        self.assertEqual(code, 202, body)

    def running(self, rid, owner, iid="i-0abc123"):
        r = {"id": rid, "owner": owner, "created": "2026-12-03T16:40:00.000000Z", "status": "running", "fleet": "devbox",
             "sandbox": "sb-01j9k8m2v9x1z3b5", "instance": {"backend": "ec2", "id": iid}, "log_prefix": "logs/api/AROAISOLATED:%s/" % iid}
        self.ddb.put_doc("R#" + rid, r, shard=sandbox_api.shard(rid))
        return r


    def test_owner_models(self):
        sso_alice = "arn:aws:sts::123456789012:assumed-role/AWSReservedSSO_Developers_0123456789abcdef/alice@example.com"
        sso_bob = "arn:aws:sts::123456789012:assumed-role/AWSReservedSSO_Developers_0123456789abcdef/bob@example.com"
        iam_user = "arn:aws:iam::123456789012:user/ci-bot"
        ci_sess1 = "arn:aws:sts::123456789012:assumed-role/github-ci/run-1"
        ci_sess2 = "arn:aws:sts::123456789012:assumed-role/github-ci/run-2"
        ci_owner = "arn:aws:sts::123456789012:assumed-role/github-ci"
        # Session name starting with AWSReservedSSO_ on an ordinary role is not Identity Center.
        fake_sso_sess = "arn:aws:sts::123456789012:assumed-role/team-role/AWSReservedSSO_fake"

        self.assertEqual(sandbox_api.caller(sso_alice), sso_alice)
        self.assertEqual(sandbox_api.caller(sso_bob), sso_bob)
        self.assertEqual(sandbox_api.caller(iam_user), iam_user)
        self.assertEqual(sandbox_api.caller(ci_sess1), ci_owner)
        self.assertEqual(sandbox_api.caller(ci_sess2), ci_owner)
        self.assertEqual(sandbox_api.caller(fake_sso_sess), "arn:aws:sts::123456789012:assumed-role/team-role")

        # Two IAM Identity Center users sharing one permission set are two distinct owners.
        # Identity Center users hold explicit IAM grants, so they are not gated by people: true.
        code, a_body, _ = self.call("POST", "/v1/sandboxes", {"fleet": "python", "command": "true"}, owner=sso_alice)
        self.assertEqual(code, 202, a_body)
        self.assertEqual(a_body["owner"], sso_alice)
        a_id = a_body["id"]

        code, b_body, _ = self.call("POST", "/v1/sandboxes", {"fleet": "devbox"}, owner=sso_bob)
        self.assertEqual(code, 202, b_body)
        self.assertEqual(b_body["owner"], sso_bob)
        b_id = b_body["id"]

        code, body, _ = self.call("GET", "/v1/sandboxes", owner=sso_alice)
        self.assertEqual([s["id"] for s in body["sandboxes"]], [a_id])
        code, body, _ = self.call("GET", "/v1/sandboxes", owner=sso_bob)
        self.assertEqual([s["id"] for s in body["sandboxes"]], [b_id])
        for method in ("GET", "DELETE", "PATCH"):
            code, body, _ = self.call(method, "/v1/sandboxes/" + a_id, {"ttl": "2h"} if method == "PATCH" else None, owner=sso_bob)
            self.assertEqual((code, body["code"]), (404, "not_found"), (method, body))
            code, body, _ = self.call(method, "/v1/sandboxes/" + b_id, {"ttl": "2h"} if method == "PATCH" else None, owner=sso_alice)
            self.assertEqual((code, body["code"]), (404, "not_found"), (method, body))

        # IAM user owns its own sandboxes alone.
        code, u_body, _ = self.call("POST", "/v1/sandboxes", {"fleet": "devbox"}, owner=iam_user)
        self.assertEqual((code, u_body["owner"]), (202, iam_user))
        u_id = u_body["id"]
        code, body, _ = self.call("GET", "/v1/sandboxes/" + u_id, owner=sso_alice)
        self.assertEqual((code, body["code"]), (404, "not_found"))

        # CI role: two sessions share one team owner.
        code, ci_body, _ = self.call("POST", "/v1/sandboxes", {"fleet": "devbox"}, owner=ci_sess1)
        self.assertEqual((code, ci_body["owner"]), (202, ci_owner))
        ci_id = ci_body["id"]
        code, body, _ = self.call("GET", "/v1/sandboxes", owner=ci_sess2)
        self.assertEqual([s["id"] for s in body["sandboxes"]], [ci_id])
        code, body, _ = self.call("GET", "/v1/sandboxes/" + ci_id, owner=ci_sess2)
        self.assertEqual(code, 200)
        code, body, _ = self.call("DELETE", "/v1/sandboxes/" + ci_id, owner=ci_sess2)
        self.assertEqual(code, 202)

        # Operator sees everyone's sandboxes with all=true and can act on any of them.
        code, body, _ = self.call("GET", "/v1/sandboxes", qs={"all": "true"}, owner=OP_CALLER_ARN)
        self.assertEqual(code, 200)
        self.assertEqual(set(s["id"] for s in body["sandboxes"]), {a_id, b_id, u_id, ci_id})
        for rid in (a_id, b_id, u_id):
            code, _, _ = self.call("GET", "/v1/sandboxes/" + rid, owner=OP_CALLER_ARN)
            self.assertEqual(code, 200, rid)
        # Non-operators (SSO, IAM user, CI role, UserRole) get 403 on all=true.
        for caller_arn in (sso_alice, iam_user, ci_sess1, ALICE_ARN):
            code, body, _ = self.call("GET", "/v1/sandboxes", qs={"all": "true"}, owner=caller_arn)
            self.assertEqual((code, body["code"]), (403, "forbidden"), caller_arn)

    def test_people_start_what_is_open_to_them(self):
        # People (claude: broker sessions) start only what the operator opened
        # to them (people: true), and never take the shared EFS; IAM roles and
        # Identity Center users are not limited.
        sso_alice = "arn:aws:sts::123456789012:assumed-role/AWSReservedSSO_Developers_0123456789abcdef/alice@example.com"
        for req, why in (({"fleet": "python", "command": "true"}, "sandbox.fleets.python.people"),
                         ({"flex": {"family": ["c8g.2xlarge"]}}, "sandbox.flex.people")):
            code, body, _ = self.call("POST", "/v1/sandboxes", req, owner=ALICE_ARN)
            self.assertEqual((code, body["code"]), (400, "not_allowed"), body)
            self.assertIn(why, body["error"])
            code, body, _ = self.call("POST", "/v1/sandboxes", req, owner=USER_ARN)
            self.assertEqual(code, 202, body)
            code, body, _ = self.call("POST", "/v1/sandboxes", req, owner=sso_alice)
            self.assertEqual(code, 202, body)
        ctl = sample_ctl_fleets()
        ctl["flex"]["sandbox"]["people"] = True
        self.ddb.put_doc("CTL#fleets", ctl)
        code, body, _ = self.call("POST", "/v1/sandboxes", {"flex": {"family": ["c8g.2xlarge"]}}, owner=ALICE_ARN)
        self.assertEqual(code, 202, body)
        code, body, _ = self.call("POST", "/v1/sandboxes", {"flex": {"family": ["c8g.2xlarge"], "extras": ["efs"]}}, owner=ALICE_ARN)
        self.assertEqual((code, body["code"]), (400, "not_allowed"), body)
        self.assertIn("EFS", body["error"])

    def test_exec_limits_count_the_decoded_script_and_environment(self):
        rid = "rq-01j9k8m2n4p6q8r1"
        self.running(rid, "claude:user_01ALICE")
        self.ssm.online["i-0abc123"] = "Linux"
        path = "/v1/sandboxes/%s/exec" % rid
        # Go's JSON encoder can use six bytes per literal '&'. A function
        # URL may also wrap this JSON in base64.
        script = "&" * sandbox_api.MAX_SCRIPT
        raw = json.dumps({"script": script}).replace("&", r"\u0026")
        event = make_event("POST", path, body=raw, owner=ALICE_ARN)
        for encoded in (False, True):
            if encoded:
                event.update(body=base64.b64encode(raw.encode()).decode(), isBase64Encoded=True)
            result = sandbox_api.handler(event, self.ctx)
            self.assertEqual(result["statusCode"], 202)

        code, _, _ = self.call("POST", path, {"script": script, "env": {"A": "1"}}, owner=ALICE_ARN)
        self.assertEqual(code, 400)
        for invalid in ({"script": "echo\x00hi"}, {"script": "env", "env": {"A": "a\x00b"}}):
            code, _, _ = self.call("POST", path, invalid, owner=ALICE_ARN)
            self.assertEqual(code, 400)

    def test_output_does_not_wait_for_an_optional_status_check(self):
        rid = "rq-01j9k8m2n4p6q8r1"
        self.running(rid, "claude:user_01ALICE")
        self.ssm.online["i-0abc123"] = "Linux"
        path = "/v1/sandboxes/%s/exec" % rid
        _, started, _ = self.call("POST", path, {"script": "echo hi"}, owner=ALICE_ARN)
        eid = started["id"].split(".")[0]
        self.s3.objects["logs/api/AROAISOLATED:i-0abc123/exec/%s/00000000-1000.log" % eid] = b"hi\n"
        def throttled(**kw):
            raise RuntimeError("throttled")
        self.ssm.get_command_invocation = throttled
        code, body, _ = self.call("GET", path + "/" + started["id"], owner=ALICE_ARN, qs={"check": "true"})
        self.assertEqual(code, 200)
        self.assertEqual([c["data"] for c in body["chunks"]], ["aGkK"])

    def test_exec_through_the_api(self):
        rid = "rq-01j9k8m2n4p6q8r1"
        self.running(rid, "claude:user_01ALICE")
        path = "/v1/sandboxes/%s/exec" % rid
        # Not online in Session Manager yet: 409; someone else's: 404.
        code, body, _ = self.call("POST", path, {"script": "echo hi"}, owner=ALICE_ARN)
        self.assertEqual((code, body["code"]), (409, "not_reachable"))
        self.ssm.online["i-0abc123"] = "Linux"
        for other in (BOB_ARN, USER_ARN):
            code, body, _ = self.call("POST", path, {"script": "echo hi"}, owner=other)
            self.assertEqual((code, body["code"]), (404, "not_found"), other)
        for bad in ({}, {"script": ""}, {"script": "x", "copy": ["get", "https://u", "/p"]}, {"script": "x", "timeout": 0},
                    {"script": "x", "user": "root"}, {"copy": ["get", "http://u", "/p"]}, {"copy": ["rm", "/p", "https://u"]}, "[]"):
            code, body, _ = self.call("POST", path, bad, owner=ALICE_ARN)
            self.assertEqual((code, body["code"]), (400, "invalid_request"), bad)
        self.assertEqual(self.ssm.sent, [])

        code, body, _ = self.call("POST", path, {"script": "echo 'hi'", "timeout": 30}, owner=ALICE_ARN)
        self.assertEqual(code, 202, body)
        eid, cid = body["id"].split(".")
        sent = self.ssm.sent[-1]
        self.assertEqual((sent["DocumentName"], sent["InstanceIds"], sent["Parameters"]["executionTimeout"]),
                         ("AWS-RunShellScript", ["i-0abc123"], ["90"]))
        line = sent["Parameters"]["commands"][0]
        self.assertEqual(line, "/usr/local/bin/runs-on-sandboxd exec %s" % eid)
        self.assertEqual(json.loads(self.s3.objects["sb/AROAISOLATED:i-0abc123/exec/%s" % eid]), {"script": "echo 'hi'", "env": {}})
        self.assertEqual(cid, "0b0e2b4c-1d2f-4a5b-8c9d-0e1f2a3b4c5d")

        # Its output, in order, then its exit code once every chunk is out.
        base = "logs/api/AROAISOLATED:i-0abc123/exec/%s/" % eid
        self.s3.objects[base + "00000000-1000.log"] = b"hi\n"
        code, body, _ = self.call("GET", path + "/" + body["id"], owner=ALICE_ARN)
        self.assertEqual((code, [c["data"] for c in body["chunks"]], body["exit_code"]), (200, ["aGkK"], None), body)
        after = body["next"]
        self.s3.objects[base + "00000001-3000.log"] = b"bye\n"
        self.s3.objects[base + "exit"] = b"3"
        code, body, _ = self.call("GET", path + "/%s.%s" % (eid, cid), owner=ALICE_ARN, qs={"after": after})
        self.assertEqual(([c["data"] for c in body["chunks"]], body["exit_code"], body["more"]), (["YnllCg=="], 3, False), body)
        # Another person can't read it, even knowing its id.
        code, body, _ = self.call("GET", path + "/%s.%s" % (eid, cid), owner=BOB_ARN)
        self.assertEqual(code, 404)

        # Run Command ended without sandboxd's exit code: said when asked.
        code, body, _ = self.call("POST", path, {"script": "true"}, owner=ALICE_ARN)
        handle = body["id"]
        self.ssm.invocations[(cid, "i-0abc123")] = {"Status": "Failed", "ResponseCode": 127, "StandardErrorContent": "runs-on-sandboxd: not found"}
        code, body, _ = self.call("GET", path + "/" + handle, owner=ALICE_ARN)
        self.assertEqual((body["exit_code"], body["error"]), (None, None))
        code, body, _ = self.call("GET", path + "/" + handle, owner=ALICE_ARN, qs={"check": "true"})
        self.assertIn("Failed (code 127)", body["error"])

        # The command wrote its exit code after the listing, before Run Command's
        # status: no error, and the next read has the code.
        real = self.ssm.get_command_invocation
        def late_exit(CommandId, InstanceId):
            self.s3.objects["logs/api/AROAISOLATED:i-0abc123/exec/%s/exit" % handle.split(".")[0]] = b"0"
            return real(CommandId, InstanceId)
        self.ssm.get_command_invocation = late_exit
        code, body, _ = self.call("POST", path, {"script": "true"}, owner=ALICE_ARN)
        handle = body["id"]
        self.ssm.invocations[(cid, "i-0abc123")] = {"Status": "Success", "ResponseCode": 0}
        code, body, _ = self.call("GET", path + "/" + handle, owner=ALICE_ARN, qs={"check": "true"})
        self.assertEqual((body["exit_code"], body["error"]), (None, None), body)
        code, body, _ = self.call("GET", path + "/" + handle, owner=ALICE_ARN)
        self.assertEqual((body["exit_code"], body["error"]), (0, None), body)
        self.ssm.get_command_invocation = real

        # Variables travel separately from the script and stay out of Run Command parameters.
        code, body, _ = self.call("POST", path, {"script": "env", "env": {"A": "it's", "B": "x"}}, owner=ALICE_ARN)
        self.assertEqual(code, 202, body)
        eid2 = body["id"].split(".")[0]
        line = self.ssm.sent[-1]["Parameters"]["commands"][0]
        self.assertEqual(line, "/usr/local/bin/runs-on-sandboxd exec %s" % eid2)
        self.assertEqual(json.loads(self.s3.objects["sb/AROAISOLATED:i-0abc123/exec/%s" % eid2]),
                         {"script": "env", "env": {"A": "it's", "B": "x"}})
        for bad in ({"script": "x", "env": {"1A": "x"}}, {"script": "x", "env": {"A": 1}}, {"script": "x", "env": []},
                    {"copy": ["get", "https://u", "/p"], "env": {"A": "x"}}):
            code, body, _ = self.call("POST", path, bad, owner=ALICE_ARN)
            self.assertEqual((code, body["code"]), (400, "invalid_request"), bad)

        # A copy on Windows: runs-on-sandboxd quoted for PowerShell, stored in S3 so presigned URLs stay out of SSM.
        self.ssm.online["i-0abc123"] = "Windows"
        code, body, _ = self.call("POST", path, {"copy": ["get", "https://b/k?x='1'", "C:\\a b"]}, owner=ALICE_ARN)
        self.assertEqual(code, 202, body)
        eid3 = body["id"].split(".")[0]
        sent = self.ssm.sent[-1]
        self.assertEqual(sent["DocumentName"], "AWS-RunPowerShellScript")
        self.assertEqual(sent["Parameters"]["commands"][0],
                         "& 'C:\\runs-on\\runs-on-sandboxd.exe' 'exec' '%s'; exit $LASTEXITCODE" % eid3)
        self.assertEqual(json.loads(self.s3.objects["sb/AROAISOLATED:i-0abc123/exec/%s" % eid3])["script"],
                         "& 'C:\\runs-on\\runs-on-sandboxd.exe' 'get' 'https://b/k?x=''1''' 'C:\\a b'; exit $LASTEXITCODE")
        code, body, _ = self.call("POST", path, {"script": "dir", "env": {"A": "it's"}}, owner=ALICE_ARN)
        eid4 = body["id"].split(".")[0]
        line = self.ssm.sent[-1]["Parameters"]["commands"][0]
        self.assertEqual(line, "& 'C:\\runs-on\\runs-on-sandboxd.exe' 'exec' '%s'; exit $LASTEXITCODE" % eid4)
        self.assertEqual(json.loads(self.s3.objects["sb/AROAISOLATED:i-0abc123/exec/%s" % eid4]),
                         {"script": "dir", "env": {"A": "it's"}})

        # Missing log_prefix: refused with 409 not_reachable (cannot derive sb/<role>:<instance>/exec/<id>).
        no_prefix = dict(self.running(rid, "claude:user_01ALICE"))
        no_prefix.pop("log_prefix")
        self.ddb.put_doc("R#" + rid, no_prefix, shard=sandbox_api.shard(rid))
        code, body, _ = self.call("POST", path, {"script": "true"}, owner=ALICE_ARN)
        self.assertEqual((code, body["code"]), (409, "not_reachable"))

        # Ended, a MicroVM, or a BYOC host guest: nothing to reach.
        self.ddb.put_doc("R#" + rid, {**self.running(rid, "claude:user_01ALICE"), "status": "succeeded"})
        code, body, _ = self.call("GET", path + "/0000000000000000." + cid, owner=ALICE_ARN)
        self.assertEqual((body["exit_code"], body["error"]), (None, "the sandbox is succeeded: the command left no exit code"), body)
        code, body, _ = self.call("POST", path, {"script": "true"}, owner=ALICE_ARN)
        self.assertEqual((code, body["code"]), (409, "not_reachable"))
        for unreach_id in ("microvm-xyz", "host-40bc252374679570.0001a2b3"):
            self.running(rid, "claude:user_01ALICE", iid=unreach_id)
            code, body, _ = self.call("POST", path, {"script": "true"}, owner=ALICE_ARN)
            self.assertEqual((code, body["code"]), (409, "not_reachable"), unreach_id)
            code, body, _ = self.call("POST", "/v1/sandboxes/%s/sessions" % rid, {"kind": "shell"}, owner=ALICE_ARN)
            self.assertEqual((code, body["code"]), (409, "not_reachable"), unreach_id)

    def test_output_rejects_oversized_or_invalid_pages(self):
        rid = "rq-01j9k8m2n4p6q8r1"
        self.running(rid, USER_OWNER)
        path = "/v1/sandboxes/%s/output" % rid
        base = "logs/api/AROAISOLATED:i-0abc123/output/"
        self.s3.objects[base + "0000.log"] = b"x" * (sandbox_api.MAX_CHUNK_BYTES + 1)
        code, body, _ = self.call("GET", path)
        self.assertEqual((code, body.get("code")), (502, "unavailable"))

        # A writer can replace a chunk between LIST and GET.
        self.s3.list_objects_v2 = lambda **kw: {"Contents": [{"Key": base + "0000.log", "Size": 1}]}
        code, body, _ = self.call("GET", path)
        self.assertEqual((code, body.get("code")), (502, "unavailable"))

        # With no usable cursor the next poll would read this page forever.
        self.s3.list_objects_v2 = lambda **kw: {"Contents": [{"Key": base + "bad", "Size": 1}], "IsTruncated": True}
        code, body, _ = self.call("GET", path)
        self.assertEqual((code, body.get("code")), (502, "unavailable"))

    def test_exec_bounds_exit_marker(self):
        rid = "rq-01j9k8m2n4p6q8r1"
        self.running(rid, USER_OWNER)
        self.ssm.online["i-0abc123"] = "Linux"
        path = "/v1/sandboxes/%s/exec" % rid
        _, started, _ = self.call("POST", path, {"script": "true"})
        eid = started["id"].split(".")[0]
        self.s3.objects["logs/api/AROAISOLATED:i-0abc123/exec/%s/exit" % eid] = b"0" * 100
        code, body, _ = self.call("GET", path + "/" + started["id"])
        self.assertEqual((code, body.get("code")), (502, "unavailable"))

    def test_output_and_sessions_through_the_api(self):
        rid = "rq-01j9k8m2n4p6q8r1"
        self.running(rid, USER_OWNER)
        self.ssm.online["i-0abc123"] = "Linux"
        out = "logs/api/AROAISOLATED:i-0abc123/output/"
        self.s3.objects[out + "00000000-1000.log"] = b"a"
        self.s3.objects[out + "00000001-2000.log"] = b"b"
        code, body, _ = self.call("GET", "/v1/sandboxes/%s/output" % rid)
        self.assertEqual([c["key"] for c in body["chunks"]], [out + "00000000-1000.log", out + "00000001-2000.log"])
        self.assertNotIn("exit_code", body)
        # A key of another sandbox (the request moved): from the first chunk.
        code, body, _ = self.call("GET", "/v1/sandboxes/%s/output" % rid, qs={"after": "logs/api/AROAISOLATED:i-0old/output/00000009-1.log"})
        self.assertEqual(len(body["chunks"]), 2)
        code, body, _ = self.call("GET", "/v1/sandboxes/%s/output" % rid, owner=OTHER_ARN)
        self.assertEqual(code, 404)
        # The operator reaches every sandbox.
        code, body, _ = self.call("GET", "/v1/sandboxes/%s/output" % rid, owner=OP_CALLER_ARN)
        self.assertEqual(code, 200)

        path = "/v1/sandboxes/%s/sessions" % rid
        for bad in ({"kind": "forward"}, {"kind": "forward", "port": 70000}, {"kind": "shell", "port": 22}, {"kind": "tunnel"}):
            code, body, _ = self.call("POST", path, bad)
            self.assertEqual((code, body["code"]), (400, "invalid_request"), bad)
        code, body, _ = self.call("POST", path, {"kind": "shell"})
        self.assertEqual((code, body["session_id"], body["token_value"]), (201, "fn-0abc", "tok"), body)
        self.assertEqual(self.ssm.started[-1]["Parameters"], {"command": ["sudo -i"]})
        code, body, _ = self.call("POST", path, {"kind": "forward", "port": 8080, "local_port": 9090})
        self.assertEqual((self.ssm.started[-1]["DocumentName"], self.ssm.started[-1]["Parameters"]),
                         ("AWS-StartPortForwardingSession", {"portNumber": ["8080"], "localPortNumber": ["9090"]}))
        code, body, _ = self.call("POST", path, {"kind": "shell"}, owner=OTHER_ARN)
        self.assertEqual(code, 404)
        # Ending a session: only one of this sandbox's.
        self.ssm.sessions = [{"SessionId": "fn-0abc", "Target": "i-0abc123"}, {"SessionId": "fn-0def", "Target": "i-0other"}]
        code, body, _ = self.call("DELETE", path + "/fn-0def")
        self.assertEqual(code, 404)
        code, body, _ = self.call("DELETE", path + "/fn-0abc", owner=OTHER_ARN)
        self.assertEqual(code, 404)
        code, body, _ = self.call("DELETE", path + "/fn-0abc")
        self.assertEqual((code, self.ssm.terminated), (200, ["fn-0abc"]))
        code, body, _ = self.call("GET", "/v1/sandboxes/%s/nothing" % rid)
        self.assertEqual(code, 404)

    def test_fleets_endpoints_and_rbac(self):
        # Default (sandbox) for regular user
        code, body, _ = self.call("GET", "/v1/fleets")
        self.assertEqual(code, 200)
        self.assertEqual([f["name"] for f in body["fleets"]], ["python", "devbox", "mac-broken"])
        self.assertEqual(body["flex"]["max_concurrency"], 20)
        self.assertNotIn("id", body["fleets"][0])

        # ?product=all|github|claude_code forbidden for regular user
        for prod in ("all", "github", "claude_code"):
            code, body, _ = self.call("GET", "/v1/fleets", qs={"product": prod})
            self.assertEqual((code, body["code"]), (403, "forbidden"))

        # Operator sees all products
        code, body, _ = self.call("GET", "/v1/fleets", owner=OP_CALLER_ARN, qs={"product": "all"})
        self.assertEqual(code, 200)
        self.assertEqual(len(body["fleets"]), 5)
        self.assertIn("github", body["flex"])
        self.assertIn("sandbox", body["flex"])

        # Operator single product
        code, body, _ = self.call("GET", "/v1/fleets", owner=OP_CALLER_ARN, qs={"product": "claude_code"})
        self.assertEqual(code, 200)
        self.assertEqual([f["name"] for f in body["fleets"]], ["backend"])
        self.assertIsNone(body["flex"])

        # Single fleet GET
        code, body, _ = self.call("GET", "/v1/fleets/python")
        self.assertEqual(code, 200)
        self.assertEqual(body["backend"], "lambda")
        self.assertEqual(body["max_ttl"], "15m")

        # Single fleet 404
        code, body, _ = self.call("GET", "/v1/fleets/missing")
        self.assertEqual((code, body["code"]), (404, "not_found"))

        # Single fleet non-sandbox requires operator
        code, body, _ = self.call("GET", "/v1/fleets/ci-small", qs={"product": "github"})
        self.assertEqual((code, body["code"]), (403, "forbidden"))
        code, body, _ = self.call("GET", "/v1/fleets/ci-small", owner=OP_CALLER_ARN, qs={"product": "github"})
        self.assertEqual(code, 200)
        self.assertEqual(body["target"], "acme")

        # Resolver fleets query
        res_out = self.resolve("", {"fleets": True})
        self.assertEqual(len(res_out["fleets"]), 5)
        self.assertIn("sandbox", res_out["flex"])

    def test_images_string_sizes_and_rbac(self):
        src = "microvm/sources/python/" + ("a" * 64) + ".zip"
        # Non-operator forbidden
        code, body, _ = self.call("POST", "/v1/images", {"name": "python", "source": src, "sizes": ["512mb", "2gb"]})
        self.assertEqual((code, body["code"]), (403, "forbidden"))

        # Legacy integer sizes rejected
        code, body, _ = self.call("POST", "/v1/images", {"name": "python", "source": src, "sizes": [512, 2048]}, owner=OP_CALLER_ARN)
        self.assertEqual((code, body["code"]), (400, "invalid_request"))

        # Valid string sizes accepted, persisted as MiB, returned as string sizes
        code, body, _ = self.call("POST", "/v1/images", {
            "name": "python", "source": src, "sizes": ["2gb", "512mb"], "force": True,
        }, owner=OP_CALLER_ARN)
        self.assertEqual(code, 202)
        self.assertEqual(body["sizes"], ["512mb", "2gb"])
        self.assertEqual(body["status"], "queued")
        stored = json.loads(self.ddb.items["I#python"]["doc"]["S"])
        self.assertEqual(stored["sizes"], [512, 2048])
        self.assertEqual(stored["rebuild"], body["rebuild"])
        self.assertEqual(self.sqs.messages[-1], {"op": "image", "id": "python"})

        # Simulate runs-ond writing IS#python and IS#_builtin with MiB keys
        future_ts = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=5)).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
        state = {
            "name": "python", "source": src, "status": "ready", "updated": future_ts,
            "sizes": {"512": {"state": "ready"}, "2048": {"state": "ready"}},
        }
        self.ddb.put_doc("IS#python", state)
        self.assertEqual(self.call("GET", "/v1/images/python")[1]["status"], "queued")
        self.ddb.put_doc("IS#python", {**state, "rebuild": stored["rebuild"]})
        self.ddb.put_doc("IS#_builtin", {
            "name": "", "source": "", "status": "ready", "updated": future_ts,
            "sizes": {"2048": {"state": "ready"}},
        })
        code, body, _ = self.call("GET", "/v1/images")
        self.assertEqual(code, 200)
        self.assertEqual([im["name"] for im in body["images"]], ["built-in", "python"])
        self.assertEqual(body["images"][0]["sizes"], ["2gb"])
        self.assertEqual(list(body["images"][0]["state"]["sizes"].keys()), ["2gb"])
        self.assertEqual(body["images"][1]["status"], "ready")
        self.assertEqual(sorted(body["images"][1]["state"]["sizes"].keys()), ["2gb", "512mb"])

        # Cannot delete built-in
        code, body, _ = self.call("DELETE", "/v1/images/built-in", owner=OP_CALLER_ARN)
        self.assertEqual((code, body["code"]), (400, "invalid_request"))

    def test_workload_callers_refused(self):
        # Every base workload role id of this stack is refused with 403.
        for role_id in (
            "AROAINSTANCE",
            "AROAISOLATED",
            "AROAMICROVM",
            "AROAISOLATEDMV",
            "AROAHOSTGUEST",
            "AROAISOLATEDHG",
            "AROAAGENT",
            "AROAAGENTHG",
            "AROAHOST",
            "AROAMVBUILD",
        ):
            ev = make_event("GET", "/v1/sandboxes", owner=USER_ARN, user_id=role_id + ":i-0123456789abcdef0")
            res = sandbox_api.handler(ev, None)
            self.assertEqual(res["statusCode"], 403, role_id)
            self.assertEqual(json.loads(res["body"])["code"], "forbidden", role_id)

        # Controller-created derived roles (<stack>.<region>.<kind>.<name>) are refused with 403.
        for kind in ("ci", "sbx", "agent", "cimv", "sbxmv", "cihg", "sbxhg", "aghg"):
            derived = f"arn:aws:sts::123456789012:assumed-role/{sandbox_api.STACK}.{sandbox_api.REGION}.{kind}.deploy/i-0123456789abcdef0"
            ev = make_event("GET", "/v1/sandboxes", owner=derived, user_id="AROADERIVED:i-0123456789abcdef0")
            res = sandbox_api.handler(ev, None)
            self.assertEqual(res["statusCode"], 403, derived)
            self.assertEqual(json.loads(res["body"])["code"], "forbidden", derived)

        # Operator and normal callers with non-workload role ids are allowed.
        for caller, uid in ((USER_ARN, "AROADEV:sess-1"), (OP_CALLER_ARN, "AROAOPERATOR:roc")):
            ev = make_event("GET", "/v1/sandboxes", owner=caller, user_id=uid)
            res = sandbox_api.handler(ev, None)
            self.assertEqual(res["statusCode"], 200, caller)

    def _install_fake_clock(self, start=1000.0, on_sleep=None):
        state = {"now": start, "sleeps": []}
        def fake_monotonic():
            return state["now"]
        def fake_sleep(dt):
            state["sleeps"].append(dt)
            state["now"] += dt
            if on_sleep is not None:
                on_sleep(len(state["sleeps"]))
        sandbox_api.monotonic = fake_monotonic
        sandbox_api.sleep = fake_sleep
        return state

    def test_etag_headers_and_stability(self):
        # POST 202 returns a strong ETag matching canonical JSON SHA-256[:16].
        code, body, headers = self.call("POST", "/v1/sandboxes", {"fleet": "devbox"})
        self.assertEqual(code, 202)
        want = '"' + hashlib.sha256(json.dumps(body, sort_keys=True, separators=(",", ":")).encode()).hexdigest()[:16] + '"'
        self.assertEqual(headers.get("etag"), want)

        rid = body["id"]
        # GET 200 returns the exact same ETag for the unchanged view.
        code, get_body, get_headers = self.call("GET", "/v1/sandboxes/" + rid)
        self.assertEqual(code, 200)
        self.assertEqual(get_body, body)
        self.assertEqual(get_headers.get("etag"), want)

        # PATCH 202 and DELETE 202 also carry etag.
        code, _, patch_headers = self.call("PATCH", "/v1/sandboxes/" + rid, {"ttl": "2h"})
        self.assertEqual(code, 202)
        self.assertEqual(patch_headers.get("etag"), want)

        code, _, del_headers = self.call("DELETE", "/v1/sandboxes/" + rid)
        self.assertEqual(code, 202)
        self.assertEqual(del_headers.get("etag"), want)

        # DELETE 200 on an already-ended sandbox carries etag too.
        doc = json.loads(self.ddb.items["R#" + rid]["doc"]["S"])
        doc["status"] = "succeeded"
        self.ddb.put_doc("R#" + rid, doc)
        code, end_body, end_headers = self.call("DELETE", "/v1/sandboxes/" + rid)
        self.assertEqual(code, 200)
        self.assertEqual(end_headers.get("etag"), sandbox_api.etag(end_body))
        self.assertNotEqual(end_headers.get("etag"), want)

    def test_long_poll_wait_validation(self):
        rid = "rq-01j9k8m2n4p6q8ra"
        self.ddb.put_doc("R#" + rid, {
            "id": rid, "owner": USER_OWNER, "status": "queued",
            "created": "2026-12-03T16:40:00Z", "updated": "2026-12-03T16:40:00Z",
        })
        for bad in ("", "-1", "21", "100", "1.5", "abc", "+5", " 5", "9" * 5000):
            code, body, _ = self.call("GET", "/v1/sandboxes/" + rid, qs={"wait": bad})
            self.assertEqual(code, 400, repr(bad))
            self.assertEqual(body["code"], "invalid_request", repr(bad))
            self.assertIn("20", body["error"])

    def test_long_poll_conditional_and_timeout(self):
        rid = "rq-01j9k8m2n4p6q8rb"
        self.ddb.put_doc("R#" + rid, {
            "id": rid, "owner": USER_OWNER, "status": "queued",
            "created": "2026-12-03T16:40:00Z", "updated": "2026-12-03T16:40:00Z",
        })
        clock = self._install_fake_clock()

        # Without If-None-Match (and with no headers key at all), wait=20 answers 200 at once.
        self.ddb.get_calls.clear()
        res = sandbox_api.handler(make_event("GET", "/v1/sandboxes/" + rid, qs={"wait": "20"}), None)
        self.assertEqual(res["statusCode"], 200)
        self.assertEqual(clock["sleeps"], [])
        self.assertEqual(self.ddb.get_calls, ["R#" + rid])
        tag = res["headers"]["etag"]

        # Non-matching ETag, wildcard, or list -> 200 at once with no sleep.
        for inm in ('"0000000000000000"', "*", f'{tag}, "other"'):
            clock["sleeps"].clear()
            self.ddb.get_calls.clear()
            code, body, headers = self.call("GET", "/v1/sandboxes/" + rid, qs={"wait": "20"}, headers={"if-none-match": inm})
            self.assertEqual(code, 200, inm)
            self.assertEqual(headers["etag"], tag)
            self.assertEqual(body["id"], rid)
            self.assertEqual(clock["sleeps"], [])

        # Matching ETag with absent wait or wait=0 -> 304 at once, empty body.
        for qs in (None, {"wait": "0"}):
            clock["sleeps"].clear()
            self.ddb.get_calls.clear()
            res = sandbox_api.handler(make_event("GET", "/v1/sandboxes/" + rid, qs=qs, headers={"if-none-match": tag}), self.ctx)
            self.assertEqual(res["statusCode"], 304)
            self.assertEqual(res["body"], "")
            self.assertEqual(res["headers"].get("etag"), tag)
            self.assertEqual(clock["sleeps"], [])
            self.assertEqual(self.ddb.get_calls, ["R#" + rid])

        # Matching ETag with wait=3 and no changes -> 304 after 3 sleeps and 4 reads.
        clock["sleeps"].clear()
        self.ddb.get_calls.clear()
        res = sandbox_api.handler(make_event("GET", "/v1/sandboxes/" + rid, qs={"wait": "3"}, headers={"if-none-match": tag}), None)
        self.assertEqual(res["statusCode"], 304)
        self.assertEqual(res["body"], "")
        self.assertEqual(res["headers"].get("etag"), tag)
        self.assertEqual(clock["sleeps"], [1.0, 1.0, 1.0])
        self.assertEqual(self.ddb.get_calls, ["R#" + rid] * 4)

    def test_long_poll_early_change_and_deletion(self):
        rid = "rq-01j9k8m2n4p6q8rc"
        base = {
            "id": rid, "owner": USER_OWNER, "status": "queued",
            "created": "2026-12-03T16:40:00Z", "updated": "2026-12-03T16:40:00Z",
        }
        self.ddb.put_doc("R#" + rid, base)
        _, _, hdr = self.call("GET", "/v1/sandboxes/" + rid)
        tag = hdr["etag"]

        def mutate_on_second_sleep(n):
            if n == 2:
                self.ddb.put_doc("R#" + rid, {**base, "status": "starting", "updated": "2026-12-03T16:40:02Z"})

        clock = self._install_fake_clock(on_sleep=mutate_on_second_sleep)
        self.ddb.get_calls.clear()
        code, body, headers = self.call("GET", "/v1/sandboxes/" + rid, qs={"wait": "20"}, headers={"if-none-match": tag})
        self.assertEqual(code, 200)
        self.assertEqual(body["status"], "starting")
        self.assertNotEqual(headers["etag"], tag)
        self.assertEqual(clock["sleeps"], [1.0, 1.0])
        self.assertEqual(self.ddb.get_calls, ["R#" + rid] * 3)

        # If the row disappears during the wait, return 404.
        tag2 = headers["etag"]
        def delete_on_first_sleep(n):
            if n == 1:
                self.ddb.items.pop("R#" + rid, None)

        clock = self._install_fake_clock(on_sleep=delete_on_first_sleep)
        code, body, _ = self.call("GET", "/v1/sandboxes/" + rid, qs={"wait": "20"}, headers={"if-none-match": tag2})
        self.assertEqual(code, 404)
        self.assertEqual(body["code"], "not_found")
        self.assertEqual(clock["sleeps"], [1.0])

    def test_long_poll_final_status_returns_304_immediately(self):
        clock = self._install_fake_clock()
        for idx, status in enumerate(("succeeded", "failed", "deleted", "expired", "error")):
            rid = f"rq-01j9k8m2n4p6q8d{idx}"
            self.ddb.put_doc("R#" + rid, {
                "id": rid, "owner": USER_OWNER, "status": status,
                "created": "2026-12-03T16:40:00Z", "updated": "2026-12-03T16:41:00Z",
            })
            _, _, hdr = self.call("GET", "/v1/sandboxes/" + rid)
            tag = hdr["etag"]
            clock["sleeps"].clear()
            self.ddb.get_calls.clear()
            res = sandbox_api.handler(make_event("GET", "/v1/sandboxes/" + rid, qs={"wait": "20"}, headers={"if-none-match": tag}), None)
            self.assertEqual(res["statusCode"], 304, status)
            self.assertEqual(res["body"], "", status)
            self.assertEqual(res["headers"].get("etag"), tag, status)
            self.assertEqual(clock["sleeps"], [], status)
            self.assertEqual(self.ddb.get_calls, ["R#" + rid], status)

    def test_long_poll_remaining_time_bound(self):
        rid = "rq-01j9k8m2n4p6q8re"
        self.ddb.put_doc("R#" + rid, {
            "id": rid, "owner": USER_OWNER, "status": "running",
            "created": "2026-12-03T16:40:00Z", "updated": "2026-12-03T16:40:00Z",
        })
        _, _, hdr = self.call("GET", "/v1/sandboxes/" + rid)
        tag = hdr["etag"]

        # 6.5 s remaining in Lambda -> reserve 3 s -> sleeps 3.5 s total (1, 1, 1, 0.5).
        clock = self._install_fake_clock(start=100.0)
        lambda_end = 106.5
        ctx = types.SimpleNamespace(get_remaining_time_in_millis=lambda: int((lambda_end - clock["now"]) * 1000))
        self.ddb.get_calls.clear()
        res = sandbox_api.handler(make_event("GET", "/v1/sandboxes/" + rid, qs={"wait": "20"}, headers={"if-none-match": tag}), ctx)
        self.assertEqual(res["statusCode"], 304)
        self.assertEqual(clock["sleeps"], [1.0, 1.0, 1.0, 0.5])
        # No read after the last sleep: the reserve is reached.
        self.assertEqual(self.ddb.get_calls, ["R#" + rid] * 4)

        # Under 3 s remaining -> returns 304 immediately without sleeping.
        clock = self._install_fake_clock(start=200.0)
        low_ctx = types.SimpleNamespace(get_remaining_time_in_millis=lambda: 2500)
        self.ddb.get_calls.clear()
        res = sandbox_api.handler(make_event("GET", "/v1/sandboxes/" + rid, qs={"wait": "20"}, headers={"if-none-match": tag}), low_ctx)
        self.assertEqual(res["statusCode"], 304)
        self.assertEqual(clock["sleeps"], [])
        self.assertEqual(self.ddb.get_calls, ["R#" + rid])


if __name__ == "__main__":
    unittest.main()
