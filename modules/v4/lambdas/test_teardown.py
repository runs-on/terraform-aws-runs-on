import json
import os
import sys
import types
import unittest
from unittest.mock import Mock, patch
from pathlib import Path

if "boto3" not in sys.modules:
    fake_boto3 = types.ModuleType("boto3")
    fake_boto3.client = lambda *_args, **_kwargs: None
    sys.modules["boto3"] = fake_boto3

if "botocore.config" not in sys.modules:
    sys.modules["botocore.config"] = types.SimpleNamespace(Config=Mock())

if "botocore.exceptions" not in sys.modules:
    fake_botocore = types.ModuleType("botocore")
    fake_exc = types.ModuleType("botocore.exceptions")

    class ClientError(Exception):
        def __init__(self, error_response, operation_name):
            super().__init__(str(error_response))
            self.response = error_response
            self.operation_name = operation_name

    fake_exc.ClientError = ClientError
    fake_botocore.exceptions = fake_exc
    sys.modules["botocore"] = fake_botocore
    sys.modules["botocore.exceptions"] = fake_exc
else:
    from botocore.exceptions import ClientError

sys.path.insert(0, str(Path(__file__).resolve().parent))
import teardown  # noqa: E402


class FakeECS:
    def __init__(self, describe_response=None, describe_error=None):
        self.describe_response = describe_response or {}
        self.describe_error = describe_error
        self.describe_calls = []

    def describe_services(self, cluster, services):
        self.describe_calls.append((cluster, list(services)))
        if self.describe_error is not None:
            raise self.describe_error
        return self.describe_response


class TeardownTerraformGuardTests(unittest.TestCase):
    def setUp(self):
        self._orig_env = os.environ.copy()
        self._orig_ecs = teardown.ecs
        self._orig_teardown = teardown.teardown
        self.teardown_calls = []
        teardown.teardown = lambda p, ctx: self.teardown_calls.append((p, ctx))
        os.environ["MODE"] = "tf"
        os.environ["CLUSTER"] = "runs-on-v4-test"

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self._orig_env)
        teardown.ecs = self._orig_ecs
        teardown.teardown = self._orig_teardown

    def test_refuses_when_service_active_even_at_zero_desired(self):
        for desired in (1, 0):
            self.teardown_calls.clear()
            teardown.ecs = FakeECS({"services": [{"serviceName": "controller", "status": "ACTIVE", "desiredCount": desired}]})
            res = teardown.handler({"tf": {"action": "delete"}, "Cluster": "caller-cluster"}, None)
            self.assertEqual(res, {})
            self.assertEqual(self.teardown_calls, [])
            self.assertEqual(teardown.ecs.describe_calls, [("runs-on-v4-test", ["controller"])])

    def test_refuses_when_service_draining(self):
        teardown.ecs = FakeECS({"services": [{"serviceName": "controller", "status": "DRAINING", "desiredCount": 0}]})
        res = teardown.handler({"tf": {"action": "delete"}}, None)
        self.assertEqual(res, {})
        self.assertEqual(self.teardown_calls, [])

    def test_proceeds_when_service_inactive(self):
        teardown.ecs = FakeECS({"services": [{"serviceName": "controller", "status": "INACTIVE"}]})
        ev = {"tf": {"action": "delete"}}
        res = teardown.handler(ev, None)
        self.assertEqual(res, {})
        self.assertEqual(len(self.teardown_calls), 1)
        self.assertEqual(self.teardown_calls[0][0], ev)

    def test_proceeds_when_service_missing(self):
        teardown.ecs = FakeECS({"services": [], "failures": [{"arn": "controller", "reason": "MISSING"}]})
        ev = {"tf": {"action": "delete"}}
        res = teardown.handler(ev, None)
        self.assertEqual(res, {})
        self.assertEqual(len(self.teardown_calls), 1)

    def test_proceeds_when_cluster_missing(self):
        err = ClientError({"Error": {"Code": "ClusterNotFoundException", "Message": "not found"}}, "DescribeServices")
        teardown.ecs = FakeECS(describe_error=err)
        ev = {"tf": {"action": "delete"}}
        res = teardown.handler(ev, None)
        self.assertEqual(res, {})
        self.assertEqual(len(self.teardown_calls), 1)

    def test_raises_on_unexpected_describe_error_or_failure(self):
        err = ClientError({"Error": {"Code": "AccessDeniedException", "Message": "denied"}}, "DescribeServices")
        teardown.ecs = FakeECS(describe_error=err)
        with self.assertRaises(ClientError):
            teardown.handler({"tf": {"action": "delete"}}, None)
        self.assertEqual(self.teardown_calls, [])

        teardown.ecs = FakeECS({"services": [], "failures": [{"arn": "controller", "reason": "EVENTUAL_CONSISTENCY"}]})
        with self.assertRaises(Exception):
            teardown.handler({"tf": {"action": "delete"}}, None)
        self.assertEqual(self.teardown_calls, [])

    def test_non_delete_action_skips_service_check(self):
        teardown.ecs = FakeECS({"services": [{"serviceName": "controller", "status": "ACTIVE"}]})
        for action in ("create", "update"):
            res = teardown.handler({"tf": {"action": action}}, None)
            self.assertEqual(res, {})
        self.assertEqual(teardown.ecs.describe_calls, [])
        self.assertEqual(self.teardown_calls, [])


class TeardownTaskTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, {"MODE": "tf"}, clear=True))
        self.sleep = self.enterContext(patch.object(teardown.time, "sleep"))
        self.empty = self.enterContext(patch.object(teardown, "empty"))
        self.ecs = self.enterContext(patch.object(teardown, "ecs", Mock()))
        self.ecs.describe_services.return_value = {}
        self.ecs.list_tasks.return_value = {"taskArns": []}
        self.started = {"tasks": [{"taskArn": "task"}]}
        self.ecs.run_task.return_value = self.started
        self.stopped = {"lastStatus": "STOPPED", "containers": [{"name": "runs-ond", "exitCode": 0}]}
        self.ecs.describe_tasks.return_value = {"tasks": [self.stopped]}
        self.event = dict(tf={"action": "delete"}, Stack="s", Cluster="c", TaskDefinition="td",
                          Subnets=[], SecurityGroups=[], AssignPublicIp="ENABLED", Bucket="b")
        self.ctx = Mock()
        self.ctx.get_remaining_time_in_millis.return_value = 900000

    def test_retries_start_and_wait(self):
        err = ClientError({"Error": {"Code": "ThrottlingException"}}, "ECS")
        self.ecs.list_tasks.side_effect = [err] + [{"taskArns": []}] * 4
        self.ecs.run_task.side_effect = [err, {"failures": [{"reason": "capacity"}]}, self.started]
        self.ecs.describe_tasks.side_effect = [err, {"tasks": [self.stopped]}]
        teardown.handler(self.event, self.ctx)
        tokens = [call.kwargs["clientToken"] for call in self.ecs.run_task.call_args_list]
        self.assertEqual(tokens[0], tokens[1])
        self.assertNotEqual(tokens[1], tokens[2])
        self.assertEqual([c.args[0] for c in self.sleep.call_args_list], [1, 2, 4, 1])
        self.empty.assert_called_once_with("b", self.ctx)

    def test_failed_placement_fails_both_installs(self):
        self.ecs.run_task.return_value = {"failures": [{"reason": "capacity"}]}
        with self.assertRaisesRegex(RuntimeError, "not started"):
            teardown.handler(self.event, self.ctx)
        self.assertEqual(self.ecs.run_task.call_count, 4)
        os.environ["MODE"] = "cfn"
        event = dict(StackId="s", RequestId="r", LogicalResourceId="id", RequestType="Delete",
                     ResourceProperties=self.event, ResponseURL="https://example.amazonaws.com/response")
        with patch.object(teardown, "leaving", return_value=True), patch.object(teardown.urllib.request, "urlopen") as put:
            teardown.handler(event, self.ctx)
            self.assertEqual(json.loads(put.call_args.args[0].data)["Status"], "FAILED")
        self.empty.assert_not_called()

    def test_missing_exit_or_failed_task(self):
        self.ecs.list_tasks.return_value = {"taskArns": ["task"]}
        for code in (None, 1):
            self.stopped["containers"][0]["exitCode"] = code
            with self.assertRaisesRegex(RuntimeError, "exit code"):
                teardown.handler(self.event, self.ctx)
        self.ecs.run_task.assert_not_called()
        self.empty.assert_not_called()

    def test_waits_for_a_missing_new_task(self):
        missing = {"failures": [{"arn": "task", "reason": "MISSING"}]}
        self.ecs.describe_tasks.side_effect = [missing] * 4 + [{"tasks": [self.stopped]}]
        teardown.handler(self.event, self.ctx)
        self.assertEqual(self.ecs.describe_tasks.call_count, 5)
        self.empty.assert_called_once_with("b", self.ctx)

    def test_timeout(self):
        self.ctx.get_remaining_time_in_millis.side_effect = [900000, 125000, 119000]
        self.ecs.describe_tasks.return_value = {"tasks": [{"lastStatus": "RUNNING"}]}
        with self.assertRaises(TimeoutError):
            teardown.handler(self.event, self.ctx)
        self.empty.assert_not_called()


if __name__ == "__main__":
    unittest.main()
