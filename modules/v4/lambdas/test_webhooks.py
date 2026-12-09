import base64
import importlib
import json
import os
import sys
import types
import unittest
from pathlib import Path

if "boto3" not in sys.modules:
    fake_boto3 = types.ModuleType("boto3")
    fake_boto3.client = lambda *_args, **_kwargs: None
    sys.modules["boto3"] = fake_boto3

sys.path.insert(0, str(Path(__file__).resolve().parent))


def load_webhooks():
    os.environ["QUEUE_URL"] = "https://sqs.us-east-1.amazonaws.com/123456789012/webhooks"
    if "webhooks" in sys.modules:
        return importlib.reload(sys.modules["webhooks"])
    return importlib.import_module("webhooks")


class TestWebhooks(unittest.TestCase):
    SIG = "sha256=" + "a" * 64

    def setUp(self):
        self.sent = []
        self.mod = load_webhooks()
        self.mod.sqs = types.SimpleNamespace(
            send_message=lambda **kw: self.sent.append(kw)
        )

    def event(self, event_name, body, sig=None, b64=False):
        headers = {"X-GitHub-Event": event_name, "X-GitHub-Delivery": "d-1"}
        if sig is not None:
            headers["X-Hub-Signature-256"] = sig
        return {
            "requestContext": {"http": {"method": "POST"}},
            "headers": headers,
            "body": body,
            "isBase64Encoded": b64,
        }

    def test_signature_and_event_filtering(self):
        self.assertEqual(self.mod.handler(self.event("installation", "{}"), None)["statusCode"], 401)
        self.assertEqual(self.mod.handler(self.event("installation", "{}", sig="sha256=bad"), None)["statusCode"], 401)
        self.assertEqual(self.mod.handler(self.event("issues", "{}", sig=self.SIG), None)["statusCode"], 204)
        self.assertEqual(self.sent, [])

    def test_valid_installation_enqueues(self):
        res = self.mod.handler(self.event("installation", '{"action":"created"}', sig=self.SIG), None)
        self.assertEqual(res["statusCode"], 202)
        self.assertEqual(len(self.sent), 1)
        self.assertEqual(self.sent[0]["QueueUrl"], os.environ["QUEUE_URL"])

        encoded = base64.b64encode(b'{"action":"deleted"}').decode("ascii")
        res_b64 = self.mod.handler(self.event("installation", encoded, sig=self.SIG, b64=True), None)
        self.assertEqual(res_b64["statusCode"], 202)
        self.assertEqual(len(self.sent), 2)
        self.assertEqual(json.loads(self.sent[1]["MessageBody"])["body"], '{"action":"deleted"}')

        res_bad = self.mod.handler(self.event("installation", "!!!", sig=self.SIG, b64=True), None)
        self.assertEqual(res_bad["statusCode"], 400)
        self.assertEqual(len(self.sent), 2)

    def test_oversized_installation_returns_204_without_enqueue(self):
        # 1) Raw body > 250_000 bytes
        res = self.mod.handler(self.event("installation", "x" * 250_001, sig=self.SIG), None)
        self.assertEqual(res["statusCode"], 204)

        # 2) Base64 body > MAX_RAW_B64
        res = self.mod.handler(self.event("installation", "A" * (self.mod.MAX_RAW_B64 + 1), sig=self.SIG, b64=True), None)
        self.assertEqual(res["statusCode"], 204)

        # 3) Raw body <= 250_000 bytes, but JSON-escaped envelope exceeds 250_000 bytes
        # (each quote expands to \", doubling size inside json.dumps)
        res = self.mod.handler(self.event("installation", '"' * 130_000, sig=self.SIG), None)
        self.assertEqual(res["statusCode"], 204)

        self.assertEqual(self.sent, [])

    def test_oversized_workflow_job_returns_413_without_enqueue(self):
        res = self.mod.handler(self.event("workflow_job", "x" * 250_001, sig=self.SIG), None)
        self.assertEqual(res["statusCode"], 413)

        res = self.mod.handler(self.event("workflow_job", "A" * (self.mod.MAX_RAW_B64 + 1), sig=self.SIG, b64=True), None)
        self.assertEqual(res["statusCode"], 413)

        res = self.mod.handler(self.event("workflow_job", '"' * 130_000, sig=self.SIG), None)
        self.assertEqual(res["statusCode"], 413)

        self.assertEqual(self.sent, [])


if __name__ == "__main__":
    unittest.main()
