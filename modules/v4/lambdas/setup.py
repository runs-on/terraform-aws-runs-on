# The stack's page: one public function URL. Without the stack's GitHub
# App (MAKE_APP and none stored yet), the page creates it from a manifest;
# then it is the stack's status page: what it is, its health checks, a first
# job and where to look. It is public: statuses and counts only, never
# repositories, jobs or the AWS account. runs-ond writes what only it sees
# (the App's installations and webhook deliveries, the license) to the state
# table as CTL#status (cmd/runs-ond/status.go); the page checks the AWS side
# itself, at most every CHECK_TTL seconds. STATUS_PAGE=false turns the
# status page off (404); the App's setup still works.
import calendar, concurrent.futures, hashlib, html, json, os, re, secrets, time, urllib.error, urllib.parse, urllib.request
import boto3
from botocore.config import Config

E = os.environ
CFG = Config(connect_timeout=3, read_timeout=5, retries={"max_attempts": 2})
sm = boto3.client("secretsmanager", config=CFG)
ORG, ENTERPRISE, WEB = E["ORG"], E.get("ENTERPRISE", ""), E["GITHUB_URL"].rstrip("/")
HOST = urllib.parse.urlsplit(WEB).hostname
GHES = HOST != "github.com" and not HOST.endswith(".ghe.com")
API = ("https://api.github.com" if HOST == "github.com" else
       WEB + "/api/v3" if GHES else "https://api." + HOST)
REGION, STACK, ENV = E["AWS_REGION"], E["STACK"], E["ENV"]
PRODUCTS = [p for p in E.get("PRODUCTS", "").replace("+", ",").split(",") if p]
h = lambda v: html.escape(str(v if v is not None else ""), quote=True)
PERMS = {"actions": "write", "administration": "write", "deployments": "read", "members": "read",
         "metadata": "read", "organization_self_hosted_runners": "write"}
# On GHES, checking whether a run built a branch or a tag requires Git
# refs. Contents also covers the workflow's .github/runs-on.yml.
PERMS["contents" if GHES else "single_file"] = "read"
# GitHub sends installation events to every App: an App cannot subscribe to
# them, so they are not in the manifest (webhooks.py accepts them).
EVENTS = ["workflow_job"] if E["WEBHOOK_URL"] else []
PREFIX = "runs-on-%s-" % ENV[:19]
CHECK_TTL = 30
PENDING_TTL = 5
STALE = 15 * 60  # runs-ond writes its status every 5 minutes
APP_PICKUP_TIMEOUT = 120
FIRST_STATUS_TIMEOUT = 180
LICENSE_TIMEOUT = 180
ROLLOUT_TIMEOUT = 300
ROLLOUT_HEALTHY_TIMEOUT = 600
known = {}

# BEGIN AUTO-GENERATED RUNS-ON UI CSS
RUNS_ON_UI_CSS = ":root{color-scheme:light;--ro-mono:\"IBM Plex Mono\",ui-monospace,\"SFMono-Regular\",Menlo,Consolas,\"Liberation Mono\",monospace;--ro-sans:\"IBM Plex Sans\",system-ui,-apple-system,\"Segoe UI\",Roboto,\"Helvetica Neue\",Arial,sans-serif;--ro-ink:#101010;--ro-ink-2:#484848;--ro-faint:#626262;--ro-paper:#ffffff;--ro-paper-2:#f8f8f8;--ro-paper-3:#f1f1f1;--ro-line:#e6e6e6;--ro-line-2:#d4d4d4;--ro-accent:#f0c868;--ro-accent-wash:#fbf2da;--ro-accent-ink:#866610;--ro-green:#2a7640;--ro-red:#b83a2e;--ro-code-bg:#101010;--ro-code-ink:#e8e8e8;--ro-canvas:#ece6da;--ro-grain:url(\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='180' height='180'%3E%3Cfilter id='n'%3E%3CfeTurbulence type='fractalNoise' baseFrequency='.85' numOctaves='2' stitchTiles='stitch'/%3E%3CfeColorMatrix values='0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 -1.1 .62'/%3E%3C/filter%3E%3Crect width='100%25' height='100%25' filter='url(%23n)' opacity='.2'/%3E%3C/svg%3E\");--ro-frame:2px solid var(--ro-ink);--ro-radius:6px;--ro-shadow:6px 6px 0 var(--ro-ink)}.ro-canvas{margin:0;min-height:100vh;background:var(--ro-canvas) var(--ro-grain);color:var(--ro-ink);font-family:var(--ro-sans);line-height:1.6;-webkit-text-size-adjust:100%}.ro-canvas :where(*,*::before,*::after){box-sizing:border-box}.ro-canvas :where(h1,h2,h3){font-family:var(--ro-mono);font-weight:600;letter-spacing:-0.02em;line-height:1.15;color:var(--ro-ink)}.ro-canvas :where(a){color:var(--ro-ink);text-decoration:underline;text-decoration-color:var(--ro-line-2);text-underline-offset:0.2em}.ro-canvas :where(a:hover){text-decoration-color:var(--ro-ink)}.ro-canvas :where(a,button,summary,input,select,textarea,[tabindex]:not([tabindex=\"-1\"])):focus-visible{outline:2px solid var(--ro-ink);outline-offset:2px}.ro-canvas ::selection{background:var(--ro-accent);color:var(--ro-ink)}.ro-wordmark{display:inline-flex;align-items:center;font-family:var(--ro-mono);font-weight:600;font-size:20px;letter-spacing:-0.03em;line-height:1;white-space:nowrap;color:var(--ro-ink);text-decoration:none}.ro-wordmark::after{content:\"\";display:inline-block;width:0.5em;height:1em;margin-left:0.16em;background:var(--ro-accent);animation:ro-blink 1.15s steps(1) infinite}@keyframes ro-blink{50%{opacity:0}}@media (prefers-reduced-motion:reduce){.ro-wordmark::after{animation:none}}.ro-panel{position:relative;background:var(--ro-paper);border:var(--ro-frame);border-radius:var(--ro-radius);box-shadow:var(--ro-shadow)}.ro-label{font-family:var(--ro-mono);font-size:12px;font-weight:500;letter-spacing:0.08em;text-transform:uppercase;color:var(--ro-faint)}.ro-btn{display:inline-flex;align-items:center;justify-content:center;gap:8px;min-height:44px;padding:0 18px;border:2px solid var(--ro-ink);border-radius:3px;background:var(--ro-paper);color:var(--ro-ink);font-family:var(--ro-mono);font-size:15px;font-weight:600;line-height:1.2;text-decoration:none;cursor:pointer;transition:background 0.12s,transform 0.08s,box-shadow 0.08s}.ro-btn:hover{background:var(--ro-paper-2);text-decoration:none;transform:translate(-1px,-1px);box-shadow:3px 3px 0 var(--ro-ink)}.ro-btn:active{transform:translate(1px,1px);box-shadow:none}.ro-btn--primary{min-height:50px;padding:0 26px;background:var(--ro-ink);color:var(--ro-accent);font-size:16px;box-shadow:5px 5px 0 var(--ro-accent)}.ro-btn--primary:hover{background:var(--ro-ink);box-shadow:7px 7px 0 var(--ro-accent)}.ro-btn--primary:active{box-shadow:2px 2px 0 var(--ro-accent)}.ro-btn--sm{min-height:34px;padding:0 12px;border-width:1.5px;font-size:13px}.ro-btn--icon{width:40px;min-height:40px;padding:0;font-size:18px}.ro-stamp{display:inline-block;padding:3px 9px;border:2px solid currentColor;border-radius:4px;outline:1px solid currentColor;outline-offset:2px;background:var(--ro-paper);color:var(--ro-ink);font-family:var(--ro-mono);font-size:12px;font-weight:600;letter-spacing:0.06em;line-height:1.3;text-transform:uppercase;white-space:nowrap;transform:rotate(-2deg);user-select:none}.ro-stamp--ok{color:var(--ro-green)}.ro-stamp--error{color:var(--ro-red)}.ro-stamp--warn{color:var(--ro-accent-ink)}.ro-stamp--accent{background:var(--ro-accent);color:var(--ro-ink)}.ro-code{padding:1px 5px;border:1px solid var(--ro-line-2);border-radius:3px;background:var(--ro-paper-3);font-family:var(--ro-mono);font-size:0.9em;overflow-wrap:anywhere}.ro-pre{margin:0;padding:14px 16px;overflow-x:auto;border-radius:4px;background:var(--ro-code-bg);color:var(--ro-code-ink);font-family:var(--ro-mono);font-size:13px;line-height:1.6}"
# END AUTO-GENERATED RUNS-ON UI CSS
# BEGIN AUTO-GENERATED SETUP PAGE CSS
SETUP_PAGE_CSS = ".page{max-width:920px;margin:0 auto;padding:28px 20px 64px}.top-bar{display:flex;align-items:center;justify-content:space-between;flex-wrap:wrap;gap:12px 24px;margin-bottom:30px}.nav-bar{display:flex;gap:22px}.nav-link{padding:6px 0;font-size:13px;font-weight:600;color:var(--ro-ink-2);text-decoration:none}.nav-link:hover,.nav-active{color:var(--ro-ink)}.nav-active{box-shadow:inset 0 -3px 0 var(--ro-accent)}.card{padding:44px 44px 30px}.card-stamp{position:absolute;top:-15px;right:28px;transform:rotate(3deg)}.title{margin:0 0 14px;font-size:34px;overflow-wrap:anywhere}.lead,.copy,.steps{max-width:680px;margin:0 0 16px;font-size:16px;color:var(--ro-ink-2)}.lead{margin-bottom:24px;font-size:17px}.hint{margin:0;font-size:13px;line-height:1.5;color:var(--ro-faint);overflow-wrap:anywhere}.steps{padding-left:22px}.steps li{margin-bottom:10px;padding-left:4px}.steps strong{color:var(--ro-ink)}.steps .hint{display:block;margin-top:3px}.actions{display:flex;flex-wrap:wrap;gap:12px;margin:28px 0 24px}.section,.notice{margin-top:34px;padding-top:24px;border-top:1px solid var(--ro-line-2)}.notice{padding-top:16px}.section h2{margin:0 0 14px;font-size:18px}.section-header{display:flex;align-items:center;justify-content:space-between;gap:12px;margin-bottom:14px}.section-header h2{margin:0}.section .ro-pre{margin-bottom:14px}.tile{display:flex;align-items:center;gap:12px 16px;padding:12px 14px;border:1px solid var(--ro-line-2);border-radius:4px;background:var(--ro-paper)}.tile-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(230px,1fr));gap:10px;margin:0;padding:0;list-style:none}.tile-body{flex:1;min-width:0}.tile-title{display:block;font-family:var(--ro-mono);font-size:13px;font-weight:600;line-height:1.3;overflow-wrap:anywhere}a.tile{height:100%;text-decoration:none}a.tile:hover{border-color:var(--ro-ink);background:var(--ro-paper-2)}a.tile svg{flex:none;width:18px;height:18px;fill:none;stroke:var(--ro-ink-2);stroke-width:1.4;stroke-linecap:round;stroke-linejoin:round}a.tile .hint{display:block}.app-list{display:grid;gap:12px}.app-card--primary{border-color:var(--ro-accent);background:var(--ro-accent-wash);box-shadow:inset 4px 0 0 var(--ro-accent)}.app-card .tile-title{display:inline;margin-right:10px;font-size:15px}.app-card .hint a{color:inherit;text-decoration:none}.app-card .hint a:hover{text-decoration:underline}.app-list + form .actions,.copy + form .actions{margin:16px 0 0}form + .hint{margin-top:20px}.status-grid{display:grid;grid-template-columns:210px minmax(0,1fr);gap:0 36px;align-items:start}.status-grid>.section{min-width:0}.status-grid .section-header{min-height:40px}.summary{margin:0;font-size:14px}.summary div{margin-bottom:12px}.summary dt{font-size:11px}.summary dd{margin:1px 0 0;overflow-wrap:anywhere}.health-group{margin:14px 0 8px}.health-grid{overflow:hidden;border:2px solid var(--ro-ink);border-radius:4px;background:var(--ro-paper)}.health-item{padding:9px 14px 10px;border-top:1px solid var(--ro-line-2)}.health-item:first-child{border-top:0}.health-item.error{background:color-mix(in srgb,var(--ro-red) 8%,var(--ro-paper));box-shadow:inset 4px 0 0 var(--ro-red)}.health-item.warning{background:var(--ro-accent-wash);box-shadow:inset 4px 0 0 var(--ro-accent)}.health-item.pending{background:var(--ro-paper-2);box-shadow:inset 4px 0 0 var(--ro-line-2)}.ro-stamp--pending{color:var(--ro-ink-2);border-style:dashed;outline-style:dashed}.health-head{display:flex;align-items:center;justify-content:space-between;flex-wrap:wrap;gap:4px 12px}.health-head .tile-title{font-size:14px}.health-item .hint{margin-top:2px;color:var(--ro-ink-2)}.stamp-sm{flex:none;margin:1px 3px 3px 0;padding:1px 6px;font-size:10px}@media (max-width:760px){.status-grid{grid-template-columns:1fr}.summary{display:grid;grid-template-columns:1fr 1fr;gap:0 16px}}@media (max-width:640px){.page{padding:20px 16px 48px}.card{padding:36px 20px 22px}.card-stamp{right:14px}.title{font-size:27px}.app-card{flex-direction:column;align-items:stretch}.actions .ro-btn,.app-card>.ro-btn{flex:1 1 auto}}"
# END AUTO-GENERATED SETUP PAGE CSS


def ts(v):
    if v is None or isinstance(v, bool):
        return None
    if isinstance(v, (int, float)):
        return float(v)
    if hasattr(v, "timestamp"):
        return float(v.timestamp())
    return parse_time(v)

def stored():
    if E.get("SECRET_ARN") and not known:
        item = table_doc("CTL#app")
        app = json.loads(item["doc"]["S"]) if item else {}
        # A marker of another secret (the stack used its own App, then
        # another, then its own again) is not this secret's App.
        if app.get("secret") == E["SECRET_ARN"]:
            known.update(id=app.get("id"), html_url=app.get("html_url"), created=parse_time(app.get("at")))
        else:
            # The controller also picks up the App if the marker write
            # failed. Not kept: the status may be older than the secret.
            gh = (status_doc() or {}).get("github") or {}
            if gh.get("url"):
                return {"html_url": gh["url"]}
    return known


# --- Pages -------------------------------------------------------------------

def page(title, lead, body, status=200, stamp=""):
    doc = ("<!doctype html><html lang=en><head><meta charset=utf-8>"
           "<meta name=viewport content='width=device-width, initial-scale=1'><title>%s</title>"
           "<style>%s%s</style></head><body class=ro-canvas><main class=page><header class=top-bar>"
           "<a class=ro-wordmark href='/' aria-label=RunsOn>runs-on:</a><span class=hint>%s</span></header>"
           "<section class='card ro-panel'>%s<h1 class=title>%s</h1><p class=lead>%s</p>%s</section>"
           "</main></body></html>"
           % (h(title), RUNS_ON_UI_CSS, SETUP_PAGE_CSS, h(STACK), stamp, h(title), h(lead), body))
    return {"statusCode": status, "headers": {
        "content-type": "text/html; charset=utf-8", "cache-control": "no-store",
        "referrer-policy": "no-referrer", "x-frame-options": "DENY", "x-content-type-options": "nosniff",
        "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; img-src data:; form-action %s" % WEB},
        "body": doc}

def stamp(label, tone="accent"):
    return "<span class='ro-stamp ro-stamp--%s card-stamp'>%s</span>" % (tone, h(label))

def problem(title, message, status, restart=True, link=None):
    # link: (label, url) of the page's main action, in place of Start over.
    if link:
        again = "<div class=actions><a class='ro-btn ro-btn--primary' href='%s'>%s</a></div>" % (h(link[1]), h(link[0]))
    else:
        again = "<div class=actions><a class='ro-btn ro-btn--primary' href='/'>Start over</a></div>" if restart else ""
    return page(title, message, again + resources(), status)

def setup_page(domain):
    m = manifest(domain)
    action = "%s/organizations/%s/settings/apps/new" % (WEB, urllib.parse.quote(ORG))
    steps = [
        ("Create the GitHub App.", "RunsOn fills in the settings. Confirm the name "
         "<code class=ro-code>%s</code> on GitHub. The App is private to %s." % (h(m["name"]), h(ORG)), ""),
        ("Install it.", "Pick all repositories, or only those whose jobs run on RunsOn.",
         "With a selection, GitHub sends this stack the events of those repositories only. You can change it later."),
        ("Check the stack.", "GitHub opens the status page after installation.", ""),
    ]
    items = "".join("<li><strong>%s</strong> %s%s</li>" % (head, text, "<span class=hint>%s</span>" % h(hint) if hint else "")
                    for head, text, hint in steps)
    body = ("<ol class=steps>%s</ol><p class=copy>You need to be an owner or a GitHub App manager of %s, signed in to "
            "GitHub in this browser.</p><form method=post action='%s' target='_blank' rel='noopener'>"
            "<input type=hidden name=manifest value='%s'>"
            "<div class=actions><button class='ro-btn ro-btn--primary' type=submit>Create the GitHub App</button></div>"
            "</form><p class=hint>GitHub opens in a new tab. If GitHub can’t find the App Manifest after verifying "
            "your identity, return to this tab and click the button again.</p>"
            "<p class=hint>RunsOn is not affiliated with GitHub.</p>%s"
            % (items, h(ORG), h(action), h(json.dumps(m)), resources()))
    return page("Set up RunsOn", "Connect the stack %s to the %s GitHub organization in three steps." % (STACK, ORG),
                body, stamp=stamp("Step 1 of 3"))

def needs_install(app, st):
    gh = (st or {}).get("github") or {}
    return bool(app and gh and not gh.get("error") and not gh.get("org_installed"))

def starting(items):
    return any(c["tone"] == "pending" and not c.get("first_job") for c in items)

def status_page(app, just_installed=False):
    items, st, age, ttl = health(app)
    gh = (st or {}).get("github") or {}
    installing = needs_install(app, st)
    action = badge = ""
    if installing and just_installed:
        verifying = check("GitHub App", "pending", "Checking %s installation on %s" % (gh.get("app") or "the App", ORG))
        items = [verifying if c["name"] == "GitHub App" else c for c in items]
        title = "Verifying GitHub App installation"
        lead = "The controller is checking the installation on %s. Refresh this page in a moment." % ORG
        action = "<div class=actions><a class='ro-btn ro-btn--primary' href='/'>Check status</a></div>"
        badge = stamp("In progress", "pending")
    elif installing:
        url = (gh.get("url") or app.get("html_url") or "") + "/installations/new"
        title = "Install the GitHub App"
        lead = "Install the App on %s so the stack can receive jobs." % ORG
        action = "<div class=actions><a class='ro-btn ro-btn--primary' href='%s'>Install on GitHub</a></div>" % h(url)
        badge = stamp("Step 2 of 3")
    elif any(c["tone"] == "error" for c in items):
        title, lead = "RunsOn needs attention", "Fix the errors below, then refresh this page."
    elif starting(items):
        title = "RunsOn is starting"
        lead = "The stack is finishing startup. Please refresh this page in a moment."
    else:
        title = "RunsOn is ready"
        lead = "Your stack can receive GitHub Actions jobs." if "github" in PRODUCTS else "Your stack is ready to use."
        if any(c.get("first_job") for c in items) and "github" in PRODUCTS:
            action = "<div class=actions><a class='ro-btn ro-btn--primary' href='#first-job'>See the first job example</a></div>"
    body = action + overview(items, age, st, ttl)
    if not installing:
        body += first_job()
    warnings = [c for c in items if c["tone"] == "warning"]
    if warnings:
        body += "<section class=section><h2>Recommendations</h2>%s</section>" % check_grid(warnings)
    return page(title, lead, body + troubleshooting(app, st) + resources(), stamp=badge)

TONES = {
    "error": ("error", "action needed"),
    "warning": ("warn", "warning"),
    "pending": ("pending", "in progress"),
    "ok": ("ok", "passing"),
}

def check_grid(items):
    def item(c):
        tone, label = TONES[c["tone"]]
        # One line of links, never instructions: the docs hold those.
        links = []
        if c.get("help") and c["tone"] in ("error", "warning"):
            links.append("<a href='%s'>How to fix</a>" % h(help_url(c["help"])))
        if c.get("url"):
            links.append("<a href='%s'>%s</a>" % (h(c["url"]), h(c.get("link") or "Learn more")))
        extra = "<p class=hint>%s</p>" % " &middot; ".join(links) if links else ""
        return ("<article class='health-item %s'><div class=health-head><strong class=tile-title>%s</strong>"
                "<span class='ro-stamp stamp-sm ro-stamp--%s'>%s</span></div><p class=hint>%s</p>%s</article>"
                % ({"ok": "", "pending": "pending", "warning": "warning", "error": "error"}[c["tone"]], h(c["name"]), tone, label, h(c["message"]), extra))
    return "<div class=health-grid>%s</div>" % "".join(item(c) for c in items)

def overview(items, age, st, ttl=CHECK_TTL):
    def group(label, tone):
        matches = [c for c in items if c["tone"] == tone]
        if not matches:
            return ""
        return "<p class='health-group ro-label'>%s &middot; %d</p>%s" % (label, len(matches), check_grid(matches))
    seconds = int(age)
    checks = ("<section class='health section'><div class=section-header><h2>Health checks</h2>"
              "<a class='ro-btn ro-btn--icon' href='/' title='Check again' aria-label='Check again'>&#8635;</a></div>"
              "<p class=hint>Checked %s. Results are kept %d seconds, so a fix can take that long to show.</p>%s%s%s</section>"
              % ("just now" if seconds < 2 else "%d s ago" % seconds, ttl,
                 group("Needs action", "error"), group("In progress", "pending"), group("Passing", "ok")))
    return "<div class=status-grid>%s%s</div>" % (summary(st), checks)

def summary(st):
    gh_label = ("%s on %s" % (ORG, HOST) if ORG else
                "enterprise %s on %s" % (ENTERPRISE, HOST) if ENTERPRISE else HOST)
    rows = [("Version", (st or {}).get("version", "")),
            ("Environment", "production (default)" if ENV == "production" else "%s (label env=%s)" % (ENV, ENV)),
            ("Region", REGION),
            ("Products", ", ".join(PRODUCTS)),
            ("GitHub", gh_label),
            ("Deployed with", E.get("DEPLOYED_WITH", ""))]
    items = "".join("<div><dt class=ro-label>%s</dt><dd>%s</dd></div>" % (h(k), h(v)) for k, v in rows if v)
    return "<section class=section><div class=section-header><h2>Stack</h2></div><dl class=summary>%s</dl></section>" % items

DOCS = "https://runs-on.com/v4/docs/"
HELP = "https://runs-on.com/v4/help/"

def first_job():
    if "github" not in PRODUCTS:
        return ""
    if not ORG and ENTERPRISE:
        yaml = ("jobs:\n  build:\n    runs-on: runs-on/fleet=default/env=%s\n"
                "    steps:\n      - run: echo \"Hello from RunsOn\"" % ENV)
        return ("<section class=section id=first-job><h2>Run your first job</h2><p class=copy>Configure a fleet in "
                "<code class=ro-code>config/stack.yml</code> and set its <code class=ro-code>runs-on</code> "
                "label on a workflow job, then push.</p><pre class=ro-pre>%s</pre>"
                f"<p class=copy><a href='{DOCS}runners/labels/'>Every runner label</a></p></section>"
                % h(yaml))
    env = "" if ENV == "production" else "/env=" + ENV
    yaml = ("jobs:\n  build:\n    runs-on: runs-on=${{ github.run_id }}/runner=2cpu-linux-x64%s\n"
            "    steps:\n      - run: echo \"Hello from RunsOn\"" % env)
    return ("<section class=section id=first-job><h2>Run your first job</h2><p class=copy>Set this <code class=ro-code>runs-on</code> "
            "label on a job of a repository the App is installed on, then push.</p><pre class=ro-pre>%s</pre>"
            "<p class=copy>If the job stays queued, let repositories use self-hosted runners in <a href='%s'>the "
            f"organization's Actions settings</a>. <a href='{DOCS}runners/labels/'>Every runner label</a></p></section>"
            % (h(yaml), h("%s/organizations/%s/settings/actions" % (WEB, urllib.parse.quote(ORG)))))

ICONS = {
    "chart": "M2 14V8M6 14V3M10 14V6M14 14v-4", "lines": "M3 4h10M3 8h10M3 12h6",
    "box": "M2.5 5 8 2l5.5 3v6L8 14l-5.5-3zM2.5 5 8 8l5.5-3M8 8v6", "queue": "M2 3.5h12v3.5H2zM2 9h12v3.5H2z",
    "layers": "M8 2 2 5l6 3 6-3zM2 8l6 3 6-3M2 11l6 3 6-3", "gauge": "M2.5 12a5.5 5.5 0 1 1 11 0M8 12l3-4.5",
    "send": "M2 8h9M8 4.5 11.5 8 8 11.5M14 3v10", "sliders": "M2 5h12M2 11h12M6 3v4M10 9v4",
    "book": "M3 2.5h8a2 2 0 0 1 2 2v9H5a2 2 0 0 1-2-2zM3 11.5a2 2 0 0 1 2-2h8",
}

def tiles(links):
    return "<ul class=tile-grid>%s</ul>" % "".join(
        "<li><a class=tile href='%s'><svg viewBox='0 0 16 16' aria-hidden=true><path d='%s'/></svg><span class=tile-body>"
        "<strong class=tile-title>%s</strong><span class=hint>%s</span></span></a></li>" % (h(href), ICONS[icon], h(label), h(where))
        for href, label, where, icon in links)

def console():
    if REGION.startswith("cn-"):
        return "https://console.amazonaws.cn"
    if REGION.startswith("us-gov-"):
        return "https://console.amazonaws-us-gov.com"
    return "https://%s.console.aws.amazon.com" % REGION

def troubleshooting(app, st):
    base, r = console(), REGION
    links = []
    if E.get("DASHBOARD"):
        links.append(("%s/cloudwatch/home?region=%s#dashboards/dashboard/%s" % (base, r, urllib.parse.quote(E["DASHBOARD"])),
                      "Stack dashboard", "CloudWatch", "chart"))
    links.append(("%s/cloudwatch/home?region=%s#alarmsV2:?search=%s" % (base, r, urllib.parse.quote(STACK + "-")),
                  "Stack alarms", "CloudWatch", "gauge"))
    if E.get("CONTROLLER_LOGS"):
        links.append(("%s/cloudwatch/home?region=%s#logsV2:log-groups/log-group/%s" % (base, r, E["CONTROLLER_LOGS"].replace("/", "$252F")),
                      "Controller logs", "CloudWatch Logs", "lines"))
    links.append(("%s/ecs/v2/clusters/%s/services/controller/health?region=%s" % (base, urllib.parse.quote(STACK), r),
                  "Controller service", "ECS", "box"))
    links.append(("%s/sqs/v3/home?region=%s#/queues" % (base, r), "Event queues", "SQS", "queue"))
    if E.get("DEPLOYED_WITH") == "CloudFormation":
        links.append(("%s/cloudformation/home?region=%s#/stacks?filteringText=%s" % (base, r, urllib.parse.quote(STACK)),
                      "Stack events", "CloudFormation", "layers"))
    links.append(("%s/servicequotas/home/services/ec2/quotas?region=%s" % (base, r), "EC2 quotas", "Service Quotas", "gauge"))
    slug = ((((st or {}).get("github") or {}).get("url")) or app.get("html_url") or "").rstrip("/").rsplit("/", 1)[-1]
    if slug and EVENTS:
        links.append(("%s/organizations/%s/settings/apps/%s/advanced" % (WEB, urllib.parse.quote(ORG), urllib.parse.quote(slug)),
                      "Webhook deliveries", "GitHub App settings", "send"))
    if ORG:
        links.append(("%s/organizations/%s/settings/actions" % (WEB, urllib.parse.quote(ORG)), "Actions settings", "GitHub organization", "sliders"))
    links.append((DOCS + "maintenance/troubleshooting/", "Troubleshooting guide", "runs-on.com", "book"))
    commands = "\n".join(["# AWS credentials for the account this stack runs in",
                          "export AWS_PROFILE=your-aws-admin-profile AWS_REGION=%s" % REGION,
                          "# Check the stack and export its logs",
                          roc("stack doctor"),
                          "# Everything about one job, from its GitHub URL",
                          roc("logs %s/OWNER/REPO/actions/runs/RUN/job/JOB" % WEB)])
    return ("<section class=section><h2>Troubleshooting</h2><p class=copy>These links need you signed in to AWS or GitHub. "
            f"With the <a href='{DOCS}maintenance/troubleshooting/cli/'>roc CLI</a>:</p>"
            "<pre class=ro-pre>%s</pre>%s</section>" % (h(commands), tiles(links)))

def resources():
    return "<section class=section><h2>Resources</h2>%s</section>" % tiles([
        (DOCS, "Documentation", "runs-on.com", "book"),
        ("https://github.com/runs-on/runs-on", "GitHub project", "Issues and discussions", "box"),
        ("https://github.com/runs-on/runs-on/releases", "Latest releases", "Changelog", "layers"),
        ("https://runs-on.com/pricing/", "Pricing and license", "runs-on.com", "sliders")])


# --- Health checks -------------------------------------------------------------

def ago(seconds):
    m = round(seconds / 60)
    if m < 1:
        return "just now"
    if m < 90:
        return "%d min ago" % m
    hours = round(m / 60)
    return "%d h ago" % hours if hours < 48 else "%d days ago" % round(hours / 24)

# A roc command for this stack. roc's defaults are the stack named runs-on
# and the reader's own AWS region, so a command copied from this page names
# both: every roc command it shows goes through here.
def roc(args):
    return "roc %s --stack %s --region %s" % (args, STACK, REGION)

def check(name, tone, message, help=None, **kw):
    # A help code links the check to its instructions.
    assert help is None or help in HELP_CODES, help
    return dict(name=name, tone=tone, message=message, help=help, **kw)

# runs-on.com/v4/help/<code>/ redirects to the instructions for a check.
# Keep codes stable within a major version. Update the targets in the
# site's src/data/help-links.json when a section moves.
ALARMS = frozenset((
    "controller-down", "jobs-waiting", "launch-failing", "spot-quota", "github-pushback", "aws-throttled",
    "webhooks-refused", "dead-letters", "invariants", "license-invalid"))
HELP_CODES = frozenset((
    "controller-missing", "controller-maintenance", "controller-rollout-failed", "controller-crash-loop",
    "controller-slow-start", "controller-no-lease", "controller-slow-rollout",
    "app-not-reported", "app-missing", "app-not-taken", "app-unusable", "app-runners-permission",
    "app-unexpected-installs", "enterprise-pat-missing",
    "webhooks-unread", "webhooks-elsewhere", "webhooks-403", "webhooks-unreachable", "webhooks-failing",
    "license-invalid", "license-unchecked", "config-refused", "pools-failing", "pools-broken",
    "launches-refused", "launches-no-boot", "launches-hosts-full", "launches-at-max",
    "alarms-off", "quotas-low", "service-roles-missing", "cost-tag-unlisted", "cost-tag-denied",
    "cost-tag-unchecked", "efs-policy-open", "notifications-none", "notifications-unconfirmed",
    "stack-install", "stack-enterprise", "stack-private", "stack-hosts", "stack-ecr", "stack-otel",
    "status-check-failed")) | {"alarm-" + a for a in ALARMS}

def help_url(code):
    return HELP + code + "/"

def parse_time(s):  # RFC 3339 in UTC, as runs-ond writes it
    try:
        return calendar.timegm(time.strptime(s[:19], "%Y-%m-%dT%H:%M:%S"))
    except (TypeError, ValueError):
        return None

def table_doc(pk):
    out = boto3.client("dynamodb", config=CFG).get_item(TableName=E["TABLE"], Key={"pk": {"S": pk}}, ConsistentRead=True)
    return out.get("Item")

def controller(now):
    out = boto3.client("ecs", config=CFG).describe_services(cluster=STACK, services=["controller"])
    svc = next(iter(out.get("services") or []), None)
    name = "Controller"
    if not svc or svc.get("status") != "ACTIVE":
        return check(name, "error", "The controller service was not found", help="controller-missing"), None
    running, desired = svc.get("runningCount", 0), svc.get("desiredCount", 0)
    primary = next((d for d in svc.get("deployments") or [] if d.get("status") == "PRIMARY"), {})
    rollout, failed = primary.get("rolloutState"), primary.get("failedTasks", 0)
    created = ts(primary.get("createdAt")) or ts(svc.get("createdAt"))
    svc_age = max(0.0, now - created) if created is not None else None
    if desired == 0:
        return check(name, "error", "Maintenance mode: the controller is stopped, so no job runs", help="controller-maintenance"), svc_age
    if rollout == "FAILED":
        return check(name, "error", "The latest deployment failed (%d of %d running)" % (running, desired), help="controller-rollout-failed"), svc_age
    if running < desired and failed:
        # It exits at start: a setting it refuses, most often, which only
        # its log names (the page is public).
        return check(name, "error", "The controller stops as it starts (%d time%s so far), so no job runs" % (failed, "" if failed == 1 else "s"),
                     help="controller-crash-loop"), svc_age
    starting_up = svc_age is None or svc_age < ROLLOUT_TIMEOUT
    if running < desired and (not running or starting_up):
        tone = "pending" if starting_up else "error"
        return check(name, tone, "Starting: %d of %d running" % (running, desired), help="controller-slow-start"), svc_age
    lease = table_doc("CTL#lease") or {}
    until = int((lease.get("until") or {}).get("N", "0")) / 1000
    if until < now:
        if rollout == "IN_PROGRESS" and starting_up:
            return check(name, "pending", "Starting: waiting for the controller to take the stack's lease"), svc_age
        return check(name, "error", "Running, but no controller holds the stack's lease, so no job runs", help="controller-no-lease"), svc_age
    if running < desired:
        return check(name, "warning", "%d of %d running" % (running, desired), help="controller-slow-start"), svc_age
    if rollout == "IN_PROGRESS":
        tone = "pending" if svc_age is None or svc_age < ROLLOUT_HEALTHY_TIMEOUT else "warning"
        return check(name, tone, "A deployment is rolling out", help="controller-slow-rollout"), svc_age
    return check(name, "ok", "Running"), svc_age

# Why launches wait (sandbox.Waiting), by reason: what the page says, and
# the help link of what to do about it. The controller writes CTL#waiting every 30 s while
# any group's launches are held back; an older row is a stopped
# controller's, which the Controller check reports. The page is public: of
# EC2's refusal it shows the class and the error code, never the message,
# which can name the account (roc info JOB_URL shows it whole).
WAITING = {
    "launch_backoff": ("retried after EC2 refused them", "launches-refused"),
    "boot_backoff": ("paused after instances that did not boot", "launches-no-boot"),
    "hosts_full": ("waiting for a free host", "launches-hosts-full"),
    "group_max": ("held by a pool's or the sandbox API's own max", "launches-at-max"),
}

def refusal(detail):  # "capacity: InsufficientInstanceCapacity: We currently…" → "capacity, InsufficientInstanceCapacity"
    m = re.match(r"(\w+)(?:: (\w+)(?=:))?", detail)
    return ", ".join(t for t in m.groups() if t) if m else ""

def launches(now):
    item = table_doc("CTL#waiting")
    w = json.loads(item["doc"]["S"]) if item else {}
    at = parse_time(w.get("at"))
    groups = (w.get("groups") or {}) if at is not None and now - at <= 120 else {}
    by, detail = {}, ""
    for g in groups.values():
        by[g.get("reason")] = by.get(g.get("reason"), 0) + int(g.get("held") or 0)
        detail = detail or refusal(g.get("detail") or "")
    held = sum(by.values())
    if not held:
        return check("Launches", "ok", "No launch is held back")
    order = sorted(by, key=lambda r: -by[r])
    said = "; ".join("%d %s" % (by[r], WAITING.get(r, (r,))[0]) for r in order)
    if detail:
        said += " (last refusal: %s)" % detail.rstrip(".")
    return check("Launches", "warning", "%d sandbox%s waiting to launch: %s" % (held, "" if held == 1 else "es", said),
                 help=WAITING.get(order[0], ("", None))[1])

# The GitHub fleets in the book the controller publishes every 30 s
# (CTL#fleets, cmd/runs-ond/pools.go). The page is public: it counts, and
# names no fleet or owner.
def pools(now):
    item = table_doc("CTL#fleets")
    d = json.loads(item["doc"]["S"]) if item else {}
    at = parse_time(d.get("at"))
    by = {}
    for p in (d.get("fleets") or []) if at is not None and now - at <= 120 else []:
        if p.get("product") != "github":
            continue
        state, since = p.get("state"), parse_time(p.get("since"))
        if state == "failing" and since is not None and now - since < 120:
            state = "starting"  # a session GitHub closed is opened again within seconds
        by[state] = by.get(state, 0) + 1
    n = sum(v for k, v in by.items() if k != "retired")
    if not n:
        return []
    s = lambda k: "%d pool%s" % (by[k], "" if by[k] == 1 else "s")
    if by.get("failing"):
        return [check("Pools", "error", "%s of %d cannot listen for jobs on GitHub: their jobs wait" % (s("failing"), n),
                      help="pools-failing")]
    if by.get("broken"):
        return [check("Pools", "error", "%s of %d cannot be resolved: no runner serves it, and its jobs wait" % (s("broken"), n),
                      help="pools-broken")]
    if by.get("starting"):  # the stack is not ready while a pool starts
        return [check("Pools", "pending", "%d of %d pools listen for jobs; %s starting" % (by.get("listening", 0), n, s("starting")))]
    return [check("Pools", "ok", "%s listen%s for jobs" % (s("listening"), "s" if n == 1 else ""))]

def status_doc():
    item = table_doc("CTL#status")
    return json.loads(item["doc"]["S"]) if item else None

def github_checks(st, now, app, svc_age=None):
    if "github" not in PRODUCTS and not (st or {}).get("github"):
        return []
    if st is None:
        tone = "pending" if svc_age is None or svc_age < FIRST_STATUS_TIMEOUT else "error"
        return [check("GitHub App", tone, "The controller has not reported yet", help="app-not-reported")]
    at = parse_time(st.get("at"))
    old = at is not None and now - at > STALE
    gh = st.get("github")
    if ENTERPRISE and not ORG and not E.get("SECRET_ARN") and not (gh and (gh.get("app") or gh.get("error"))):
        if gh and gh.get("enterprise_pat_set"):
            return [check("GitHub Enterprise", "warning" if old else "ok",
                          "Enterprise PAT is configured for %s%s" % (ENTERPRISE, " (reported %s)" % ago(now - at) if old else ""))]
        return [check("GitHub Enterprise", "error", "Enterprise PAT is not set for %s" % ENTERPRISE, help="enterprise-pat-missing")]
    if not gh:
        if E.get("SECRET_ARN") and not app:
            return []  # the setup page asks for the App
        if app:  # made from this page: the controller attaches it in place
            if app.get("created") is None or now - app["created"] < APP_PICKUP_TIMEOUT:
                return [check("GitHub App", "pending", "The App is created: the controller takes it up")]
            return [check("GitHub App", "error", "The App is created, but the controller has not reported it yet", help="app-not-taken")]
        return [check("GitHub App", "error", "The controller has no GitHub App", help="app-missing")]
    out = []
    note = " (reported %s)" % ago(now - at) if old else ""
    if gh.get("error"):
        out.append(check("GitHub App", "error", "The controller cannot use the App: %s%s" % (gh["error"], note), help="app-unusable"))
    elif not ORG:  # the stack serves the owners its config names
        n, name = gh.get("installations", 0), gh.get("app") or "The App"
        if n:
            out.append(check("GitHub App", "warning" if old else "ok", "%s is installed on %d account%s%s" % (
                name, n, "" if n == 1 else "s", note)))
        else:
            out.append(check("GitHub App", "error", "%s is not installed on any account%s" % (name, note),
                             url=(gh.get("url") or "") + "/installations/new", link="Install it"))
    elif not gh.get("org_installed"):
        out.append(check("GitHub App", "error", "%s is not installed on %s%s" % (gh.get("app") or "The App", ORG, note),
                         url=(gh.get("url") or "") + "/installations/new", link="Install it"))
    else:
        n = gh.get("installations", 0)
        out.append(check("GitHub App", "warning" if old else "ok", "%s is installed on %s%s%s" % (
            gh.get("app") or "The App", ORG, " and %d other account%s" % (n - 1, "" if n == 2 else "s") if n > 1 else "", note)))
    if "organization_self_hosted_runners" in (gh.get("missing_permissions") or []):
        # gh["url"] is the App's public page; its settings are under its owner.
        slug = (gh.get("url") or "").rstrip("/").rsplit("/", 1)[-1]
        settings = ("%s/organizations/%s/settings/apps/%s/permissions" % (WEB, urllib.parse.quote(ORG), urllib.parse.quote(slug))
                    if ORG and slug else gh.get("url") or "")
        out.append(check("GitHub App permissions", "warning",
                         "The App is missing Organization > Self-hosted runners (Read and write), required for organization fleets",
                         help="app-runners-permission", url=settings, link="Open App settings"))
    if u := gh.get("unexpected_installations", 0):
        out.append(check("GitHub App installations", "error",
                         "%s is installed on %d unexpected account%s%s" % (gh.get("app") or "The App", u, "" if u == 1 else "s", note),
                         help="app-unexpected-installs"))
    w = gh.get("webhooks")
    if w is not None:
        out.append(webhooks(w, now))
    return out

def webhook_help(code):
    if code == 403:
        return "webhooks-403"  # most often the stack's WAF
    if code == 0 or code >= 500:
        return "webhooks-unreachable"
    return "webhooks-failing"

def webhooks(w, now):
    name = "GitHub webhooks"
    if w.get("error"):
        return check(name, "warning", "The controller could not read the App's deliveries: %s" % w["error"], help="webhooks-unread")
    if w.get("elsewhere"):
        return check(name, "error", "GitHub sends the App's webhooks to another URL than this stack's: jobs start only when the controller finds them, minutes late",
                     help="webhooks-elsewhere")
    n, failed = w.get("deliveries", 0), w.get("failed", 0)
    if n == 0:
        return check(name, "pending", "GitHub has not sent a webhook yet: it does once a job with a RunsOn label is queued", first_job=True)
    at = parse_time(w.get("latest_at"))
    when = ago(now - at) if at else "recently"
    if failed == 0:
        return check(name, "ok", "The last %d deliveries succeeded (the latest %s)" % (n, when))
    latest_ok = 200 <= w.get("latest_code", 0) < 400
    if not latest_ok:
        return check(name, "error", "The latest delivery failed (HTTP %d, %s): %d of the last %d failed"
                     % (w.get("latest_code", 0), when, failed, n), help=webhook_help(w.get("latest_code", 0)))
    return check(name, "warning", "%d of the last %d deliveries failed (the latest failure HTTP %d); the latest succeeded %s"
                 % (failed, n, w.get("failed_code", 0), when), help=webhook_help(w.get("failed_code", 0)))

def license_check(st, now=None):
    lic = (st or {}).get("license")
    if not lic:
        return []
    name = "License"
    if lic.get("state") == "valid":
        return [check(name, "ok", "Valid")]
    if lic.get("state") == "invalid":
        return [check(name, "error", "Invalid: %s" % ("; ".join(lic.get("errors") or []) or "no reason given"),
                      help="license-invalid", url="https://runs-on.com/pricing/", link="Get a license")]
    if now is None:
        now = time.time()
    started = parse_time((st or {}).get("started_at"))
    if started is not None and now - started >= LICENSE_TIMEOUT:
        return [check(name, "warning", "Could not be checked yet", help="license-unchecked")]
    return [check(name, "pending", "Not checked yet")]

# A config the controller would not start with (inputs.go): it keeps
# running on the previous one. The page is public: the error, which may
# quote the config, stays in the controller's log.
def config_check(st):
    if not (st or {}).get("refused"):
        return []
    return [check("Config", "error", "The config was changed and the controller refuses it: it still runs on the previous one",
                  help="config-refused")]

def alarms():
    cw = boto3.client("cloudwatch", config=CFG)
    found = []
    for p in cw.get_paginator("describe_alarms").paginate(AlarmNamePrefix=STACK + "-", AlarmTypes=["MetricAlarm", "CompositeAlarm"]):
        found += p.get("MetricAlarms", []) + p.get("CompositeAlarms", [])
    all_firing = [a for a in found if a.get("StateValue") == "ALARM"]
    firing = [a for a in all_firing if a["AlarmName"][len(STACK) + 1:] != "license-invalid"]
    out = []
    for a in firing:
        alarm = a["AlarmName"][len(STACK) + 1:]
        since = str(a.get("StateTransitionedTimestamp") or a.get("StateUpdatedTimestamp") or "")[:16].replace("T", " ")
        out.append(check("Alarm: " + alarm, "error", "Firing since %s UTC" % since if since else "Firing",
                         help="alarm-" + alarm if alarm in ALARMS else None))
    if not out:
        if not found:
            out.append(check("Alarms", "warning", "The stack has no alarms", help="alarms-off"))
        elif all_firing:
            out.append(check("Alarms", "ok", "None of the stack's other alarms is firing"))
        else:
            out.append(check("Alarms", "ok", "None of the stack's %d alarms is firing" % len(found)))
    return out

QUOTAS = (("L-34B43A08", "Spot"), ("L-1216C47A", "On-Demand"))
LOW_QUOTA = 32

def quotas():
    sq = boto3.client("service-quotas", config=CFG)
    values = []
    for code, label in QUOTAS:
        try:
            values.append((label, int(sq.get_service_quota(ServiceCode="ec2", QuotaCode=code)["Quota"]["Value"])))
        except Exception:
            values.append((label, None))
    known_ = [(l, v) for l, v in values if v is not None]
    name = "EC2 vCPU quotas"
    if not known_:
        return check(name, "warning", "The EC2 quotas could not be read", help="status-check-failed")
    msg = ", ".join("%s: %d vCPUs" % lv for lv in known_)
    low = [l for l, v in known_ if v < LOW_QUOTA]
    unread = [l for l, v in values if v is None]
    if unread:
        msg += "; the %s quota could not be read" % " and ".join(unread)
    if low:
        return check(name, "warning", msg + ": %s jobs wait once that many vCPUs run" % " and ".join(low), help="quotas-low")
    return check(name, "warning" if unread else "ok", msg, help="status-check-failed" if unread else None)

# The account's service-linked roles that the stack's AWS side needs, as
# (service, role, what fails without it, tone): runs-ond makes them at start
# (serviceroles.go). The Auto Scaling one serves an Auto Scaling group of hosts
# only, which a BYOC stack may not have. The page is public: it writes nothing.
SERVICE_ROLES = [("spot.amazonaws.com", "AWSServiceRoleForEC2Spot", "Spot instances cannot launch", "error")]
if E.get("BYOC") == "true":
    SERVICE_ROLES.append(("rolesanywhere.amazonaws.com", "AWSServiceRoleForRolesAnywhere", "no host can enroll", "error"))
    SERVICE_ROLES.append(("autoscaling.amazonaws.com", "AWSServiceRoleForAutoScaling", "an Auto Scaling group of hosts cannot launch", "warning"))

def both(names):
    return " and ".join([", ".join(names[:-1]), names[-1]] if len(names) > 1 else names)

def service_roles():
    iam = boto3.client("iam", config=CFG)
    name, missing, unknown = "Service-linked roles", [], []
    for service, role, without, tone in SERVICE_ROLES:
        try:
            iam.get_role(RoleName=role)
        except iam.exceptions.NoSuchEntityException:
            missing.append((service, role, without, tone))
        except Exception:
            unknown.append(role)
    if missing:
        return check(name, "error" if any(m[3] == "error" for m in missing) else "warning",
                     "; ".join("%s is missing: %s" % (role, without) for _, role, without, _ in missing),
                     help="service-roles-missing")
    if unknown:
        return check(name, "warning", "%s could not be checked" % both(unknown), help="status-check-failed")
    return check(name, "ok", "%s exist%s" % (both([r[1] for r in SERVICE_ROLES]), "s" if len(SERVICE_ROLES) == 1 else ""))

# The cost allocation tag (COST_TAG), which runs-ond keeps active (costs.go)
# and reports on the status: Cost Explorer, the budget and the cost reports
# count nothing of the stack while it is inactive.
def cost_tag_check(st, now):
    key, c = E.get("COST_TAG"), (st or {}).get("cost_tag")
    at = parse_time((st or {}).get("at"))
    if not key or not c or c.get("key") != key or at is None or now - at > STALE:
        return []  # none, not looked at yet, or a stopped controller's: the Controller check says so
    name, looked, tag = "Cost allocation tag", parse_time(c.get("at")), '"%s"' % key
    when = ago(now - looked) if looked is not None else "lately"
    state = c.get("state")
    if state == "active":
        return [check(name, "ok", "%s is active in Billing (checked %s; Billing counts by a newly active tag within 24 hours)" % (tag, when))]
    if state == "unlisted":
        return [check(name, "warning", "Billing does not list %s yet, so it is inactive" % tag, help="cost-tag-unlisted")]
    if state == "denied":
        return [check(name, "warning", "The account may not activate %s, and Cost Explorer counts no cost by it yet" % tag,
                      help="cost-tag-denied")]
    return [check(name, "warning", "%s could not be checked (%s, %s)" % (tag, c.get("code") or "no reason given", when),
                  help="cost-tag-unchecked")]

# The stack's EFS file system (EFS), whose policy the stack sets: without
# one, any client that reaches a mount target mounts all of it, without IAM.

def lets_anyone(s):  # an Allow to every principal, anonymous clients included
    if s.get("Effect") != "Allow":
        return False
    if "NotPrincipal" in s:
        return True
    p = s.get("Principal")
    aws = p.get("AWS") if isinstance(p, dict) else None
    return p == "*" or aws == "*" or (isinstance(aws, list) and "*" in aws)

def efs_policy():
    name = "EFS file system policy"
    efs = boto3.client("efs", config=CFG)
    try:
        doc = json.loads(efs.describe_file_system_policy(FileSystemId=E["EFS"])["Policy"])
    except efs.exceptions.PolicyNotFound:
        return check(name, "error", "The file system has no policy: any client that reaches a mount target mounts all of it, without IAM",
                     help="efs-policy-open")
    st = doc.get("Statement") or []
    if any(lets_anyone(s) for s in (st if isinstance(st, list) else [st])):
        return check(name, "error", "The file system's policy lets clients without IAM mount it", help="efs-policy-open")
    return check(name, "ok", "Mounts need IAM and TLS: each product mounts its own directory alone")

def notifications():
    name, slack = "Alarm notifications", E.get("SLACK") == "true"
    emails = []
    if E.get("TOPIC"):
        sns = boto3.client("sns", config=CFG)
        for p in sns.get_paginator("list_subscriptions_by_topic").paginate(TopicArn=E["TOPIC"]):
            emails += [s for s in p.get("Subscriptions", []) if s.get("Protocol") == "email"]
    confirmed = [s for s in emails if s.get("SubscriptionArn", "").startswith("arn:")]
    to = (["email"] if confirmed else []) + (["Slack"] if slack else [])
    if emails and not confirmed:
        return check(name, "warning", "The email subscription waits for its confirmation: click the link in the email from AWS Notifications",
                     help="notifications-unconfirmed")
    if to:
        return check(name, "ok", "Sent to %s" % " and ".join(to))
    return check(name, "warning", "Nobody gets the stack's alarms", help="notifications-none")

fast_cache = {}
slow_cache = {}

def health(app):
    """The checks, the controller's status, their age in seconds, and cache TTL."""
    now = time.time()
    cached_ttl = fast_cache.get("ttl", CHECK_TTL)
    if fast_cache.get("at", 0) > now - cached_ttl and fast_cache.get("app") == app.get("id"):
        return fast_cache["items"], fast_cache["status"], now - fast_cache["at"], cached_ttl
    jobs = {"controller": lambda: controller(now), "status": status_doc, "launches": lambda: launches(now),
            "pools": lambda: pools(now)}
    slow_jobs = {"alarms": alarms, "quotas": quotas, "roles": service_roles, "notifications": notifications}
    if E.get("EFS"):
        slow_jobs["efs"] = efs_policy
    need_slow = slow_cache.get("at", 0) <= now - CHECK_TTL
    if need_slow:
        jobs.update(slow_jobs)
    res, failed = {}, set()
    with concurrent.futures.ThreadPoolExecutor(len(jobs)) as ex:
        futures = {ex.submit(f): k for k, f in jobs.items()}
        for f in concurrent.futures.as_completed(futures):
            k = futures[f]
            try:
                res[k] = f.result()
            except Exception as e:  # one check failing never hides the others
                print("check %s: %s: %s" % (k, type(e).__name__, e))
                failed.add(k)
    def unknown(name, tone="warning"):
        return [check(name, tone, "Could not be checked: the page's logs say why", help="status-check-failed")]
    if need_slow:
        slow_meta = (("alarms", "Alarms", True), ("quotas", "EC2 vCPU quotas", False),
                     ("roles", "Service-linked roles", False), ("notifications", "Alarm notifications", False),
                     ("efs", "EFS file system policy", False))
        slow_res = {k: (unknown(nm) if k in failed else (list(res[k]) if as_list else [res[k]]))
                    for k, nm, as_list in slow_meta if k in slow_jobs}
        slow_cache.update(at=now, results=slow_res)
    else:
        slow_res = slow_cache.get("results") or {}
    st = None if "status" in failed else res.get("status")
    if "controller" in failed:
        ctrl_items, svc_age = unknown("Controller", "error"), None
    else:
        ctrl_item, svc_age = res["controller"]
        ctrl_items = [ctrl_item]
    gh_items = unknown("Controller status", "error") if "status" in failed else github_checks(st, now, app, svc_age=svc_age)
    pick = lambda k, name, f=lambda r: [r]: unknown(name) if k in failed else f(res[k])
    items = (ctrl_items + gh_items
             + license_check(st, now) + config_check(st) + pick("pools", "Pools", list) + pick("launches", "Launches")
             + slow_res.get("alarms", []) + slow_res.get("quotas", []) + slow_res.get("roles", [])
             + cost_tag_check(st, now)
             + slow_res.get("efs", []) + slow_res.get("notifications", []))
    next_ttl = PENDING_TTL if starting(items) or needs_install(app, st) else CHECK_TTL
    fast_cache.update(at=now, app=app.get("id"), items=items, status=st, ttl=next_ttl)
    return items, st, 0, next_ttl


# --- The App's creation (MAKE_APP) -----------------------------------------------

def manifest(domain):
    m = {"name": PREFIX + secrets.token_hex(3), "url": "https://runs-on.com",
         "description": "RunsOn v4 stack %s: self-hosted runners in your AWS account" % STACK,
         "public": False, "redirect_url": "https://%s/callback" % domain,
         "setup_url": "https://%s/" % domain, "setup_on_update": True,
         "default_permissions": PERMS}
    if not GHES:
        m["single_file_paths"] = [".github/runs-on.yml"]
    if EVENTS:
        m["hook_attributes"], m["default_events"] = {"url": E["WEBHOOK_URL"]}, EVENTS
    return m

def app_refusal(app):
    # Why the stack can't use this App, or None: the organization's, and from
    # this page's manifest as far as GitHub says, not one an admin was led to
    # make from another. The name is the admin's to change in GitHub's form.
    # Checked once, when GitHub creates the App: later edits to the App are the
    # admin's too, and the status page only warns about them.
    owner = app.get("owner") or {}
    perms = app.get("permissions") or {}
    events = set(app.get("events") or []) - {"installation"}  # every App gets them
    if owner.get("type") != "Organization" or str(owner.get("login")).lower() != ORG.lower():
        return "it belongs to %s, not to the organization %s" % (owner.get("login"), ORG)
    if not str(app.get("html_url") or "").startswith(WEB + "/"):
        return "it is not on %s" % WEB
    if app.get("public") is True:
        return "it is public, and the stack takes a private App"
    if EVENTS and (events != set(EVENTS) or not app.get("webhook_secret")):
        return "its webhook events are %s, and the stack needs exactly %s with a webhook secret" % (
            ", ".join(sorted(events)) or "none", ", ".join(EVENTS))
    if not EVENTS and events:
        return "it subscribes to webhook events (%s), and this stack takes none" % ", ".join(sorted(events))
    extra = sorted(k for k, v in perms.items() if not (PERMS.get(k) == v or PERMS.get(k) == "write" and v == "read"))
    if not perms or extra:
        return "its permissions differ from those this page asks for (%s)" % (", ".join(extra) or "none granted")
    return None

def convert(code):
    if not re.fullmatch(r"[0-9A-Za-z_-]{1,128}", code):
        return problem("No code from GitHub", "GitHub sends a code back to this page when it creates the App.", 400)
    req = urllib.request.Request("%s/app-manifests/%s/conversions" % (API, code), data=b"", method="POST",
                                 headers={"accept": "application/vnd.github+json", "user-agent": "runs-on-setup"})
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            app = json.load(r)
    except urllib.error.HTTPError as e:
        return problem("GitHub refused the code", "GitHub answered %d: a code works once, within an hour." % e.code, 502)
    owner = app.get("owner") or {}
    login = owner.get("login")
    slug = urllib.parse.quote(str(app.get("slug") or app.get("name") or ""))
    settings = ("%s/organizations/%s/settings/apps/%s/advanced" % (WEB, urllib.parse.quote(str(login)), slug)
                if owner.get("type") == "Organization" else "%s/settings/apps/%s/advanced" % (WEB, slug))
    delete = ("Delete it on GitHub", settings)

    def refused(reason, then):
        print("refused app %s of %s: %s" % (app.get("id"), login, reason))
        return problem("App not used", "GitHub created %s for %s, but the stack can't use it: %s. Delete it, then %s."
                       % (app.get("name"), login, reason, then), 409, link=delete)

    def duplicate(reason):
        return refused(reason, "open this page again: the stack keeps the App it has")

    reason = app_refusal(app)
    if reason:
        return refused(reason, "create the App again from this page")
    if prev := stored():
        return duplicate("the stack already has an App, %s" % prev.get("html_url"))
    try:
        # One version per secret, even if callbacks race or the marker write fails.
        token = hashlib.sha256(E["SECRET_ARN"].encode()).hexdigest()
        sm.put_secret_value(SecretId=E["SECRET_ARN"], ClientRequestToken=token,
                            SecretString=json.dumps({"primary": {"app_config": app}}))
    except sm.exceptions.ResourceExistsException:  # another callback stored its App first
        return duplicate("another App was stored at the same time")
    print("stored app %s of %s" % (app.get("id"), login))
    marker = {"id": app["id"], "html_url": app["html_url"], "secret": E["SECRET_ARN"], "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
    try:
        boto3.client("dynamodb", config=CFG).put_item(
            TableName=E["TABLE"],
            Item={"pk": {"S": "CTL#app"}, "doc": {"S": json.dumps(marker)}},
        )
    except Exception as e:
        print("app marker not written: %s: %s" % (type(e).__name__, e))
    return {"statusCode": 302, "headers": {"location": app["html_url"] + "/installations/new", "cache-control": "no-store"}}


def handler(event, _):
    ctx = event["requestContext"]
    method = ctx["http"]["method"]
    if method not in ("GET", "HEAD"):
        return {"statusCode": 405, "headers": {"allow": "GET, HEAD"}}
    path = event.get("rawPath") or "/"
    if path not in ("/", "/callback"):
        return {"statusCode": 404}
    qs = event.get("queryStringParameters") or {}
    if E.get("SECRET_ARN"):
        if not ORG:
            return problem("No organization", "Set the stack's GitHubOrganization parameter (CloudFormation) or github.organization variable (Terraform) to the organization whose "
                           "jobs it runs, then open this page again.", 409, restart=False)
        app = stored()
        if not app:
            if path == "/callback":
                if method != "GET":
                    return {"statusCode": 405, "headers": {"allow": "GET"}}
                return convert(qs.get("code", ""))
            return setup_page(ctx["domainName"])
    else:
        app = {}
    if E.get("STATUS_PAGE") == "false":
        return {"statusCode": 404}
    return status_page(app, just_installed=qs.get("setup_action") in ("install", "update"))
