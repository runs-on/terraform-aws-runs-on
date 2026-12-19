# The sandbox resolver: roc's view of the stack table, which roc never
# reads itself. Invoked directly (lambda:InvokeFunction, the operator
# role), with {"id": "sb-…" | "rq-…" | "<GitHub job id>" | "<Claude Code
# session id>"}, {"list": true} or {"fleets": true}. It answers {"sandboxes":
# [...]} (newest first) and, for a request, the request without its env
# values; for a job, the job; for a session, the sandboxes it ran on, the
# newest last (as a job's runner, which roc connect takes). A queued
# request or job comes with why its launch waits when the controller holds
# it back. For fleets it answers {"at", "fleets": [...], "flex": {...}}: the
# book the controller publishes every 30 s (CTL#fleets, cmd/runs-ond/pools.go),
# each fleet with why its launches wait.
import calendar, json, os, re, time
import boto3

ddb = boto3.client("dynamodb")
TABLE, STACK, REGION, BUCKET = os.environ["TABLE"], os.environ["STACK"], os.environ["AWS_REGION"], os.environ["BUCKET"]
SB = re.compile(r"sb-[0-9a-hjkmnp-tv-z]{16}")
RQ = re.compile(r"rq-[0-9a-hjkmnp-tv-z]{16}")
JOB = re.compile(r"[0-9]{1,20}")
# A Claude Code session's id (session_<key>), or the one in its page's URL
# (claude.ai/code/cshk_<key>…): the 24 characters after the prefix are the
# key the claude-code adapter indexes the session's sandboxes by, as each
# binds (CS#<key>, pkg/claudecode's sessionKey).
SESSION = re.compile(r"[a-z]{1,16}_([0-9A-Za-z]{24})[0-9A-Za-z]{0,64}")
# A session's newest sandboxes: one more each time it resumes after an
# idle release.
SESSION_LIMIT = 50
REQUEST = ("id", "owner", "created", "status", "error", "fleet", "flex", "command", "ttl",
           "expires_at", "instance", "exit_code", "started", "ended", "updated", "failures")

def get(pk):
    out = ddb.get_item(TableName=TABLE, Key={"pk": {"S": pk}}, ConsistentRead=True)
    return json.loads(out["Item"]["doc"]["S"]) if "Item" in out else None

def uri(i):
    return "runs-on://%s/%s/%s" % (REGION, STACK, i)

# Product roles can invoke only their own alias. Check every SB# row,
# including links from jobs, requests and sessions. Creation fixes the role.
# Log paths only appear after launch, which may never succeed.
def log_sandbox(i, product):
    d = get("SB#" + i)
    if not product or not d:
        return d
    if d.get("agent_session"):
        kind = "claude-code"
    elif d.get("isolated"):
        kind = "api"
    else:
        kind = "github"
    prefix = (d.get("instance") or {}).get("log_prefix") or ""
    if kind == product and (not prefix or prefix.startswith("logs/" + product + "/")):
        return d
    return None

def sandbox(d, product=None):
    inst = d.get("instance") or {}
    v = {k: d[k] for k in ("id", "group", "adapter", "state", "created", "updated", "expires",
                           "assigned_at", "binding", "end", "disk") if d.get(k) not in (None, "", {})}
    v["uri"] = uri(d["id"])
    if inst:
        v["instance"] = {k: inst[k] for k in ("id", "type", "lifecycle", "zone", "created_at") if k in inst}
        if inst.get("log_prefix"):
            v["logs"] = {"bucket": BUCKET, "prefix": inst["log_prefix"]}
            if not product:
                api = d.get("isolated") and not d.get("agent_session")
                v["logs"]["group"] = "/runs-on/%s/sandboxes%s" % (STACK, "/api" if api else "")
    return v

def request(d, product):
    fields = ("id", "status", "created", "started", "ended", "exit_code", "error") if product else REQUEST
    v = {k: d[k] for k in fields if d.get(k) not in (None, "", {}, [])}
    v["uri"] = uri(d["id"])
    if not product:
        v["env"] = sorted(d.get("env") or {})
    w = waiting(d.get("group")) if d.get("status") == "queued" else None
    if w:
        v["waiting"] = w
    return v

# Why launches of a job's or a request's group are held back
# (sandbox.Waiting), from the row the controller writes every 30 s while any
# group waits (CTL#waiting, cmd/runs-ond/status.go). An older row is a
# stopped controller's: nothing.
FRESH = 120

def held():
    w = get("CTL#waiting")
    try:
        at = calendar.timegm(time.strptime(w["at"][:19], "%Y-%m-%dT%H:%M:%S"))
    except (TypeError, KeyError, ValueError):
        return {}
    return (w.get("groups") or {}) if time.time() - at <= FRESH else {}

def waiting(group):
    return held().get(group) if group else None

def fleets():
    d = get("CTL#fleets") or {}
    out, groups = d.get("fleets") or [], held()
    for f in out:
        if groups.get(f.get("id")):
            f["waiting"] = groups[f["id"]]
    return {"at": d.get("at"), "fleets": out, "flex": d.get("flex") or {}}

# Every shard read whole, then the newest LIMIT: ids sort by creation, and
# shards by hash, so cutting a shard short would drop new sandboxes.
LIMIT = 5000

def live():
    found = []
    for n in range(16):
        kw = {"TableName": TABLE, "IndexName": "live", "KeyConditionExpression": "#shard = :s",
              "ExpressionAttributeNames": {"#shard": "shard"},
              "ExpressionAttributeValues": {":s": {"S": str(n)}}}
        while True:
            out = ddb.query(**kw)
            found += [d for d in (json.loads(i["doc"]["S"]) for i in out.get("Items", [])) if SB.fullmatch(d.get("id", ""))]
            if "LastEvaluatedKey" not in out:
                break
            kw["ExclusiveStartKey"] = out["LastEvaluatedKey"]
    found.sort(key=lambda d: d["id"], reverse=True)
    return found

def session(key, product):
    out = ddb.get_item(TableName=TABLE, Key={"pk": {"S": "CS#" + key}}, ConsistentRead=True)
    ids = sorted(((out.get("Item") or {}).get("values") or {}).get("SS") or [])[-SESSION_LIMIT:]
    found = [d for d in (log_sandbox(i, product) for i in ids) if d]
    return {"sandboxes": [sandbox(d, product) for d in found]} if found else None

def resolve(event, product=None):
    if product and (event.get("fleets") or event.get("list")):
        return None
    if event.get("fleets"):
        return fleets()
    if event.get("list"):
        found = live()
        return {"sandboxes": [sandbox(d) for d in found[:LIMIT]], "truncated": len(found) > LIMIT}
    i = str(event.get("id", ""))
    if SB.fullmatch(i):
        d = log_sandbox(i, product)
        if d is None:
            return None
        out = {"sandboxes": [sandbox(d, product)]}
        ext = (d.get("binding") or {}).get("external_id", "")
        if product in (None, "api") and ext.startswith("api:") and RQ.fullmatch(ext[4:]):
            r = get("R#" + ext[4:])
            if r:
                out["request"] = request(r, product)
        return out
    if RQ.fullmatch(i):
        if product not in (None, "api"):
            return None
        r = get("R#" + i)
        if r is None:
            return None
        d = log_sandbox(r["sandbox"], product) if r.get("sandbox") else None
        return {"request": request(r, product), "sandboxes": [sandbox(d, product)] if d else []}
    if JOB.fullmatch(i):
        if product not in (None, "github"):
            return None
        j = get("J#" + i)
        if j is None:
            return None
        ids = [s for s in (j.get("sandbox"), j.get("runner_name")) if s and SB.fullmatch(s)]
        found = [d for d in (log_sandbox(s, product) for s in dict.fromkeys(ids)) if d]
        job = {k: j[k] for k in ("id", "repo", "name", "url", "labels", "status", "conclusion", "group",
                                 "queued_at", "launch_error") if j.get(k) not in (None, "", [])}
        w = waiting(j.get("group")) if j.get("status") == "queued" else None
        if w:
            job["waiting"] = w
        return {"job": job, "sandboxes": [sandbox(d, product) for d in found]}
    m = SESSION.fullmatch(i)
    if m:
        if product not in (None, "claude-code"):
            return None
        return session(m.group(1), product)
    raise ValueError("id: sb-…, rq-…, a GitHub job id or a Claude Code session id")

# Only the unqualified function serves global readers. Lambda supplies
# the invoked ARN. A payload cannot choose the scope.
READERS = {"logs-github": "github", "logs-sandbox": "api", "logs-claude-code": "claude-code"}

def handler(event, context):
    arn = context.invoked_function_arn.split(":")
    if len(arn) == 7:
        product = None
    elif len(arn) == 8 and arn[7] in READERS:
        product = READERS[arn[7]]
    else:
        return {"error": "not found"}
    try:
        out = resolve(event if isinstance(event, dict) else {}, product)
    except ValueError as e:
        return {"error": str(e)}
    return out if out is not None else {"error": "not found"}
