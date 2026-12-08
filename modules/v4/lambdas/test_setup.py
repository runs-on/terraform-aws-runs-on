import importlib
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

if "botocore.config" not in sys.modules:
    fake_botocore = types.ModuleType("botocore")
    fake_config = types.ModuleType("botocore.config")
    fake_config.Config = lambda **_kwargs: None
    sys.modules["botocore"] = fake_botocore
    sys.modules["botocore.config"] = fake_config

sys.path.insert(0, str(Path(__file__).resolve().parent))


def load_setup(**env_overrides):
    base = {
        "ORG": "acme",
        "ENTERPRISE": "",
        "GITHUB_URL": "https://github.com",
        "AWS_REGION": "us-east-1",
        "STACK": "runs-on-v4",
        "ENV": "production",
        "PRODUCTS": "github",
        "WEBHOOK_URL": "",
        "SECRET_ARN": "",
        "TABLE": "t",
        "TOPIC": "",
        "SLACK": "",
        "DASHBOARD": "",
        "CONTROLLER_LOGS": "/runs-on/runs-on-v4/controller",
        "STATUS_PAGE": "true",
        "BYOC": "",
        "COST_TAG": "stack",
        "EFS": "",
        "DEPLOYED_WITH": "Terraform",
    }
    base.update(env_overrides)
    for k, v in base.items():
        os.environ[k] = v
    if "setup" in sys.modules:
        return importlib.reload(sys.modules["setup"])
    return importlib.import_module("setup")


class TestSetupStatus(unittest.TestCase):
    def test_v3_app_missing_org_runners_permission_warns(self):
        mod = load_setup(ORG="acme", ENTERPRISE="")
        now = time.time()
        st = {
            "at": "2026-12-07T10:00:00Z",
            "github": {
                "app": "runs-on-v3",
                "url": "https://github.com/apps/runs-on-v3",
                "installations": 1,
                "org_installed": True,
                "missing_permissions": ["organization_self_hosted_runners"],
            },
        }
        checks = mod.github_checks(st, now, {})
        by_name = {c["name"]: c for c in checks}
        self.assertIn("GitHub App permissions", by_name)
        self.assertEqual(by_name["GitHub App permissions"]["tone"], "warning")
        self.assertIn("Self-hosted runners", by_name["GitHub App permissions"]["message"])
        self.assertEqual(by_name["GitHub App permissions"]["url"],
                         "https://github.com/organizations/acme/settings/apps/runs-on-v3/permissions")

    def test_enterprise_only_status_and_first_job(self):
        mod = load_setup(ORG="", ENTERPRISE="acme-corp", SECRET_ARN="")
        now = time.time()

        # PAT not set -> warning with roc stack secrets command (not "no GitHub App").
        checks = mod.github_checks({"at": "2026-12-07T10:00:00Z", "github": {"enterprise_pat_set": False}}, now, {})
        self.assertEqual(len(checks), 1)
        self.assertEqual(checks[0]["name"], "GitHub Enterprise")
        self.assertEqual(checks[0]["tone"], "warning")
        self.assertEqual(checks[0]["command"], "roc stack secrets set github/enterprise-pat --stack runs-on-v4 --region us-east-1")

        # PAT set -> ok (or warning if stale).
        fresh = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
        checks_ok = mod.github_checks({"at": fresh, "github": {"enterprise_pat_set": True}}, now, {})
        self.assertEqual(checks_ok[0]["name"], "GitHub Enterprise")
        self.assertEqual(checks_ok[0]["tone"], "ok")

        # first_job shows fleet label, not broken /organizations//settings/actions link.
        html_out = mod.first_job()
        self.assertIn("runs-on/fleet=default/env=production", html_out)
        self.assertNotIn("/organizations//settings/actions", html_out)
        self.assertIn("enterprise acme-corp on github.com", mod.summary({}))

    def test_roc_commands_name_the_stack_and_region(self):
        # roc defaults to the stack runs-on and the reader's AWS region: a
        # command copied from the page must reach this stack.
        mod = load_setup(STACK="runs-on-ent", AWS_REGION="eu-west-1")
        flags = " --stack runs-on-ent --region eu-west-1"
        self.assertEqual(mod.check("Pools", "error", "m", command="roc stack fleets ls")["command"],
                         "roc stack fleets ls" + flags)
        aws = "aws ce update-cost-allocation-tags-status"
        self.assertEqual(mod.check("Cost", "warning", "m", command=aws)["command"], aws)
        lines = [l for l in mod.troubleshooting({}, {}).split("\n") if l.startswith("roc ")]
        self.assertEqual(len(lines), 2)
        for line in lines:
            self.assertTrue(line.split("</pre>")[0].endswith(flags), line)


class TestLaunches(unittest.TestCase):
    def test_held_launch_names_ec2_refusal(self):
        # The App check must not shadow the launch detail's refusal().
        mod = load_setup()
        now = time.time()
        doc = {"at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)),
               "groups": {"g": {"reason": "launch_backoff", "held": 2,
                                "detail": "capacity: InsufficientInstanceCapacity: We currently have none"}}}
        mod.table_doc = lambda pk: {"doc": {"S": __import__("json").dumps(doc)}}
        self.assertIn("capacity, InsufficientInstanceCapacity", str(mod.launches(now)))

class TestAppConversion(unittest.TestCase):
    def app(self, **over):
        app = {"id": 1, "name": "runs-on-v4-0c08b3", "slug": "runs-on-v4-0c08b3",
               "owner": {"login": "acme", "type": "Organization"},
               "html_url": "https://github.com/apps/runs-on-v4-0c08b3",
               "events": ["workflow_job"], "webhook_secret": "s",
               "permissions": {"actions": "write", "metadata": "read", "deployments": "read"}}
        app.update(over)
        return app

    def test_renamed_app_is_accepted(self):
        # An admin may rename the App in GitHub's form (runs-on-production-… → runs-on-v4-…).
        mod = load_setup(WEBHOOK_URL="https://hooks.example")
        self.assertIsNone(mod.app_refusal(self.app()))

    def test_refusal_says_why(self):
        mod = load_setup(WEBHOOK_URL="https://hooks.example")
        self.assertIn("belongs to other", mod.app_refusal(self.app(owner={"login": "other", "type": "Organization"})))
        self.assertIn("public", mod.app_refusal(self.app(public=True)))
        self.assertIn("webhook events are none", mod.app_refusal(self.app(events=[])))
        self.assertIn("(contents)", mod.app_refusal(self.app(permissions={"contents": "write"})))

    def convert(self, mod, app):
        class Resp:
            def __enter__(self): return self
            def __exit__(self, *a): return False
            def read(self): return mod.json.dumps(app).encode()

        orig = mod.urllib.request.urlopen
        mod.urllib.request.urlopen = lambda *a, **k: Resp()
        try:
            return mod.convert("abc")
        finally:
            mod.urllib.request.urlopen = orig

    def test_refused_page_names_reason_and_links_deletion(self):
        mod = load_setup(WEBHOOK_URL="https://hooks.example")
        out = self.convert(mod, self.app(public=True))
        self.assertEqual(out["statusCode"], 409)
        self.assertIn("it is public", out["body"])
        self.assertIn("create the App again", out["body"])
        self.assertIn("href='https://github.com/organizations/acme/settings/apps/runs-on-v4-0c08b3/advanced'", out["body"])

    def test_personal_app_links_personal_settings(self):
        mod = load_setup(WEBHOOK_URL="https://hooks.example")
        out = self.convert(mod, self.app(owner={"login": "alice", "type": "User"}))
        self.assertIn("href='https://github.com/settings/apps/runs-on-v4-0c08b3/advanced'", out["body"])

    def test_second_app_keeps_the_stored_one(self):
        # Another admin's App is already stored: delete the new one, keep that one.
        mod = load_setup(WEBHOOK_URL="https://hooks.example")
        mod.known.update(id=7, html_url="https://github.com/apps/runs-on-production-abcdef")
        try:
            out = self.convert(mod, self.app())
        finally:
            mod.known.clear()
        self.assertEqual(out["statusCode"], 409)
        self.assertIn("already has an App", out["body"])
        self.assertIn("keeps the App it has", out["body"])
        self.assertNotIn("create the App again", out["body"])
        self.assertNotIn(">Start over<", out["body"])


if __name__ == "__main__":
    unittest.main()
