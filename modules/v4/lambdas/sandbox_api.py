# The sandbox API (pkg/sandboxapi has the request document and the
# limits, which runs-ond checks again; pkg/sandboxapi/openapi.yaml has
# the OpenAPI 3.1 contract).
import base64, datetime, fnmatch, hashlib, json, os, re, secrets, time
import boto3

ddb = boto3.client("dynamodb")
sqs = boto3.client("sqs")
ssm = boto3.client("ssm")
TABLE, QUEUE = os.environ["TABLE"], os.environ["QUEUE_URL"]
# Sandbox URIs (runs-on://<region>/<stack>/<id>) and the log prefixes
# sandboxd ships to (sandbox.LogPrefix), which roc reads.
STACK, REGION, BUCKET = os.environ["STACK"], os.environ["AWS_REGION"], os.environ["BUCKET"]
ROLES = {False: os.environ["ROLE_ID"], True: os.environ["ISOLATED_ROLE_ID"]}
MICROVM_ROLES = {False: os.environ.get("MICROVM_ROLE_ID", ""), True: os.environ.get("ISOLATED_MICROVM_ROLE_ID", "")}
HOST_GUEST_ROLES = {False: os.environ.get("HOST_GUEST_ROLE_ID", ""), True: os.environ.get("ISOLATED_HOST_GUEST_ROLE_ID", "")}
# Base workload role ids of this stack; callers using any of them (or a
# controller-created <stack>.<region>.* derived role) are refused even if an
# assignable policy grants lambda:InvokeFunctionUrl.
WORKLOAD_ROLE_IDS = frozenset(filter(None, (
    ROLES[False], ROLES[True],
    MICROVM_ROLES[False], MICROVM_ROLES[True],
    HOST_GUEST_ROLES[False], HOST_GUEST_ROLES[True],
    os.environ.get("AGENT_ROLE_ID", ""),
    os.environ.get("AGENT_HOST_GUEST_ROLE_ID", ""),
    os.environ.get("HOST_ROLE_ID", ""),
    os.environ.get("MICROVM_BUILD_ROLE_ID", ""),
)))
RETENTION = 7 * 86400
MAX_MICROVM_SECONDS = 8 * 3600
CROCKFORD = "0123456789abcdefghjkmnpqrstvwxyz"
ID = re.compile(r"rq-[0-9a-hjkmnp-tv-z]{16}")
ENV = re.compile(r"[A-Za-z_][A-Za-z0-9_]{0,127}")
FLEET_NAME = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}")
MACHINE = {"backend": str, "size": str, "runner": str, "image": str, "family": str,
           "cpu": int, "ram": int, "spot": bool, "volume": str, "private": bool,
           "nested_virt": bool, "extras": str}
BACKENDS = ("ec2", "lambda")
LAMBDA_SIZES = ("512mb", "1gb", "2gb", "4gb", "8gb")
SIZE_TO_MIB = {"512mb": 512, "1gb": 1024, "2gb": 2048, "4gb": 4096, "8gb": 8192}
MIB_TO_SIZE = {v: k for k, v in SIZE_TO_MIB.items()}
LISTS = ("family", "cpu", "ram", "extras")
EC2_ONLY_FIELDS = ("family", "cpu", "ram", "spot", "volume", "private", "nested_virt", "extras")
EXTRAS = ("efs",)  # a runner's extras that a sandbox takes
FIELDS = ("fleet", "flex", "command", "env", "ttl")
SANDBOX_STATUSES = ("queued", "starting", "running", "succeeded", "failed", "deleted", "expired", "error")
FINAL_STATUSES = frozenset(("succeeded", "failed", "deleted", "expired", "error"))
MAX_WAIT = 20
POLL_INTERVAL = 1.0
TIME_RESERVE = 3.0
monotonic = time.monotonic
sleep = time.sleep
FLEET_PRODUCTS = ("sandbox", "github", "claude_code")
FLEET_LIST_PRODUCTS = ("sandbox", "github", "claude_code", "all")
DURATION_PART = re.compile(r"([0-9]+(?:\.[0-9]+)?)(h|m|s)")
DURATION_UNITS = {"h": 3600.0, "m": 60.0, "s": 1.0}
MICROVM_TYPE = re.compile(r"microvm\.([0-9]+)mib")

# Stable HTTP error codes (Section 5.5 of the v4 contract).
ERR_INVALID_REQUEST = "invalid_request"
ERR_FLEET_NOT_FOUND = "fleet_not_found"
ERR_FLEET_UNAVAILABLE = "fleet_unavailable"
ERR_FLEX_DISABLED = "flex_disabled"
ERR_NOT_ALLOWED = "not_allowed"
ERR_TTL_EXCEEDED = "ttl_exceeded"
ERR_SANDBOX_ENDED = "sandbox_ended"
ERR_FORBIDDEN = "forbidden"
ERR_NOT_FOUND = "not_found"
ERR_PAYLOAD_TOO_LARGE = "payload_too_large"
ERR_UNAVAILABLE = "unavailable"

BASE_FLEET_FIELDS = ("product", "name", "state", "runner", "backend",
                     "max_concurrency", "max_ttl", "default_ttl", "counts", "error")
EXTRA_FLEET_FIELDS = ("key", "target", "url", "label", "runner_group",
                      "scale_set", "scale_set_id", "since", "deleted_at")

class Refused(Exception):
    def __init__(self, msg, code=ERR_INVALID_REQUEST):
        super().__init__(msg)
        self.code = code

class TooLarge(Exception):
    pass

class Unavailable(Exception):
    pass

def parse_duration(s):
    if not is_type(s, str) or not s or len(s) > 32:
        return None
    total, pos = 0.0, 0
    for m in DURATION_PART.finditer(s):
        if m.start() != pos:
            return None
        total += float(m.group(1)) * DURATION_UNITS[m.group(2)]
        pos = m.end()
    return total if pos == len(s) else None

def reply(status, body, headers=None):
    return {"statusCode": status, "headers": {"content-type": "application/json", **(headers or {})},
            "body": json.dumps(body)}

def etag(body):
    raw = json.dumps(body, sort_keys=True, separators=(",", ":")).encode()
    return '"%s"' % hashlib.sha256(raw).hexdigest()[:16]

def reply_view(status, body):
    return reply(status, body, {"etag": etag(body)})

def reply_not_modified(tag):
    return {"statusCode": 304, "headers": {"etag": tag}, "body": ""}

def header(event, name):
    for k, v in (event.get("headers") or {}).items():
        if k.lower() == name:
            return v
    return None

def parse_wait(raw):
    if raw is None:
        return 0, None
    if not isinstance(raw, str) or not re.fullmatch(r"[0-9]{1,2}", raw) or int(raw) > MAX_WAIT:
        return 0, reply_err(400, ERR_INVALID_REQUEST, "wait must be a whole number of seconds from 0 to %d" % MAX_WAIT)
    return int(raw), None

def reply_err(status, code, msg, headers=None):
    return reply(status, {"error": msg, "code": code}, headers)

def is_type(v, t):
    return isinstance(v, t) and (t is bool or not isinstance(v, bool))

def size(s):  # limits count bytes, as runs-ond does
    return len(s.encode())

def fits(v, t):
    if t is int:
        return is_type(v, int) and 0 < v <= 100000
    return is_type(v, t) and (t is not str or size(v) <= 128)

def parse_flex_label(s):
    if not is_type(s, str) or not s.strip() or size(s) > 1024:
        raise Refused("flex label must be a non-empty string of at most 1024 bytes")
    out = {}
    for raw in re.split(r"[/,]", s.strip()):
        part = raw.strip()
        if not part:
            continue
        k, sep, v = part.partition("=")
        k = k.strip().replace("-", "_")
        if not sep:
            if k == "nested_virt":
                if k in out:
                    raise Refused("flex: duplicate field " + k)
                out[k] = True
                continue
            raise Refused("flex: %r is not key=value" % part)
        t = MACHINE.get(k)
        if t is None:
            raise Refused("flex: unknown field " + k)
        if k in out:
            raise Refused("flex: duplicate field " + k)
        v = v.strip()
        if not v:
            raise Refused("flex.%s: empty value" % k)
        if k in LISTS:
            items = [x.strip() for x in v.split("+")]
            if any(not x for x in items):
                raise Refused("flex.%s: empty list element" % k)
            if t is int:
                parsed = []
                for x in items:
                    if not re.fullmatch(r"[0-9]+", x):
                        raise Refused("flex.%s: want a whole number up to 100000" % k)
                    parsed.append(int(x))
                out[k] = parsed
            else:
                out[k] = items
        elif t is bool:
            if v == "true":
                out[k] = True
            elif v == "false":
                out[k] = False
            else:
                raise Refused("flex.%s: want true or false" % k)
        else:
            out[k] = v
    if not out:
        raise Refused("flex label must contain at least one key=value pair")
    return out

def check_flex_obj(m):
    if not isinstance(m, dict):
        raise Refused("flex must be an object or label string")
    for k, v in m.items():
        t = MACHINE.get(k)
        if t is None:
            raise Refused("flex: unknown field " + k)
        vs = v if k in LISTS else [v]
        if k in LISTS and (not isinstance(v, list) or len(v) > 20):
            raise Refused("flex.%s is a list of at most 20" % k)
        if not all(fits(x, t) for x in vs):
            raise Refused("flex.%s: want %s" % (k, "a whole number up to 100000" if t is int else t.__name__))
        if k == "backend" and v not in BACKENDS:
            raise Refused("flex.backend: want " + " or ".join(BACKENDS))
        if k == "size" and v not in LAMBDA_SIZES:
            raise Refused("flex.size: want " + ", ".join(LAMBDA_SIZES))
        if k == "extras" and not all(x in EXTRAS for x in v):
            raise Refused("flex.extras: a sandbox takes " + ", ".join(EXTRAS) + " only")
    backend = m.get("backend") or ""
    if backend == "lambda":
        for k in EC2_ONLY_FIELDS:
            if k in m and (m[k] not in (None, False, "", []) or (k in ("spot", "private") and m[k] is not None)):
                raise Refused("flex.%s is not supported when backend is lambda" % k)
    elif backend == "ec2" and "size" in m:
        raise Refused("flex.size is only valid when backend is lambda")
    elif not backend and "size" in m and not m.get("runner"):
        raise Refused('flex.size requires backend="lambda" or a lambda runner')

def check_create_body(b):
    if not isinstance(b, dict):
        raise Refused("the body is a JSON object")
    unknown = sorted(set(b) - set(FIELDS))
    if unknown:
        raise Refused("unknown fields: " + ", ".join(unknown))
    has_fleet = "fleet" in b and b["fleet"] is not None
    has_flex = "flex" in b and b["flex"] is not None
    if has_fleet == has_flex:
        raise Refused('specify exactly one of "fleet" or "flex"')
    out = {}
    if has_fleet:
        fleet = b["fleet"]
        if not is_type(fleet, str) or not fleet or size(fleet) > 64 or not FLEET_NAME.fullmatch(fleet):
            raise Refused("fleet must be a valid fleet name")
        out["fleet"] = fleet
    else:
        flex = b["flex"]
        if isinstance(flex, str):
            flex = parse_flex_label(flex)
        check_flex_obj(flex)
        out["flex"] = flex
    if "command" in b and b["command"] is not None:
        if not is_type(b["command"], str) or size(b["command"]) > 16384:
            raise Refused("command is a string of at most 16 KiB")
        if b["command"] != "":
            out["command"] = b["command"]
    if "env" in b and b["env"] is not None:
        env = b["env"]
        if not isinstance(env, dict) or len(env) > 64:
            raise Refused("env is an object of at most 64 variables")
        if not all(ENV.fullmatch(k) and is_type(v, str) for k, v in env.items()):
            raise Refused("env: variable names and string values")
        if sum(size(k) + size(v) for k, v in env.items()) > 32768:
            raise Refused("env: at most 32 KiB")
        if env:
            out["env"] = env
    if "ttl" in b and b["ttl"] not in (None, ""):
        secs = parse_duration(b["ttl"])
        if secs is None or secs < 60:
            raise Refused("ttl is a Go duration of at least 1m, such as 2h")
        out["ttl"] = b["ttl"]
    return out

def ec2_family_matches(fam, pat):
    if "." in fam:
        return fnmatch.fnmatchcase(fam, pat)
    if pat == "*" or pat.startswith("*."):
        return True
    if "." in pat:
        return fnmatch.fnmatchcase(fam, pat.split(".", 1)[0])
    return fnmatch.fnmatchcase(fam, pat)

def ec2_families_allowed(families, patterns):
    if not families:
        return True
    return any(ec2_family_matches(fam, pat) for fam in families for pat in patterns)

def validate_against_fleets(req, ctl):
    if ctl is None:
        raise Unavailable("fleet catalog unavailable (controller starting)")
    if "fleet" in req:
        name = req["fleet"]
        match = next((f for f in (ctl.get("fleets") or [])
                      if f.get("product") == "sandbox" and f.get("name") == name), None)
        if match is None:
            raise Refused('sandbox fleet "%s" not found' % name, ERR_FLEET_NOT_FOUND)
        state = match.get("state") or ""
        if state != "ready":
            detail = (": " + match["error"]) if match.get("error") else ""
            raise Refused('sandbox fleet "%s" is %s%s' % (name, state or "unavailable", detail), ERR_FLEET_UNAVAILABLE)
        backend = match.get("backend") or "ec2"
        if backend == "lambda" and not (req.get("command") or "").strip():
            raise Refused('command is required for Lambda MicroVM fleet "%s"' % name, ERR_INVALID_REQUEST)
        max_ttl_str = match.get("max_ttl") or "12h"
        default_ttl_str = match.get("default_ttl") or max_ttl_str
        max_secs = parse_duration(max_ttl_str)
        if backend == "lambda" and (max_secs is None or max_secs > MAX_MICROVM_SECONDS):
            max_secs, max_ttl_str = MAX_MICROVM_SECONDS, "8h"
        if req.get("ttl"):
            if max_secs is not None and parse_duration(req["ttl"]) > max_secs:
                raise Refused('ttl "%s" exceeds fleet "%s" max_ttl (%s)' % (req["ttl"], name, max_ttl_str), ERR_TTL_EXCEEDED)
        else:
            req["ttl"] = default_ttl_str
        return

    fx = (ctl.get("flex") or {}).get("sandbox")
    if not fx:
        raise Refused("sandbox flex mode is not enabled in config/stack.yml", ERR_FLEX_DISABLED)
    allow = fx.get("allow") or {}
    allow_ec2 = allow.get("ec2") or []
    allow_lambda = allow.get("lambda") or []
    m = req["flex"]
    backend = m.get("backend") or ""
    runner = m.get("runner") or ""
    builtin_lambda_size = runner[7:] if runner.startswith("lambda-") and runner[7:] in LAMBDA_SIZES else ""
    is_lambda = backend == "lambda" or bool(builtin_lambda_size) or (not backend and bool(m.get("size")))
    if is_lambda:
        for k in EC2_ONLY_FIELDS:
            if k in m and m[k] not in (None, False, "", []):
                raise Refused("flex.%s is not supported on Lambda MicroVM sandboxes" % k, ERR_INVALID_REQUEST)
        if not allow_lambda:
            raise Refused("lambda backend is not allowed by sandbox.flex.allow", ERR_NOT_ALLOWED)
        sz = m.get("size") or builtin_lambda_size or ("2gb" if not runner else "")
        if sz and "*" not in allow_lambda and sz not in allow_lambda:
            raise Refused('lambda size "%s" is not allowed by sandbox.flex.allow' % sz, ERR_NOT_ALLOWED)
        if not (req.get("command") or "").strip():
            raise Refused("command is required for Lambda MicroVM sandboxes", ERR_INVALID_REQUEST)
    else:
        ec2_explicit = backend == "ec2" or any(k in m for k in EC2_ONLY_FIELDS) or not runner
        if ec2_explicit:
            if not allow_ec2:
                raise Refused("ec2 backend is not allowed by sandbox.flex.allow", ERR_NOT_ALLOWED)
            if m.get("family") and not ec2_families_allowed(m["family"], allow_ec2):
                raise Refused("requested EC2 family/type is not allowed by sandbox.flex.allow", ERR_NOT_ALLOWED)
        elif not allow_ec2 and not allow_lambda:
            raise Refused("no compute backends are allowed by sandbox.flex.allow", ERR_NOT_ALLOWED)
    max_ttl_str = fx.get("max_ttl") or "12h"
    default_ttl_str = fx.get("default_ttl") or "1h"
    max_secs = parse_duration(max_ttl_str)
    if is_lambda and (max_secs is None or max_secs > MAX_MICROVM_SECONDS):
        max_secs, max_ttl_str = MAX_MICROVM_SECONDS, "8h"
    if req.get("ttl"):
        if max_secs is not None and parse_duration(req["ttl"]) > max_secs:
            raise Refused('ttl "%s" exceeds sandbox flex max_ttl (%s)' % (req["ttl"], max_ttl_str), ERR_TTL_EXCEEDED)
    else:
        req["ttl"] = default_ttl_str

def iso(t):
    return t.strftime("%Y-%m-%dT%H:%M:%S.%fZ")

def shard(i, kind="R"):  # the store's: FNV-1a 32 of the id, mod 16
    h = 0x811C9DC5
    for c in i.encode():
        h = ((h ^ c) * 0x01000193) & 0xFFFFFFFF
    return "%s%d" % (kind, h % 16)

def new_id(t):  # as kernel.NewID: 10 characters of milliseconds, 6 random
    ms, head = int(t.timestamp() * 1000), ""
    for _ in range(10):
        head, ms = CROCKFORD[ms & 31] + head, ms >> 5
    return "rq-" + head + "".join(secrets.choice(CROCKFORD) for _ in range(6))

def uri(i):
    return "runs-on://%s/%s/%s" % (REGION, STACK, i)

def doc(item):
    return json.loads(item["doc"]["S"])

def get(pk):
    out = ddb.get_item(TableName=TABLE, Key={"pk": {"S": pk}}, ConsistentRead=True)
    return doc(out["Item"]) if "Item" in out else None

def format_instance(raw):
    if not raw or not raw.get("id"):
        return None
    iid = raw["id"]
    backend = raw.get("backend") or ""
    if not backend:
        if iid.startswith("microvm-"):
            backend = "lambda"
        elif iid.startswith("host-"):
            backend = "byoc"
        else:
            backend = "ec2"
    if backend == "lambda":
        sz = raw.get("size") or ""
        if not sz and raw.get("type"):
            m = MICROVM_TYPE.fullmatch(raw["type"])
            if m:
                sz = MIB_TO_SIZE.get(int(m.group(1)), "")
        out = {"backend": "lambda", "id": iid}
        if sz:
            out["size"] = sz
        return out
    if backend == "byoc" or backend.startswith("byoc/"):
        return {"backend": backend, "id": iid}
    out = {"backend": "ec2", "id": iid}
    for k in ("type", "lifecycle", "zone"):
        if raw.get(k):
            out[k] = raw[k]
    return out

def view(d, sb=None, wait=None):
    sb_inst = (sb.get("instance") or {}) if sb else {}
    inst = format_instance(d.get("instance") or sb_inst)
    logs = None
    prefix = d.get("log_prefix") or sb_inst.get("log_prefix")
    if inst and inst.get("id") and prefix:
        logs = {"bucket": BUCKET, "prefix": prefix, "group": "/runs-on/%s/sandboxes/api" % STACK}
    flex = d.get("flex")
    return {
        "id": d["id"],
        "sandbox_id": d.get("sandbox") or None,
        "uri": uri(d["id"]),
        "status": d.get("status"),
        "fleet": d.get("fleet") or None,
        "flex": flex,
        "command": d.get("command") or None,
        "env": sorted(d.get("env") or {}),  # names only: values may be secrets
        "ttl": d.get("ttl") or None,
        "expires_at": d.get("expires_at") or None,
        "exit_code": d["exit_code"] if "exit_code" in d and d["exit_code"] is not None else None,
        "error": d.get("error") or None,
        "failures": int(d.get("failures") or 0),
        "instance": inst,
        "waiting": wait,
        "logs": logs,
        "owner": d.get("owner") or "",
        "created_at": d.get("created") or None,
        "started_at": d.get("started") or None,
        "ended_at": d.get("ended") or None,
        "updated_at": d.get("updated") or None,
    }

def raw_body(event, limit=65536):
    raw = event.get("body")
    if raw is None or raw == "":
        return b"{}"
    if event.get("isBase64Encoded"):
        if len(raw) > 90000:
            raise TooLarge("request body too large")
        body = base64.b64decode(raw, validate=True)
    else:
        body = raw.encode()
    if len(body) > limit:
        raise TooLarge("request body too large")
    return body

def create(event, owner):
    try:
        body = raw_body(event, 65536)
    except TooLarge:
        return reply_err(413, ERR_PAYLOAD_TOO_LARGE, "at most 64 KiB")
    except ValueError as e:
        return reply_err(400, ERR_INVALID_REQUEST, str(e))
    try:
        parsed = json.loads(body)
        req = check_create_body(parsed)
        validate_against_fleets(req, get("CTL#fleets"))
    except Refused as e:
        return reply_err(400, e.code, str(e))
    except Unavailable as e:
        return reply_err(503, ERR_UNAVAILABLE, str(e))
    except ValueError as e:
        return reply_err(400, ERR_INVALID_REQUEST, str(e))
    t = datetime.datetime.now(datetime.timezone.utc)
    i = new_id(t)
    d = {"id": i, "owner": owner, "created": iso(t), "updated": iso(t), "status": "queued", **req}
    row = json.dumps(d)
    ddb.put_item(TableName=TABLE, ConditionExpression="attribute_not_exists(pk)", Item={
        "pk": {"S": "R#" + i}, "doc": {"S": row}, "shard": {"S": shard(i)},
        "ttl": {"N": str(int(t.timestamp()) + RETENTION)}})
    # The message names the row, which runs-ond reads: secrets stay
    # out of the queue.
    try:
        sqs.send_message(QueueUrl=QUEUE, MessageBody=json.dumps({"op": "create", "id": i}))
    except Exception:
        try:  # unless runs-ond took it already: the send may have landed
            ddb.delete_item(TableName=TABLE, Key={"pk": {"S": "R#" + i}},
                            ConditionExpression="doc = :d", ExpressionAttributeValues={":d": {"S": row}})
        except ddb.exceptions.ConditionalCheckFailedException:
            return reply_view(202, view(d))
        raise
    return reply_view(202, view(d))

def live(kind, keep):  # the open rows of a kind, every shard read whole
    found = []
    for n in range(16):
        kw = {"TableName": TABLE, "IndexName": "live", "KeyConditionExpression": "#shard = :s",
              "ExpressionAttributeNames": {"#shard": "shard"},  # a reserved word
              "ExpressionAttributeValues": {":s": {"S": "%s%d" % (kind, n)}}}
        while True:
            out = ddb.query(**kw)
            found += [d for d in map(doc, out.get("Items", [])) if keep(d)]
            if "LastEvaluatedKey" not in out:
                break
            kw["ExclusiveStartKey"] = out["LastEvaluatedKey"]
    return found

# Everyone's with all=true: API sandboxes are the team's, whose roles reach them
# all (ssh, exec, logs); a caller's own listing is a view, not a boundary.
def listing(owner, qs):
    all_param = qs.get("all")
    if all_param not in (None, "", "true", "false"):
        return reply_err(400, ERR_INVALID_REQUEST, 'all must be "true" or "false"')
    everyone = all_param == "true"
    fleet = qs.get("fleet") or ""
    status = qs.get("status") or ""
    if status and status not in SANDBOX_STATUSES:
        return reply_err(400, ERR_INVALID_REQUEST, "status must be one of: " + ", ".join(SANDBOX_STATUSES))
    def keep(d):
        if not everyone and d.get("owner") != owner:
            return False
        if fleet and d.get("fleet") != fleet:
            return False
        if status and d.get("status") != status:
            return False
        return True
    found = live("R", keep)
    found.sort(key=lambda d: d["id"], reverse=True)
    return reply(200, {"sandboxes": [view(d) for d in found[:1000]], "truncated": len(found) > 1000})

def read_view(d):
    sb = get("SB#" + d["sandbox"]) if d.get("sandbox") else None
    return view(d, sb, waiting(d))

def one(event, i, method, owner, context=None):
    wait_s = 0
    if method == "GET":
        qs = event.get("queryStringParameters") or {}
        wait_s, err = parse_wait(qs.get("wait"))
        if err is not None:
            return err
    d = get("R#" + i)
    if d is None:
        return reply_err(404, ERR_NOT_FOUND, "no such sandbox")
    if method in ("PATCH", "DELETE") and d.get("owner") != owner and not is_operator(owner, context):
        return reply_err(403, ERR_FORBIDDEN, "only the sandbox's owner or the stack's operator role can change or delete it")
    if method == "PATCH":  # roc sandbox extend: the time left, from now
        try:
            body = raw_body(event, 1024)
        except TooLarge:
            return reply_err(413, ERR_PAYLOAD_TOO_LARGE, "at most 1 KiB")
        except ValueError:
            return reply_err(400, ERR_INVALID_REQUEST, 'PATCH takes {"ttl": "<Go duration>"} of at least 1m, the time left from now')
        try:
            parsed = json.loads(body)
        except ValueError:
            parsed = None
        if not isinstance(parsed, dict) or set(parsed) != {"ttl"}:
            return reply_err(400, ERR_INVALID_REQUEST, 'PATCH takes {"ttl": "<Go duration>"} of at least 1m, the time left from now')
        ttl = parsed.get("ttl")
        secs = parse_duration(ttl)
        if secs is None or secs < 60:
            return reply_err(400, ERR_INVALID_REQUEST, 'PATCH takes {"ttl": "<Go duration>"} of at least 1m, the time left from now')
        if d.get("status") not in ("queued", "starting", "running"):
            return reply_err(409, ERR_SANDBOX_ENDED, "the sandbox ended")
        sqs.send_message(QueueUrl=QUEUE, MessageBody=json.dumps({"op": "extend", "id": i, "ttl": ttl}))
        return reply_view(202, view(d))
    if method == "DELETE":
        if d.get("status") in ("queued", "starting", "running"):
            sqs.send_message(QueueUrl=QUEUE, MessageBody=json.dumps({"op": "delete", "id": i}))
            return reply_view(202, view(d))
        return reply_view(200, read_view(d))
    return watch(event, i, d, wait_s, context)

# GET of one request. With If-None-Match, it answers 304 while the view keeps
# that ETag, re-reading the rows every second for up to wait seconds. The
# invocation keeps TIME_RESERVE seconds for its last reads and the answer.
def watch(event, i, d, wait_s, context):
    inm = header(event, "if-none-match")
    rem_ms = getattr(context, "get_remaining_time_in_millis", None)
    def spare():
        return rem_ms() / 1000.0 - TIME_RESERVE if callable(rem_ms) else float("inf")
    deadline = monotonic() + wait_s
    while True:
        v = read_view(d)
        tag = etag(v)
        if tag != inm:
            return reply(200, v, {"etag": tag})
        left = min(deadline - monotonic(), spare())
        if d.get("status") in FINAL_STATUSES or left <= 0:
            return reply_not_modified(tag)
        sleep(min(POLL_INTERVAL, left))
        if spare() <= 0:
            return reply_not_modified(tag)
        d = get("R#" + i)
        if d is None:
            return reply_err(404, ERR_NOT_FOUND, "no such sandbox")

# Why a queued request still waits (sandbox.Waiting: the product's max,
# EC2 refusing its launches, the stack's cap): its group's entry of the row
# runs-ond writes every 30 s while any launch is held back (CTL#waiting).
# An older row is a stopped controller's: nothing.
def waiting(d):
    if d.get("status") != "queued" or not d.get("group"):
        return None
    w = get("CTL#waiting") or {}
    try:
        at = datetime.datetime.strptime(w["at"][:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=datetime.timezone.utc)
    except (KeyError, TypeError, ValueError):
        return None
    if (datetime.datetime.now(datetime.timezone.utc) - at).total_seconds() > 120:
        return None
    return (w.get("groups") or {}).get(d["group"])

def public_fleet(f):
    counts = f.get("counts") or {}
    out = {
        "product": f.get("product") or "",
        "name": f.get("name") or "",
        "state": f.get("state") or "",
        "runner": f.get("runner") or "",
        "backend": f.get("backend") or "",
        "max_concurrency": int(f.get("max_concurrency") or 0),
        "max_ttl": f.get("max_ttl") or "",
        "default_ttl": f.get("default_ttl") or f.get("max_ttl") or "",
        "counts": {
            "live": int(counts.get("live") or 0),
            "warm": int(counts.get("warm") or 0),
            "queued": int(counts.get("queued") or 0),
        },
        "error": f.get("error") if f.get("error") else None,
    }
    for k in EXTRA_FLEET_FIELDS:
        if f.get(k) not in (None, "", 0):
            out[k] = f[k]
    return out

def fleets_route(parts, method, owner, qs, context=None):
    if method != "GET":
        return reply_err(405, ERR_INVALID_REQUEST, "GET", {"allow": "GET"})
    product = qs.get("product") or "sandbox"
    if len(parts) == 2:
        if product not in FLEET_LIST_PRODUCTS:
            return reply_err(400, ERR_INVALID_REQUEST, "product must be one of: " + ", ".join(FLEET_LIST_PRODUCTS))
    else:
        if product not in FLEET_PRODUCTS:
            return reply_err(400, ERR_INVALID_REQUEST, "product must be one of: " + ", ".join(FLEET_PRODUCTS))
    if product != "sandbox" and not is_operator(owner, context):
        return reply_err(403, ERR_FORBIDDEN, "fleets for products other than sandbox require the stack's operator role")
    ctl = get("CTL#fleets")
    if ctl is None:
        return reply_err(503, ERR_UNAVAILABLE, "fleet catalog unavailable (controller starting)")
    all_fleets = ctl.get("fleets") or []
    all_flex = ctl.get("flex") or {}
    if len(parts) == 2:
        if product == "all":
            return reply(200, {"fleets": [public_fleet(f) for f in all_fleets], "flex": all_flex})
        matched = [public_fleet(f) for f in all_fleets if f.get("product") == product]
        return reply(200, {"fleets": matched, "flex": all_flex.get(product)})
    name = parts[2]
    match = next((f for f in all_fleets
                  if f.get("product") == product and (f.get("name") == name or f.get("key") == name)), None)
    if match is None:
        return reply_err(404, ERR_NOT_FOUND, 'fleet "%s" not found' % name)
    return reply(200, public_fleet(match))

# MicroVM images (roc stack images build; pkg/sandboxapi/images.go): this
# function writes each one's definition (I#<name>), runs-ond builds it and
# writes its state (IS#<name>). CI jobs run them with their secrets, so only
# the stack's operator role defines or deletes one; any caller lists them.
IMAGE = re.compile(r"[a-z][a-z0-9]*(-[a-z0-9]+)*")  # microvm.NamePattern
BUILTIN = "_builtin"                               # sandboxapi.BuiltinImage
BUILTIN_NAME = "built-in"  # its name in the API: reserved, never a definition's

def format_size_map(raw_sizes):
    out = {}
    for k, v in (raw_sizes or {}).items():
        if str(k).isdigit():
            label = MIB_TO_SIZE.get(int(k), str(k))
        else:
            label = str(k)
        out[label] = v
    return out

def format_size_list(mibs):
    return [MIB_TO_SIZE.get(n, str(n)) for n in sorted(mibs)]

def image_view(d, st):
    st = st or {}
    v = {
        "name": d["name"],
        "owner": d.get("owner", ""),
        "source": d.get("source", ""),
        "sizes": format_size_list(d.get("sizes") or []),
        "created_at": d.get("created") or None,
        "updated_at": d.get("updated") or None,
    }
    if d.get("rebuild"):
        v["rebuild"] = d["rebuild"]
    if d.get("deleting"):
        v["status"] = st.get("status") if st.get("status") in ("deleting", "deleted") else "deleting"
    elif (st.get("source") != d.get("source")
          or st.get("rebuild") != d.get("rebuild")
          or any(str(n) not in (st.get("sizes") or {}) for n in d.get("sizes") or [])):
        v["status"] = "queued"  # runs-ond has not seen this source, rebuild, or size asked for yet
    else:
        v["status"] = st.get("status") or "queued"
    if st:  # each size's state, of the source runs-ond saw last
        v["state"] = {"source": st.get("source", ""), "sizes": format_size_map(st.get("sizes")), "updated_at": st.get("updated") or None}
    return v

def image_define(event, owner):
    try:
        body = raw_body(event, 4096)
    except TooLarge:
        return reply_err(413, ERR_PAYLOAD_TOO_LARGE, "at most 4 KiB")
    except ValueError:
        return reply_err(400, ERR_INVALID_REQUEST, 'POST takes {"name", "source", "sizes"}')
    try:
        b = json.loads(body)
    except ValueError:
        b = None
    if not isinstance(b, dict) or set(b) - {"name", "source", "sizes", "force"}:
        return reply_err(400, ERR_INVALID_REQUEST, 'POST takes {"name", "source", "sizes"}')
    name, source, sizes, force = b.get("name"), b.get("source"), b.get("sizes"), b.get("force", False)
    if not is_type(force, bool):
        return reply_err(400, ERR_INVALID_REQUEST, "force: boolean")
    if not is_type(name, str) or len(name) > 24 or not IMAGE.fullmatch(name):
        return reply_err(400, ERR_INVALID_REQUEST, "name: lowercase letters, digits and dashes, at most 24, starting with a letter")
    if name == BUILTIN_NAME:
        return reply_err(400, ERR_INVALID_REQUEST, "name: built-in is the stack's own image")
    if not is_type(source, str) or not re.fullmatch(r"microvm/sources/%s/[0-9a-f]{64}\.zip" % re.escape(name), source):
        return reply_err(400, ERR_INVALID_REQUEST, "source: the key of the uploaded zip, microvm/sources/%s/<sha256>.zip" % name)
    if (not isinstance(sizes, list) or not sizes
            or not all(is_type(x, str) and x in SIZE_TO_MIB for x in sizes)
            or len(set(sizes)) != len(sizes)):
        return reply_err(400, ERR_INVALID_REQUEST, "sizes: list of unique sizes among " + ", ".join(LAMBDA_SIZES))
    mib_sizes = sorted(SIZE_TO_MIB[x] for x in sizes)
    t = iso(datetime.datetime.now(datetime.timezone.utc))
    old = get("I#" + name)
    d = {"name": name, "owner": owner, "source": source, "sizes": mib_sizes,
         "created": old["created"] if old and not old.get("deleting") else t, "updated": t}
    if force:
        d["rebuild"] = t
    elif old and not old.get("deleting") and old.get("source") == source and old.get("rebuild"):
        d["rebuild"] = old["rebuild"]
    ddb.put_item(TableName=TABLE, Item={"pk": {"S": "I#" + name}, "doc": {"S": json.dumps(d)}, "shard": {"S": shard(name, "I")}})
    sqs.send_message(QueueUrl=QUEUE, MessageBody=json.dumps({"op": "image", "id": name}))
    return reply(202, image_view(d, get("IS#" + name)))

def images():
    defs = live("I", lambda d: True)
    states = {}
    keys = [{"pk": {"S": "IS#" + n}} for n in [BUILTIN] + [d["name"] for d in defs]]
    for i in range(0, len(keys), 100):
        req = {TABLE: {"Keys": keys[i:i + 100], "ConsistentRead": True}}
        while req:
            out = ddb.batch_get_item(RequestItems=req)
            for item in out["Responses"].get(TABLE, []):
                states[item["pk"]["S"][3:]] = doc(item)
            req = out.get("UnprocessedKeys") or None
    found = [image_view(d, states.get(d["name"])) for d in sorted(defs, key=lambda d: d["name"])]
    return reply(200, {"images": [builtin_view(states.get(BUILTIN))] + found})

def builtin_view(st):
    st = st or {}
    mibs = sorted(int(k) for k in (st.get("sizes") or {}) if str(k).isdigit())
    return {"name": BUILTIN_NAME, "builtin": True, "status": st.get("status", "queued"),
            "sizes": format_size_list(mibs),
            "updated_at": st.get("updated") or None,
            "state": {"sizes": format_size_map(st.get("sizes")), "updated_at": st.get("updated") or None}}

def image_one(name, method, owner):
    if name == BUILTIN_NAME:
        if method == "DELETE":
            return reply_err(400, ERR_INVALID_REQUEST, "the built-in image is the stack's: it cannot be deleted")
        return reply(200, builtin_view(get("IS#" + BUILTIN)))
    d, st = get("I#" + name), get("IS#" + name)
    if d is None:
        return reply_err(404, ERR_NOT_FOUND, "no such image")
    if method == "DELETE" and not d.get("deleting"):
        t = datetime.datetime.now(datetime.timezone.utc)
        d.update({"deleting": True, "owner": owner, "updated": iso(t)})
        # Open until its TTL, as runs-ond keeps its deleted state.
        ddb.put_item(TableName=TABLE, Item={"pk": {"S": "I#" + name}, "doc": {"S": json.dumps(d)},
                                            "shard": {"S": shard(name, "I")}, "ttl": {"N": str(int(t.timestamp()) + 86400)}})
        sqs.send_message(QueueUrl=QUEUE, MessageBody=json.dumps({"op": "image", "id": name}))
        return reply(202, image_view(d, st))
    return reply(200 if method == "GET" else 202, image_view(d, st))

_operator = []
_account = []

def operator_arn():
    """The operator role's ARN, from the stack's CLI settings (the role
    attaches this API's user policy, so the function cannot name it)."""
    if not _operator:
        v = json.loads(ssm.get_parameter(Name="/runs-on/%s/cli" % STACK)["Parameter"]["Value"])
        _operator.append((v.get("roles") or {}).get("operator") or "")
    return _operator[0]

def operator():
    arn = operator_arn()
    return arn.rsplit("/", 1)[-1] if arn else ""

def account_info(context=None):
    if not _account:
        arn = getattr(context, "invoked_function_arn", "") if context is not None else ""
        parts = arn.split(":", 5) if arn else []
        if len(parts) >= 5 and parts[0] == "arn" and parts[1] and parts[4]:
            _account.append((parts[1], parts[4]))
        else:
            rparts = operator_arn().split(":", 5)
            if len(rparts) >= 5 and rparts[0] == "arn" and rparts[1] and rparts[4]:
                _account.append((rparts[1], rparts[4]))
            else:
                return ("", "")
    return _account[0]

def is_operator(owner, context=None):  # owner: arn:<partition>:sts::<account>:assumed-role/<name>
    name = operator()
    partition, account_id = account_info(context)
    return bool(name and partition and account_id) and owner == "arn:%s:sts::%s:assumed-role/%s" % (partition, account_id, name)

MICROVM_DISABLED_ERR = "Lambda MicroVMs are not enabled on this stack (enable github or sandbox in Products)"

def images_route(event, parts, method, owner, context=None):
    if not MICROVM_ROLES[False]:
        if method in ("PUT", "POST", "DELETE"):
            return reply_err(400, ERR_INVALID_REQUEST, MICROVM_DISABLED_ERR)
        if method == "GET":
            return reply(200, {"images": []}) if len(parts) == 2 else reply_err(404, ERR_NOT_FOUND, "no such image")
        return (reply_err(405, ERR_INVALID_REQUEST, "GET or POST", {"allow": "GET, POST"}) if len(parts) == 2
                else reply_err(405, ERR_INVALID_REQUEST, "GET or DELETE", {"allow": "GET, DELETE"}))
    if method in ("POST", "DELETE") and not is_operator(owner, context):
        return reply_err(403, ERR_FORBIDDEN, "images are defined and deleted by the stack's operator role (roc stack images build|rm --role operator)")
    if len(parts) == 2:
        if method == "POST":
            return image_define(event, owner)
        if method == "GET":
            return images()
        return reply_err(405, ERR_INVALID_REQUEST, "GET or POST", {"allow": "GET, POST"})
    if not IMAGE.fullmatch(parts[2]) or len(parts[2]) > 24:
        return reply_err(404, ERR_NOT_FOUND, "no such image")
    if method in ("GET", "DELETE"):
        return image_one(parts[2], method, owner)
    return reply_err(405, ERR_INVALID_REQUEST, "GET or DELETE", {"allow": "GET, DELETE"})

def is_workload_caller(user_arn, user_id):
    role_id = (user_id or "").split(":", 1)[0]
    if role_id and role_id in WORKLOAD_ROLE_IDS:
        return True
    if ":assumed-role/" in user_arn:
        role_name = user_arn.split(":assumed-role/", 1)[1].split("/", 1)[0]
        if role_name.startswith("%s.%s." % (STACK, REGION)):
            return True
    return False

def handler(event, context):
    ctx = event.get("requestContext") or {}
    method = (ctx.get("http") or {}).get("method", "")
    iam = (ctx.get("authorizer") or {}).get("iam") or {}
    owner = iam.get("userArn", "")
    if not owner:
        return reply_err(403, ERR_FORBIDDEN, "sign the request (AWS SigV4, service lambda)")
    if is_workload_caller(owner, iam.get("userId", "")):
        return reply_err(403, ERR_FORBIDDEN, "stack workload roles cannot call the sandbox API")
    # Callers change their own requests: those of their IAM user, or of
    # their role whatever the session. ?all=true lists everyone's.
    if ":assumed-role/" in owner:
        owner = owner.rsplit("/", 1)[0]
    parts = [p for p in (event.get("rawPath") or "").split("/") if p]
    if parts[:2] not in (["v1", "sandboxes"], ["v1", "fleets"], ["v1", "images"]) or len(parts) > 3:
        return reply_err(404, ERR_NOT_FOUND, "not found: /v1/sandboxes[/<rq-id>], /v1/fleets[/<name>], or /v1/images[/<name>]")
    qs = event.get("queryStringParameters") or {}
    try:
        if parts[1] == "fleets":
            return fleets_route(parts, method, owner, qs, context)
        if parts[1] == "images":
            return images_route(event, parts, method, owner, context)
        if len(parts) == 2:
            if method == "POST":
                return create(event, owner)
            if method == "GET":
                return listing(owner, qs)
            return reply_err(405, ERR_INVALID_REQUEST, "GET or POST", {"allow": "GET, POST"})
        if not ID.fullmatch(parts[2]):
            return reply_err(404, ERR_NOT_FOUND, "no such sandbox")
        if method in ("GET", "DELETE", "PATCH"):
            return one(event, parts[2], method, owner, context)
        return reply_err(405, ERR_INVALID_REQUEST, "GET, DELETE or PATCH", {"allow": "GET, DELETE, PATCH"})
    except Exception as e:  # AWS pushback or an outage: the caller retries
        print("error:", type(e).__name__, e)
        return reply_err(503, ERR_UNAVAILABLE, "try again")
