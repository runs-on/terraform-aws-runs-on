import importlib
import os
import re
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

        # PAT not set -> error that links to how to set it (not "no GitHub App").
        checks = mod.github_checks({"at": "2026-12-07T10:00:00Z", "github": {"enterprise_pat_set": False}}, now, {})
        self.assertEqual(len(checks), 1)
        self.assertEqual(checks[0]["name"], "GitHub Enterprise")
        self.assertEqual(checks[0]["tone"], "error")
        self.assertEqual(checks[0]["help"], "enterprise-pat-missing")

        # PAT set -> ok (or warning if stale).
        fresh = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
        checks_ok = mod.github_checks({"at": fresh, "github": {"enterprise_pat_set": True}}, now, {})
        self.assertEqual(checks_ok[0]["name"], "GitHub Enterprise")
        self.assertEqual(checks_ok[0]["tone"], "ok")

        # first_job shows fleet label, not broken /organizations//settings/actions link.
        html_out = mod.first_job()
        self.assertIn("runs-on/fleet=default/env=production", html_out)
        self.assertIn("href='https://runs-on.com/v4/docs/runners/labels/'", html_out)
        self.assertNotIn("/organizations//settings/actions", html_out)
        self.assertIn("enterprise acme-corp on github.com", mod.summary({}))

    def test_status_links_to_v4_docs(self):
        mod = load_setup()
        pages = mod.first_job() + mod.troubleshooting({}, {}) + mod.resources()
        for path in ("", "runners/labels/", "maintenance/troubleshooting/", "maintenance/troubleshooting/cli/"):
            self.assertIn("href='https://runs-on.com/v4/docs/%s'" % path, pages)
        self.assertNotIn("https://runs-on.com/docs/", pages)

    def test_setup_keeps_the_manifest_form_available_for_a_retry(self):
        mod = load_setup()
        body = mod.setup_page("setup.example")["body"]
        self.assertIn("action='https://github.com/organizations/acme/settings/apps/new'", body)
        self.assertIn("target='_blank' rel='noopener'", body)
        self.assertIn("type=hidden name=manifest", body)
        self.assertIn("App Manifest", body)
        self.assertIn("return to this tab", body)

    def test_checks_link_to_help_instead_of_instructions(self):
        # A check that needs action says what is wrong in one line and links
        # to runs-on.com/v4/help/<code>/. Passing and in-progress checks link nowhere.
        mod = load_setup()
        for code in mod.HELP_CODES:
            self.assertRegex(code, r"^[a-z0-9]+(-[a-z0-9]+)+$")
            self.assertLessEqual(len(code), 32, code)
            self.assertEqual(mod.help_url(code), "https://runs-on.com/v4/help/%s/" % code)
        bad = mod.check("Config", "error", "refused", help="config-refused")
        html_out = mod.overview([bad, mod.check("Controller", "pending", "Starting", help="controller-slow-start"),
                                 mod.check("Pools", "ok", "fine")], 0, None)
        self.assertIn("<a href='https://runs-on.com/v4/help/config-refused/'>How to fix</a>", html_out)
        self.assertNotIn("controller-slow-start", html_out)
        self.assertNotIn("ro-code", html_out)
        with self.assertRaises(AssertionError):
            mod.check("Config", "error", "refused", help="no-such-code")
        # Every alarm of the template has its code.
        stack = (Path(__file__).resolve().parents[4] / "deploy" / "v4" / "stack.yaml").read_text()
        names = set(re.findall(r'AlarmName: !Sub "\$\{AWS::StackName\}-([a-z-]+)"', stack))
        self.assertTrue(names)
        self.assertEqual(names, set(mod.ALARMS))
        self.assertEqual({code for code in mod.HELP_CODES if code.startswith("alarm-")},
                         {"alarm-" + name for name in names})

    def test_alarm_fires_since_its_transition(self):
        # StateUpdatedTimestamp moves on any update while the alarm fires.
        import datetime
        mod = load_setup()
        utc = datetime.timezone.utc
        alarm = {"AlarmName": "runs-on-v4-jobs-waiting", "StateValue": "ALARM",
                 "StateTransitionedTimestamp": datetime.datetime(2026, 12, 9, 10, 0, tzinfo=utc),
                 "StateUpdatedTimestamp": datetime.datetime(2026, 12, 9, 11, 30, tzinfo=utc)}

        class FakeCW:
            def get_paginator(self, _name):
                return types.SimpleNamespace(paginate=lambda **_kw: [{"MetricAlarms": [alarm]}])
        orig_client = mod.boto3.client
        mod.boto3.client = lambda *_a, **_kw: FakeCW()
        try:
            [c] = mod.alarms()
        finally:
            mod.boto3.client = orig_client
        self.assertEqual(c["message"], "Firing since 2026-12-09 10:00 UTC")
        self.assertEqual(c["help"], "alarm-jobs-waiting")

    def test_alarms_ok_when_only_license_invalid_fires(self):
        mod = load_setup()
        alarm = {"AlarmName": "runs-on-v4-license-invalid", "StateValue": "ALARM"}

        class FakeCW:
            def get_paginator(self, _name):
                return types.SimpleNamespace(paginate=lambda **_kw: [{"MetricAlarms": [alarm]}])
        orig_client = mod.boto3.client
        mod.boto3.client = lambda *_a, **_kw: FakeCW()
        try:
            [c] = mod.alarms()
        finally:
            mod.boto3.client = orig_client
        self.assertEqual(c["name"], "Alarms")
        self.assertEqual(c["tone"], "ok")
        self.assertEqual(c["message"], "None of the stack's other alarms is firing")

    def test_roc_commands_name_the_stack_and_region(self):
        # roc defaults to the stack runs-on and the reader's AWS region: a
        # command copied from the page must reach this stack.
        mod = load_setup(STACK="runs-on-ent", AWS_REGION="eu-west-1")
        flags = " --stack runs-on-ent --region eu-west-1"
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

class TestPools(unittest.TestCase):
    def test_a_starting_pool_is_in_progress(self):
        # The stack is not ready while its only pool waits for the App's
        # installation: no job runs on it yet.
        mod = load_setup()
        now = time.time()
        stamp = lambda t: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
        doc = {"at": stamp(now), "fleets": [{"product": "github", "state": "failing", "since": stamp(now - 30)}]}
        mod.table_doc = lambda pk: {"doc": {"S": __import__("json").dumps(doc)}}
        [c] = mod.pools(now)
        self.assertEqual(c["tone"], "pending")
        self.assertEqual(c["message"], "0 of 1 pools listen for jobs; 1 pool starting")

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
        # GitHub sends installation events to every App, listed or not.
        self.assertIsNone(mod.app_refusal(self.app(events=["workflow_job", "installation"])))

    def test_manifest_events(self):
        # installation is not subscribable: GitHub sends it to every App.
        mod = load_setup(WEBHOOK_URL="https://hooks.example")
        self.assertEqual(mod.manifest("x.example")["default_events"], ["workflow_job"])
        self.assertNotIn("default_events", load_setup(WEBHOOK_URL="").manifest("x.example"))

    def test_only_ghes_requests_contents_read(self):
        for host, ghes in (("github.com", False), ("acme.ghe.com", False), ("git.acme.test", True)):
            with self.subTest(host=host):
                url = "https://" + host
                mod = load_setup(GITHUB_URL=url, WEBHOOK_URL="https://hooks.example")
                form = mod.manifest("x.example")
                perms = form["default_permissions"]
                if ghes:
                    self.assertEqual(perms.get("contents"), "read")
                    self.assertNotIn("single_file", perms)
                    self.assertNotIn("single_file_paths", form)
                else:
                    self.assertEqual(perms.get("single_file"), "read")
                    self.assertEqual(form["single_file_paths"], [".github/runs-on.yml"])
                    self.assertNotIn("contents", perms)
                app = self.app(html_url=url + "/apps/runs-on", permissions=perms)
                self.assertIsNone(mod.app_refusal(app))
                for level in ("read", "write"):
                    app["permissions"] = dict(perms, contents=level)
                    self.assertEqual(mod.app_refusal(app) is None, ghes and level == "read")

    def test_refusal_says_why(self):
        mod = load_setup(WEBHOOK_URL="https://hooks.example")
        self.assertIn("belongs to other", mod.app_refusal(self.app(owner={"login": "other", "type": "Organization"})))
        self.assertIn("public", mod.app_refusal(self.app(public=True)))
        self.assertIn("webhook events are none", mod.app_refusal(self.app(events=[])))
        self.assertIn("are issues, workflow_job", mod.app_refusal(self.app(events=["workflow_job", "issues"])))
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

    def test_controller_status_refuses_second_app_if_marker_write_failed(self):
        mod = load_setup(WEBHOOK_URL="https://hooks.example", SECRET_ARN="arn:s")
        url = self.app()["html_url"]
        mod.table_doc = lambda pk: {"doc": {"S": mod.json.dumps({"github": {"url": url}})}} if pk == "CTL#status" else None
        out = self.convert(mod, self.app())
        self.assertEqual(out["statusCode"], 409)
        self.assertIn(url, out["body"])
        self.assertEqual(mod.known, {})  # read again: the status may be older than the secret

    def test_marker_of_another_secret_is_ignored(self):
        mod = load_setup(WEBHOOK_URL="https://hooks.example", SECRET_ARN="arn:new")
        marker = {"id": 1, "html_url": "https://github.com/apps/old", "secret": "arn:old", "at": "2026-01-01T00:00:00Z"}
        mod.table_doc = lambda pk: {"doc": {"S": mod.json.dumps(marker)}} if pk == "CTL#app" else None
        self.assertEqual(mod.stored(), {})
        marker["secret"] = "arn:new"
        self.assertEqual(mod.stored()["html_url"], "https://github.com/apps/old")
        mod.known.clear()

    def test_stored_app_signals_ddb_and_deploys_nothing(self):
        mod = load_setup(WEBHOOK_URL="https://hooks.example", SECRET_ARN="arn:aws:secretsmanager:us-east-1:1:secret:s", TABLE="state")
        put_secrets = []
        put_items = []
        reads = []

        class ResourceExists(Exception):
            pass

        class FakeSM:
            class exceptions:
                ResourceExistsException = ResourceExists

            def put_secret_value(self, **kwargs):
                put_secrets.append(kwargs)

        class FakeDDB:
            def get_item(self, **kwargs):
                reads.append(kwargs)
                return {"Item": put_items[0]["Item"]} if put_items else {}

            def put_item(self, **kwargs):
                put_items.append(kwargs)

        def fake_client(service, **_kwargs):
            if service == "ecs":
                raise AssertionError("ecs client must not be called on App conversion")
            if service == "dynamodb":
                return FakeDDB()
            raise AssertionError("unexpected service: " + service)

        orig_client = mod.boto3.client
        mod.sm = FakeSM()
        mod.boto3.client = fake_client
        try:
            out = self.convert(mod, self.app())
            mod.known.clear()
            self.assertEqual(self.convert(mod, self.app())["statusCode"], 409)
            self.assertEqual(mod.known["html_url"], self.app()["html_url"])
            self.assertIsNotNone(mod.known["created"])
        finally:
            mod.boto3.client = orig_client
            mod.known.clear()

        self.assertEqual(out["statusCode"], 302)
        self.assertEqual(out["headers"]["location"], "https://github.com/apps/runs-on-v4-0c08b3/installations/new")
        self.assertEqual(reads[-1], {"TableName": "state", "Key": {"pk": {"S": "CTL#app"}}, "ConsistentRead": True})
        self.assertEqual(len(put_secrets), 1)
        self.assertEqual(put_secrets[0]["ClientRequestToken"], mod.hashlib.sha256(mod.E["SECRET_ARN"].encode()).hexdigest())
        self.assertEqual(len(put_items), 1)
        self.assertEqual(put_items[0]["TableName"], "state")
        self.assertEqual(put_items[0]["Item"]["pk"]["S"], "CTL#app")
        doc = mod.json.loads(put_items[0]["Item"]["doc"]["S"])
        self.assertEqual(set(doc), {"id", "html_url", "secret", "at"})
        self.assertEqual(doc["secret"], mod.E["SECRET_ARN"])
        self.assertEqual(doc["id"], 1)


class TestInProgress(unittest.TestCase):
    def test_controller_bounded_pending_escalation(self):
        mod = load_setup()
        now = 2_000_000.0
        lease_valid = {"until": {"N": str(int((now + 30) * 1000))}}
        lease_expired = {"until": {"N": str(int((now - 5) * 1000))}}

        orig_client = mod.boto3.client
        orig_table_doc = mod.table_doc
        try:
            def make_ecs(svc):
                class FakeECS:
                    def describe_services(self, **_kwargs):
                        return {"services": [svc]}
                return lambda service, **_kwargs: FakeECS()

            # 1) A controller that never started cannot serve jobs. A partial rollout can.
            mod.boto3.client = make_ecs({
                "status": "ACTIVE", "runningCount": 0, "desiredCount": 1,
                "deployments": [{"status": "PRIMARY", "rolloutState": "IN_PROGRESS", "failedTasks": 0, "createdAt": now - 10}],
            })
            item, age = mod.controller(now)
            self.assertEqual(item["tone"], "pending")
            self.assertAlmostEqual(age, 10)

            mod.boto3.client = make_ecs({
                "status": "ACTIVE", "runningCount": 0, "desiredCount": 1,
                "deployments": [{"status": "PRIMARY", "rolloutState": "IN_PROGRESS", "failedTasks": 0, "createdAt": now - mod.ROLLOUT_TIMEOUT - 5}],
            })
            item, _ = mod.controller(now)
            self.assertEqual(item["tone"], "error")

            mod.boto3.client = make_ecs({
                "status": "ACTIVE", "runningCount": 1, "desiredCount": 2,
                "deployments": [{"status": "PRIMARY", "createdAt": now - mod.ROLLOUT_TIMEOUT - 5}],
            })
            mod.table_doc = lambda _pk: lease_expired
            item, _ = mod.controller(now)
            self.assertEqual((item["tone"], item["help"]), ("error", "controller-no-lease"))
            mod.table_doc = lambda _pk: lease_valid
            item, _ = mod.controller(now)
            self.assertEqual(item["tone"], "warning")

            # 2) Running without lease while IN_PROGRESS within ROLLOUT_TIMEOUT -> pending; beyond -> error
            mod.table_doc = lambda _pk: lease_expired
            mod.boto3.client = make_ecs({
                "status": "ACTIVE", "runningCount": 1, "desiredCount": 1,
                "deployments": [{"status": "PRIMARY", "rolloutState": "IN_PROGRESS", "failedTasks": 0, "createdAt": now - 30}],
            })
            item, _ = mod.controller(now)
            self.assertEqual(item["tone"], "pending")
            self.assertIn("waiting for the controller to take the stack's lease", item["message"])

            mod.boto3.client = make_ecs({
                "status": "ACTIVE", "runningCount": 1, "desiredCount": 1,
                "deployments": [{"status": "PRIMARY", "rolloutState": "IN_PROGRESS", "failedTasks": 0, "createdAt": now - mod.ROLLOUT_TIMEOUT - 1}],
            })
            item, _ = mod.controller(now)
            self.assertEqual(item["tone"], "error")

            # 3) Running with lease while IN_PROGRESS within ROLLOUT_HEALTHY_TIMEOUT -> pending; beyond -> warning
            mod.table_doc = lambda _pk: lease_valid
            mod.boto3.client = make_ecs({
                "status": "ACTIVE", "runningCount": 1, "desiredCount": 1,
                "deployments": [{"status": "PRIMARY", "rolloutState": "IN_PROGRESS", "failedTasks": 0, "createdAt": now - 60}],
            })
            item, _ = mod.controller(now)
            self.assertEqual(item["tone"], "pending")

            mod.boto3.client = make_ecs({
                "status": "ACTIVE", "runningCount": 1, "desiredCount": 1,
                "deployments": [{"status": "PRIMARY", "rolloutState": "IN_PROGRESS", "failedTasks": 0, "createdAt": now - mod.ROLLOUT_HEALTHY_TIMEOUT - 1}],
            })
            item, _ = mod.controller(now)
            self.assertEqual(item["tone"], "warning")
        finally:
            mod.boto3.client = orig_client
            mod.table_doc = orig_table_doc

    def test_github_and_license_and_webhooks_bounded_pending(self):
        mod = load_setup(SECRET_ARN="arn:s")
        now = 2_000_000.0

        # st is None -> pending when svc_age within FIRST_STATUS_TIMEOUT, error past it
        self.assertEqual(mod.github_checks(None, now, {}, svc_age=10)[0]["tone"], "pending")
        self.assertEqual(mod.github_checks(None, now, {}, svc_age=mod.FIRST_STATUS_TIMEOUT + 1)[0]["tone"], "error")

        # app created, no github in status yet -> pending within APP_PICKUP_TIMEOUT, error past it
        st_no_gh = {"at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))}
        app_recent = {"id": 10, "created": now - 15}
        app_old = {"id": 10, "created": now - mod.APP_PICKUP_TIMEOUT - 5}
        gh_pending = mod.github_checks(st_no_gh, now, app_recent)
        self.assertEqual(gh_pending[0]["tone"], "pending")
        self.assertIn("takes it up", gh_pending[0]["message"])
        self.assertEqual(mod.github_checks(st_no_gh, now, app_old)[0]["tone"], "error")
        self.assertEqual(mod.github_checks(st_no_gh, now, {}), [])  # the setup form handles this case
        mod = load_setup()
        self.assertEqual(mod.github_checks(st_no_gh, now, {})[0]["tone"], "error")

        # license unknown -> pending within LICENSE_TIMEOUT, warning past it
        started_recent = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - 20))
        started_old = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - mod.LICENSE_TIMEOUT - 5))
        self.assertEqual(mod.license_check({"started_at": started_recent, "license": {"state": "unknown"}}, now)[0]["tone"], "pending")
        self.assertEqual(mod.license_check({"started_at": started_old, "license": {"state": "unknown"}}, now)[0]["tone"], "warning")

        # webhooks 0 deliveries -> pending with first_job=True
        wh = mod.webhooks({"deliveries": 0}, now)
        self.assertEqual(wh["tone"], "pending")
        self.assertTrue(wh.get("first_job"))

    def test_overview_and_status_page_starting_behavior(self):
        mod = load_setup()
        now = time.time()
        st = {"version": "v4", "started_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))}

        # Active pending renders "In progress", title "RunsOn is starting", no auto-refresh
        items_starting = [
            mod.check("Controller", "ok", "Running"),
            mod.check("License", "pending", "Not checked yet"),
            mod.check("GitHub webhooks", "pending", "GitHub has not sent a webhook yet", first_job=True),
        ]
        mod.health = lambda _app: (items_starting, st, 0, mod.PENDING_TTL)
        res = mod.status_page({})
        self.assertIn("<title>RunsOn is starting</title>", res["body"])
        self.assertIn("refresh this page in a moment.", res["body"])
        self.assertNotIn("http-equiv=refresh", res["body"])
        self.assertIn("In progress &middot; 2", res["body"])
        self.assertIn("Results are kept 5 seconds", res["body"])

        # A recommendation does not override startup.
        warned = items_starting + [mod.check("Alarm notifications", "warning", "Nobody gets the stack's alarms", help="notifications-none")]
        mod.health = lambda _app: (warned, st, 0, mod.PENDING_TTL)
        res = mod.status_page({})
        self.assertIn("<title>RunsOn is starting</title>", res["body"])
        self.assertIn("<h2>Recommendations</h2>", res["body"])
        self.assertNotIn("http-equiv=refresh", res["body"])

        # Only first_job pending renders "RunsOn is ready" without auto-refresh
        items_ready = [
            mod.check("Controller", "ok", "Running"),
            mod.check("License", "ok", "Valid"),
            mod.check("GitHub webhooks", "pending", "GitHub has not sent a webhook yet", first_job=True),
        ]
        mod.health = lambda _app: (items_ready, st, 0, mod.CHECK_TTL)
        res = mod.status_page({})
        self.assertIn("<title>RunsOn is ready</title>", res["body"])
        self.assertNotIn("http-equiv=refresh", res["body"])
        self.assertIn("In progress &middot; 1", res["body"])
        self.assertNotIn("<h2>Recommendations</h2>", res["body"])

    def test_warnings_follow_the_first_job_and_do_not_block_it(self):
        mod = load_setup()
        warnings = [
            mod.check("Cost allocation tag", "warning", "No cost yet", help="cost-tag-denied"),
            mod.check("Alarm notifications", "warning", "Nobody gets alarms", help="notifications-none"),
        ]
        for extra in ([], [mod.check("License", "ok", "Valid"),
                           mod.check("GitHub webhooks", "pending", "Waiting for a job", first_job=True)]):
            mod.health = lambda _app: (warnings + extra, {}, 0, mod.CHECK_TTL)
            body = mod.status_page({})["body"]
            self.assertIn("<h1 class=title>RunsOn is ready</h1>", body)
            self.assertNotIn("Every check passed", body)
            self.assertEqual("href='#first-job'" in body, bool(extra))
            self.assertIn("id=first-job", body)
            self.assertNotIn("Needs action", body)
            before, after = body.split("<h2>Recommendations</h2>")
            self.assertIn("<h2>Run your first job</h2>", before)
            self.assertIn("<h2>Troubleshooting</h2>", after)
            for warning in warnings:
                self.assertNotIn(warning["name"], before)
                self.assertIn(warning["name"], after)
                self.assertEqual(after.count(mod.help_url(warning["help"])), 1)

    def test_errors_stay_above_recommendations_without_a_job_example(self):
        mod = load_setup(PRODUCTS="sandbox")
        items = [mod.check("Alarm notifications", "warning", "Nobody gets alarms", help="notifications-none"),
                 mod.check("Controller", "pending", "Starting"),
                 mod.check("License", "error", "Invalid", help="license-invalid")]
        mod.health = lambda _app: (items, {}, 0, mod.PENDING_TTL)
        body = mod.status_page({})["body"]
        self.assertIn("<title>RunsOn needs attention</title>", body)
        self.assertNotIn("Run your first job", body)
        before, after = body.split("<h2>Recommendations</h2>")
        self.assertIn("Needs action &middot; 1", before)
        self.assertIn(mod.help_url("license-invalid"), before)
        self.assertIn("In progress &middot; 1", before)
        self.assertIn(mod.help_url("notifications-none"), after)


class TestJustInstalled(unittest.TestCase):
    def test_setup_action_install_and_update_verify_instead_of_step2(self):
        for action in ("install", "update"):
            mod = load_setup(SECRET_ARN="arn:s", ORG="acme")
            mod.known.update(id=55, html_url="https://github.com/apps/runs-on-test")
            st = {
                "version": "v4",
                "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time())),
                "github": {"app": "runs-on-test", "url": "https://github.com/apps/runs-on-test", "org_installed": False},
            }
            items = [
                mod.check("Controller", "ok", "Running"),
                mod.check("GitHub App", "error", "runs-on-test is not installed on acme"),
                mod.check("Alarm notifications", "warning", "Nobody gets alarms", help="notifications-none"),
            ]
            mod.health = lambda _app: (list(items), st, 0, mod.PENDING_TTL)
            try:
                res = mod.handler({
                    "requestContext": {"http": {"method": "GET"}, "domainName": "setup.example"},
                    "rawPath": "/",
                    "queryStringParameters": {"setup_action": action, "installation_id": "999"},
                }, None)
                self.assertEqual(res["statusCode"], 200)
                self.assertIn("<title>Verifying GitHub App installation</title>", res["body"])
                self.assertIn("<a class='ro-btn ro-btn--primary' href='/'>Check status</a>", res["body"])
                self.assertIn("ro-stamp--pending", res["body"])
                self.assertNotIn("Step 2 of 3", res["body"])
                self.assertNotIn("http-equiv=refresh", res["body"])

                # Hostile since query parameters do not crash handler.
                for bad_since in ("\u00b2", "9" * 5000):
                    bad_res = mod.handler({
                        "requestContext": {"http": {"method": "GET"}, "domainName": "setup.example"},
                        "rawPath": "/",
                        "queryStringParameters": {"setup_action": action, "since": bad_since},
                    }, None)
                    self.assertEqual(bad_res["statusCode"], 200)

                # Without setup_action it shows Step 2 of 3, without auto-refresh
                res_plain = mod.handler({
                    "requestContext": {"http": {"method": "GET"}, "domainName": "setup.example"},
                    "rawPath": "/",
                    "queryStringParameters": {},
                }, None)
                self.assertIn("<title>Install the GitHub App</title>", res_plain["body"])
                self.assertIn("Step 2 of 3", res_plain["body"])
                self.assertNotIn("http-equiv=refresh", res_plain["body"])
                for body in (res["body"], res_plain["body"]):
                    self.assertNotIn("Run your first job", body)
                    self.assertIn("<h2>Recommendations</h2>", body)
                    self.assertIn(mod.help_url("notifications-none"), body)
            finally:
                mod.known.clear()


class TestSplitCache(unittest.TestCase):
    def test_unavailable_essential_checks_block_readiness(self):
        def unavailable(*_):
            raise RuntimeError("unavailable")

        for failed in ("controller", "status_doc", "notifications"):
            with self.subTest(failed=failed):
                mod = load_setup(EFS="")
                mod.controller = lambda _: (mod.check("Controller", "ok", "Running"), 10)
                mod.status_doc = lambda: {"github": {"org_installed": True}}
                mod.github_checks = lambda *_args, **_kw: []
                mod.launches = lambda _: mod.check("Launches", "ok", "None")
                mod.pools = lambda _: []
                mod.alarms = lambda: []
                mod.quotas = mod.service_roles = mod.notifications = lambda: mod.check("Optional", "ok", "OK")
                setattr(mod, failed, unavailable)
                page = mod.status_page({})["body"]
                title = "RunsOn is ready" if failed == "notifications" else "RunsOn needs attention"
                self.assertIn("<title>" + title + "</title>", page)
                self.assertIn(mod.help_url("status-check-failed"), page)

    def test_fast_checks_refresh_sooner_while_slow_checks_stay_cached(self):
        mod = load_setup(EFS="")
        calls = {"controller": 0, "status": 0, "launches": 0, "pools": 0, "alarms": 0, "quotas": 0, "roles": 0, "notifications": 0}
        now_box = [1_000_000.0]

        def bump(k, val):
            calls[k] += 1
            return val

        lic_state = ["unknown"]
        mod.controller = lambda _now: bump("controller", (mod.check("Controller", "ok", "Running"), 10.0))
        mod.status_doc = lambda: bump("status", {
            "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now_box[0])),
            "started_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now_box[0])),
            "license": {"state": lic_state[0]},
        })
        mod.launches = lambda _now: bump("launches", mod.check("Launches", "ok", "None"))
        mod.pools = lambda _now: bump("pools", [])
        mod.alarms = lambda: bump("alarms", [mod.check("Alarms", "ok", "OK")])
        mod.quotas = lambda: bump("quotas", mod.check("EC2 vCPU quotas", "ok", "OK"))
        mod.service_roles = lambda: bump("roles", mod.check("Service-linked roles", "ok", "OK"))
        mod.notifications = lambda: bump("notifications", mod.check("Alarm notifications", "ok", "OK"))

        orig_time = mod.time.time
        mod.time.time = lambda: now_box[0]
        try:
            # 1) Cold load runs both fast and slow checks; active pending License sets ttl = PENDING_TTL (5)
            _, _, _, ttl = mod.health({})
            self.assertEqual(ttl, mod.PENDING_TTL)
            self.assertEqual(calls["controller"], 1)
            self.assertEqual(calls["alarms"], 1)

            # 2) At +2s -> fast cache hit
            now_box[0] += 2.0
            mod.health({})
            self.assertEqual(calls["controller"], 1)
            self.assertEqual(calls["alarms"], 1)

            # 3) At +6s -> fast cache expires (> PENDING_TTL), slow cache stays (< CHECK_TTL)
            now_box[0] += 4.0
            mod.health({})
            self.assertEqual(calls["controller"], 2)
            self.assertEqual(calls["alarms"], 1)

            # 4) Past 30s in steady state -> both fast and slow checks refresh, ttl becomes CHECK_TTL (30)
            lic_state[0] = "valid"
            now_box[0] += 25.0
            _, _, _, ttl = mod.health({})
            self.assertEqual(ttl, mod.CHECK_TTL)
            self.assertEqual(calls["controller"], 3)
            self.assertEqual(calls["alarms"], 2)

            # 5) At +10s with ?setup_action=install -> steady-state CHECK_TTL cache is NOT bypassed
            now_box[0] += 10.0
            res = mod.handler({
                "requestContext": {"http": {"method": "GET"}, "domainName": "setup.example"},
                "rawPath": "/",
                "queryStringParameters": {"setup_action": "install"},
            }, None)
            self.assertEqual(res["statusCode"], 200)
            self.assertEqual(calls["controller"], 3)
            self.assertEqual(calls["alarms"], 2)
        finally:
            mod.time.time = orig_time


class TestServiceRoles(unittest.TestCase):
    def check_roles(self, byoc, missing=()):
        class NoSuchEntity(Exception):
            pass

        class FakeIAM:
            class exceptions:
                NoSuchEntityException = NoSuchEntity

            def get_role(self, RoleName):
                if RoleName in missing:
                    raise NoSuchEntity(RoleName)
                return {}

        mod = load_setup(BYOC=byoc)
        orig = mod.boto3.client
        mod.boto3.client = lambda *_args, **_kwargs: FakeIAM()
        try:
            return mod.service_roles()
        finally:
            mod.boto3.client = orig

    def test_non_byoc_spot_present(self):
        out = self.check_roles("")
        self.assertEqual(out["tone"], "ok")
        self.assertEqual(out["message"], "AWSServiceRoleForEC2Spot exists")

    def test_byoc_all_present(self):
        out = self.check_roles("true")
        self.assertEqual(out["tone"], "ok")
        self.assertEqual(
            out["message"],
            "AWSServiceRoleForEC2Spot, AWSServiceRoleForRolesAnywhere and AWSServiceRoleForAutoScaling exist",
        )

    def test_byoc_missing_rolesanywhere_is_error(self):
        out = self.check_roles("true", missing={"AWSServiceRoleForRolesAnywhere"})
        self.assertEqual(out["tone"], "error")
        self.assertIn("AWSServiceRoleForRolesAnywhere", out["message"])
        self.assertEqual(out["help"], "service-roles-missing")

    def test_byoc_missing_autoscaling_only_is_warning(self):
        out = self.check_roles("true", missing={"AWSServiceRoleForAutoScaling"})
        self.assertEqual(out["tone"], "warning")
        self.assertIn("AWSServiceRoleForAutoScaling", out["message"])
        self.assertEqual(out["help"], "service-roles-missing")


if __name__ == "__main__":
    unittest.main()
