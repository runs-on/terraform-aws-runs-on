# The sandbox resolver: roc's view of the stack table, which roc never
# reads itself. Invoked directly (lambda:InvokeFunction, the operator
# role), with {"id": "sb-…" | "rq-…" | "<GitHub job id>" | "<Claude Code
# session id>"}, {"list": true} or {"pools": true}. It answers {"sandboxes":
# [...]} (newest first) and, for a request, the request without its env
# values; for a job, the job; for a session, the sandboxes it ran on, the
# newest last (as a job's runner, which roc connect takes). A queued
# request or job comes with why its launch waits when the controller holds
# it back. For pools it answers {"at", "pools": [...]}: the pools' book the
# controller publishes every 30 s (CTL#pools, cmd/runs-ond/pools.go), each
# pool with why its launches wait.
import calendar, json, os, re, time
import boto3

ddb = boto3.client("dynamodb")
TABLE, STACK, REGION, BUCKET = os.environ["TABLE"], os.environ["STACK"], os.environ["AWS_REGION"], os.environ["BUCKET"]
ROLES = {False: os.environ["ROLE_ID"], True: os.environ["ISOLATED_ROLE_ID"]}
MICROVM_ROLES = {False: os.environ.get("MICROVM_ROLE_ID", ""), True: os.environ.get("ISOLATED_MICROVM_ROLE_ID", "")}
HOST_GUEST_ROLES = {False: os.environ.get("HOST_GUEST_ROLE_ID", ""), True: os.environ.get("ISOLATED_HOST_GUEST_ROLE_ID", "")}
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
REQUEST = ("id", "owner", "created", "status", "error", "fleet", "flex", "machine", "command", "ttl",
           "expires_at", "instance", "exit_code", "started", "ended", "updated", "failures")

def get(pk):
    out = ddb.get_item(TableName=TABLE, Key={"pk": {"S": pk}}, ConsistentRead=True)
    return json.loads(out["Item"]["doc"]["S"]) if "Item" in out else None

def uri(i):
    return "runs-on://%s/%s/%s" % (REGION, STACK, i)

def sandbox(d):
    inst = d.get("instance") or {}
    v = {k: d[k] for k in ("id", "group", "adapter", "state", "created", "updated", "expires",
                           "assigned_at", "binding", "end", "disk") if d.get(k) not in (None, "", {})}
    v["uri"] = uri(d["id"])
    if inst:
        v["instance"] = {k: inst[k] for k in ("id", "type", "lifecycle", "zone", "created_at") if k in inst}
        if inst.get("id"):
            v["logs"] = logs(inst["id"], bool(d.get("isolated")), inst.get("log_prefix"))
    return v

def logs(i, iso, prefix=None):
    # sandbox.LogPrefix and sandbox.LogGroup. Prefer the stamped log_prefix on
    # the sandbox row when present; otherwise derive it from the role id.
    group = "/runs-on/%s/sandboxes%s" % (STACK, "/api" if iso else "")
    if prefix:
        return {"bucket": BUCKET, "prefix": prefix, "group": group}
    if i.startswith("microvm-"):
        role = MICROVM_ROLES.get(iso) or ""
        return {"bucket": BUCKET, "prefix": "logs/%s:%s/" % (role, ("Lambda-microvmsExecutor-" + i)[:64]) if role else "",
                "group": group}
    if i.startswith("host-"):
        role = HOST_GUEST_ROLES.get(iso) or ""
        return {"bucket": BUCKET, "prefix": "logs/%s:%s/" % (role, i) if role else "", "group": group}
    return {"bucket": BUCKET, "prefix": "logs/%s:%s/" % (ROLES[iso], i), "group": group}

def request(d):
    v = {k: d[k] for k in REQUEST if d.get(k) not in (None, "", {}, [])}
    v["env"], v["uri"] = sorted(d.get("env") or {}), uri(d["id"])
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

def pools():
    d = get("CTL#pools") or {}
    out, groups = d.get("pools") or [], held()
    for p in out:
        if groups.get(p.get("id")):
            p["waiting"] = groups[p["id"]]
    return {"at": d.get("at"), "pools": out}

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

def session(key):
    out = ddb.get_item(TableName=TABLE, Key={"pk": {"S": "CS#" + key}}, ConsistentRead=True)
    ids = sorted(((out.get("Item") or {}).get("values") or {}).get("SS") or [])[-SESSION_LIMIT:]
    found = [d for d in (get("SB#" + i) for i in ids) if d]
    return {"sandboxes": [sandbox(d) for d in found]} if found else None

def resolve(event):
    if event.get("fleets"):
        return fleets()
    if event.get("pools"):
        return pools()
    if event.get("list"):
        found = live()
        return {"sandboxes": [sandbox(d) for d in found[:LIMIT]], "truncated": len(found) > LIMIT}
    i = str(event.get("id", ""))
    if SB.fullmatch(i):
        d = get("SB#" + i)
        if d is None:
            return None
        out = {"sandboxes": [sandbox(d)]}
        ext = (d.get("binding") or {}).get("external_id", "")
        if ext.startswith("api:") and RQ.fullmatch(ext[4:]):
            r = get("R#" + ext[4:])
            if r:
                out["request"] = request(r)
        return out
    if RQ.fullmatch(i):
        r = get("R#" + i)
        if r is None:
            return None
        d = get("SB#" + r["sandbox"]) if r.get("sandbox") else None
        return {"request": request(r), "sandboxes": [sandbox(d)] if d else []}
    if JOB.fullmatch(i):
        j = get("J#" + i)
        if j is None:
            return None
        ids = [s for s in (j.get("sandbox"), j.get("runner_name")) if s and SB.fullmatch(s)]
        found = [d for d in map(lambda s: get("SB#" + s), dict.fromkeys(ids)) if d]
        job = {k: j[k] for k in ("id", "repo", "name", "url", "labels", "status", "conclusion", "group",
                                 "queued_at", "launch_error") if j.get(k) not in (None, "", [])}
        w = waiting(j.get("group")) if j.get("status") == "queued" else None
        if w:
            job["waiting"] = w
        return {"job": job, "sandboxes": [sandbox(d) for d in found]}
    m = SESSION.fullmatch(i)
    if m:
        return session(m.group(1))
    raise ValueError("id: sb-…, rq-…, a GitHub job id or a Claude Code session id")

def handler(event, _):
    try:
        out = resolve(event if isinstance(event, dict) else {})
    except ValueError as e:
        return {"error": str(e)}
    return out if out is not None else {"error": "not found"}
