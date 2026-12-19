import json
import os
import sys
import time
import types
import unittest
from pathlib import Path

if "boto3" not in sys.modules:
    fake_boto3 = types.ModuleType("boto3")
    fake_boto3.client = lambda *_args, **_kwargs: None
    sys.modules["boto3"] = fake_boto3

os.environ.update({"TABLE": "t", "STACK": "runs-on-v4-test", "AWS_REGION": "eu-west-1", "COST_TAG": "stack"})
sys.path.insert(0, str(Path(__file__).resolve().parent))
import board  # noqa: E402

NOW = 1_797_854_400.0  # 2026-12-21T12:00:00Z


class Conflict(Exception):
    response = {"Error": {"Code": "ConditionalCheckFailedException"}}


class FakeDDB:
    def __init__(self, rows=None):
        self.rows, self.puts = {k: json.dumps(v) for k, v in (rows or {}).items()}, []

    def get_item(self, TableName, Key, ConsistentRead=False):
        raw = self.rows.get(Key["pk"]["S"])
        return {"Item": {"doc": {"S": raw}}} if raw is not None else {}

    def put_item(self, TableName, Item, ConditionExpression=None, ExpressionAttributeNames=None, ExpressionAttributeValues=None):
        cur = self.rows.get(Item["pk"]["S"])
        if ConditionExpression == "attribute_not_exists(pk)" and cur is not None:
            raise Conflict()
        if ConditionExpression == "#d = :old" and cur != ExpressionAttributeValues[":old"]["S"]:
            raise Conflict()
        self.puts.append(Item)
        self.rows[Item["pk"]["S"]] = Item["doc"]["S"]


class FakeCE:
    def __init__(self, days=None, error=None):
        self.days, self.error, self.calls = days, error, []

    def get_cost_and_usage(self, **kw):
        self.calls.append(kw)
        if self.error:
            raise self.error
        return {"ResultsByTime": [{"TimePeriod": {"Start": d}, "Total": {"BlendedCost": {"Amount": str(a)}}, "Estimated": True}
                                  for d, a in self.days]}


class Refused(Exception):
    response = {"Error": {"Code": "AccessDeniedException", "Message": "not enabled"}}


CTX = types.SimpleNamespace(invoked_function_arn="arn:aws:lambda:eu-west-1:123456789012:function:runs-on-v4-test-board")


def widget(view, **kw):
    return {"widgetContext": {"params": {"view": view}, "timezone": {"offsetISO": "+01:00"}, "width": 800, "height": 300, **kw}}


class BoardTests(unittest.TestCase):
    def setUp(self):
        self.orig = board.ddb, board.ce, board.COST_TAG, time.time
        time.time = lambda: NOW

    def tearDown(self):
        board.ddb, board.ce, board.COST_TAG, time.time = self.orig

    def test_describe(self):
        self.assertIn("view:", board.handler({"describe": True}, None))

    def test_running(self):
        board.ddb = FakeDDB({"CTL#running": {
            "at": "2026-12-21T11:59:45.123456789Z", "machines": 5, "vcpus": 20, "busy": 3, "more": 2,
            "runs": [
                {"kind": "github-webhook", "repo": "acme/app", "workflow": "CI <main>", "branch": "feat/x", "url": "https://github.com/acme/app/actions/runs/9",
                 "machines": 2, "vcpus": 18, "started": "2026-12-21T11:30:00Z"},
                {"kind": "sandbox", "url": "runs-on://eu-west-1/runs-on-v4-test/rq-1", "machines": 1, "vcpus": 2, "started": "2026-12-21T11:58:00Z"},
                {"kind": "claude-code", "url": "javascript:alert(1)", "machines": 1, "vcpus": 0},
            ]}})
        out = board.handler(widget("running"), None)
        self.assertIn("<b>5</b> machines, <b>20</b> EC2 vCPUs, <b>3</b> running work", out)
        self.assertIn('<a href="https://github.com/acme/app/actions/runs/9" target="_blank" rel="noopener">acme/app</a>', out)
        self.assertIn("CI &lt;main&gt;", out)  # escaped
        self.assertIn("<td>12:30</td><td class=n>30m</td>", out)  # the dashboard's time zone
        self.assertIn("runs-on://eu-west-1/runs-on-v4-test/rq-1</td><td></td><td></td><td>API sandbox", out)
        self.assertNotIn('href="javascript', out)  # https links only
        self.assertIn("And 2 more runs", out)
        self.assertNotIn("has not written", out)

    def test_running_stale_and_empty(self):
        board.ddb = FakeDDB({"CTL#running": {"at": "2026-12-21T11:50:00Z", "machines": 1, "vcpus": 2, "busy": 0, "runs": []}})
        out = board.handler(widget("running"), None)
        self.assertIn("as of 10m ago", out)
        self.assertIn("No work running", out)
        # An idle row is written too: an old one means no controller writes it.
        board.ddb = FakeDDB({"CTL#running": {"at": "2026-12-21T08:00:00Z", "machines": 0, "vcpus": 0, "busy": 0, "runs": []}})
        self.assertIn("as of 4h00m ago", board.handler(widget("running"), None))
        board.ddb = FakeDDB({"CTL#running": {"at": "2026-12-21T11:59:50Z"}})  # fields it does not know are optional
        self.assertIn("<b>0</b> machines", board.handler(widget("running"), None))
        board.ddb = FakeDDB()
        self.assertIn("No word from the controller yet", board.handler(widget("running"), None))

    def test_spend_reads_cost_explorer_once(self):
        board.ddb = FakeDDB()
        board.ce = FakeCE([("2026-12-%02d" % d, d / 10) for d in range(1, 22)])
        out = board.handler(widget("spend"), CTX)
        call = board.ce.calls[0]
        self.assertEqual(call["TimePeriod"], {"Start": "2026-11-21", "End": "2026-12-22"})
        self.assertEqual(call["Filter"]["And"][0], {"Tags": {"Key": "stack", "Values": ["runs-on-v4-test"]}})
        self.assertEqual(call["Filter"]["And"][1], {"Dimensions": {"Key": "REGION", "Values": ["eu-west-1"]}})
        self.assertEqual(call["Filter"]["And"][2], {"Dimensions": {"Key": "LINKED_ACCOUNT", "Values": ["123456789012"]}})
        self.assertIn("Last 30 days: <b>$21.00</b>. Yesterday: <b>$2.00</b>. Today so far: <b>$2.10</b>", out)
        self.assertIn("<svg", out)
        self.assertIn("2026-12-21: $2.10 so far", out)
        self.assertEqual(board.ddb.puts[0]["ttl"]["N"], str(int(NOW) + 2 * 86400))
        # Kept: a second look, hours later, asks Cost Explorer nothing.
        time.time = lambda: NOW + 5 * 3600
        board.handler(widget("spend"), CTX)
        self.assertEqual(len(board.ce.calls), 1)
        time.time = lambda: NOW + 7 * 3600
        board.handler(widget("spend"), CTX)
        self.assertEqual(len(board.ce.calls), 2)
        # A new UTC day asks again, however fresh the answer.
        time.time = lambda: NOW + 12 * 3600 + 60
        board.handler(widget("spend"), CTX)
        self.assertEqual(len(board.ce.calls), 3)

    def test_spend_zero_and_refused(self):
        board.ddb = FakeDDB()
        board.ce = FakeCE([("2026-12-20", 0), ("2026-12-21", 0)])
        out = board.handler(widget("spend"), CTX)
        self.assertIn("Every day is $0", out)
        self.assertNotIn("<svg", out)
        board.ddb = FakeDDB()
        board.ce = FakeCE(error=Refused())
        out = board.handler(widget("spend"), CTX)
        self.assertIn("No spend: Cost Explorer: AccessDeniedException: not enabled.", out)
        time.time = lambda: NOW + 1800  # a refusal is kept an hour
        board.handler(widget("spend"), CTX)
        self.assertEqual(len(board.ce.calls), 1)

    def test_spend_refusal_keeps_another_viewers_answer(self):
        board.ddb = FakeDDB()
        other = {"at": NOW, "tag": "stack", "days": [{"day": "2026-12-21", "usd": 1.5}]}

        class Racing(FakeCE):  # another viewer's answer lands while this one's request fails
            def get_cost_and_usage(self, **kw):
                board.ddb.rows["BOARD#spend"] = json.dumps(other)
                return super().get_cost_and_usage(**kw)

        board.ce = Racing(error=Refused())
        out = board.handler(widget("spend"), CTX)
        self.assertIn("Today so far: <b>$1.50</b>", out)
        self.assertEqual(json.loads(board.ddb.rows["BOARD#spend"]), other)

    def test_spend_without_tag(self):
        board.ddb, board.ce, board.COST_TAG = FakeDDB(), FakeCE([]), ""
        self.assertIn("no cost allocation tag", board.handler(widget("spend"), CTX))
        self.assertEqual(board.ce.calls, [])

    def test_unknown_view(self):
        self.assertIn("Unknown view", board.handler(widget("<x>"), None))


if __name__ == "__main__":
    unittest.main()
