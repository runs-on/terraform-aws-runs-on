# The stack dashboard's board: a CloudWatch custom widget (viewers need
# lambda:InvokeFunction on this function). widgetContext.params.view picks
# what it renders:
# - running: the work running now, by GitHub run, from the row the
#   controller writes whole every 30 s (CTL#running, cmd/runs-ond/running.go).
#   Every field is optional here: a field the controller adds or drops needs
#   no change to read the others.
# - spend: what the stack's sandboxes cost per day over 30 days and today
#   so far, from Cost Explorer: the instances and volumes tagged with the
#   cost allocation tag, in the stack's account and region. Each Cost
#   Explorer request costs $0.01, so the answer is kept 6 hours, within its
#   UTC day (BOARD#spend), whoever looks.
import datetime as dt, html, json, os, time
import boto3

ddb = boto3.client("dynamodb")
ce = boto3.client("ce")  # its partition's one endpoint, whatever the region
TABLE, STACK, REGION, COST_TAG = os.environ["TABLE"], os.environ["STACK"], os.environ["AWS_REGION"], os.environ.get("COST_TAG", "").strip()
SPEND_EVERY, ERROR_EVERY = 6 * 3600, 3600  # seconds a Cost Explorer answer, or its refusal, is kept
STALE = 120  # seconds without a new row: the controller is not writing
KINDS = {"github-webhook": "GitHub", "github-scaleset": "GitHub", "sandbox": "API sandbox", "claude-code": "Claude Code"}
DOCS = """## RunsOn board
The stack's running work, or its daily spend.
```
view: running   # or spend
```
"""
STYLE = ("<style>th{text-align:left}.n{text-align:right}.dim{color:#687078}.warn{font-weight:bold}td,th{padding:2px 8px}"
         "svg text{font:11px sans-serif;fill:#414d5c}</style>")


def handler(event, context):
    if event.get("describe"):
        return DOCS
    w = event.get("widgetContext") or {}
    view = (w.get("params") or {}).get("view")
    now = time.time()
    if view == "running":
        return STYLE + running(get("CTL#running"), now, offset(w))
    if view == "spend":
        account = context.invoked_function_arn.split(":")[4]  # an organization's payer sees its members' costs too
        return STYLE + spend(spend_doc(now, account), now, w.get("width") or 600, w.get("height") or 300)
    return "<p>Unknown view %s: running or spend.</p>" % html.escape(repr(view))


def get_raw(pk):
    out = ddb.get_item(TableName=TABLE, Key={"pk": {"S": pk}}, ConsistentRead=True)
    return out["Item"]["doc"]["S"] if "Item" in out else None


def get(pk):
    raw = get_raw(pk)
    return json.loads(raw) if raw else None


def offset(w):
    """The dashboard's time zone, in minutes east of UTC (offsetISO: +01:00)."""
    iso = (w.get("timezone") or {}).get("offsetISO") or "+00:00"
    try:
        sign = -1 if iso[0] == "-" else 1
        h, m = iso.lstrip("+-").split(":")
        return sign * (int(h) * 60 + int(m))
    except (ValueError, IndexError):
        return 0


def epoch(s):
    """An RFC 3339 time from Go (nanoseconds, Z) as seconds."""
    return dt.datetime.fromisoformat(s).timestamp()


def ago(seconds):
    seconds = max(0, int(seconds))
    if seconds < 60:
        return "%ds" % seconds
    if seconds < 3600:
        return "%dm" % (seconds // 60)
    return "%dh%02dm" % (seconds // 3600, seconds % 3600 // 60)


def link(url, text):
    text = html.escape(text)
    if url.startswith("https://"):
        return '<a href="%s" target="_blank" rel="noopener">%s</a>' % (html.escape(url, quote=True), text)
    return text


def running(d, now, tz):
    if d is None:
        return "<p>No word from the controller yet: it writes what runs every 30 s.</p>"
    at = epoch(d["at"]) if d.get("at") else 0
    head = "<p>This stack: <b>%d</b> machines, <b>%d</b> EC2 vCPUs, <b>%d</b> running work" % (d.get("machines", 0), d.get("vcpus", 0), d.get("busy", 0))
    if now - at > STALE:
        head += ' <span class="warn">(as of %s ago: the controller has not written since; see the Alarms)</span>' % ago(now - at)
    head += ".</p>"
    runs = d.get("runs") or []
    if not runs:
        return head + '<p class="dim">No work running.</p>'
    rows = []
    for r in runs:
        kind = KINDS.get(r.get("kind"), r.get("kind") or "")
        url = r.get("url") or ""
        work = link(url, r["repo"]) if r.get("repo") else link(url, url or kind)
        started = epoch(r["started"]) if r.get("started") else 0
        local = time.strftime("%H:%M" if now - started < 86400 else "%b %d %H:%M", time.gmtime(started + tz * 60)) if started else ""
        rows.append("<tr><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td class=n>%d</td><td class=n>%d</td><td>%s</td><td class=n>%s</td></tr>" % (
            work, html.escape(r.get("workflow") or ""), html.escape(r.get("branch") or ""), html.escape(kind),
            r.get("machines", 0), r.get("vcpus", 0), local, ago(now - started) if started else ""))
    more = '<p class="dim">And %d more runs.</p>' % d["more"] if d.get("more") else ""
    return (head + "<table><tr><th>Work</th><th>Workflow</th><th>Branch</th><th>Kind</th><th class=n>Machines</th>"
            "<th class=n>vCPUs</th><th>Started</th><th class=n>Age</th></tr>" + "".join(rows) + "</table>" + more +
            '<p class="dim">vCPUs count EC2 instances: Lambda MicroVMs and BYOC hosts\' guests count as machines only.</p>')


def day(t):
    return dt.datetime.fromtimestamp(t, dt.timezone.utc).date()


def spend_doc(now, account):
    """The cached answer, or a new one when it is older than SPEND_EVERY
    (ERROR_EVERY for a refusal) or from an earlier UTC day."""
    if not COST_TAG:
        return {"error": "no cost allocation tag (CostAllocationTag): the stack tags nothing to count"}
    today = day(now)
    raw = get_raw("BOARD#spend")
    d = json.loads(raw) if raw else None
    if d and d.get("tag") == COST_TAG and day(d.get("at", 0)) == today and now - d["at"] < (ERROR_EVERY if d.get("error") else SPEND_EVERY):
        return d
    d = {"at": now, "tag": COST_TAG}
    try:
        out = ce.get_cost_and_usage(
            TimePeriod={"Start": str(today - dt.timedelta(days=30)), "End": str(today + dt.timedelta(days=1))},
            Granularity="DAILY", Metrics=["BlendedCost"],
            Filter={"And": [{"Tags": {"Key": COST_TAG, "Values": [STACK]}},
                            {"Dimensions": {"Key": "REGION", "Values": [REGION]}},
                            {"Dimensions": {"Key": "LINKED_ACCOUNT", "Values": [account]}}]})
        d["days"] = [{"day": r["TimePeriod"]["Start"], "usd": float(r["Total"]["BlendedCost"]["Amount"])} for r in out["ResultsByTime"]]
    except Exception as e:  # botocore's ClientError, or no answer at all
        err = getattr(e, "response", {}).get("Error", {})
        d["error"] = "Cost Explorer: %s" % (err.get("Code") or type(e).__name__) + (": " + err["Message"] if err.get("Message") else "")
    # A refusal replaces only the answer read above: not one another viewer
    # has written since.
    unchanged = ({"ConditionExpression": "#d = :old", "ExpressionAttributeNames": {"#d": "doc"},
                  "ExpressionAttributeValues": {":old": {"S": raw}}} if raw else {"ConditionExpression": "attribute_not_exists(pk)"})
    try:
        ddb.put_item(TableName=TABLE, Item={"pk": {"S": "BOARD#spend"}, "doc": {"S": json.dumps(d)},
                                            "ttl": {"N": str(int(now) + 2 * 86400)}}, **(unchanged if "error" in d else {}))
    except Exception as e:
        if getattr(e, "response", {}).get("Error", {}).get("Code") != "ConditionalCheckFailedException":
            raise
        return get("BOARD#spend") or d
    return d


def spend(d, now, width, height):
    if d.get("error"):
        return "<p>No spend: %s.</p>" % html.escape(d["error"])
    days = d.get("days") or []
    if not days:
        return "<p>No spend yet.</p>"
    today = dt.datetime.fromtimestamp(now, dt.timezone.utc).date().isoformat()
    full = [x for x in days if x["day"] != today]
    now_usd = sum(x["usd"] for x in days if x["day"] == today)
    head = "<p>Last 30 days: <b>$%.2f</b>. Yesterday: <b>$%.2f</b>. Today so far: <b>$%.2f</b> (UTC days).</p>" % (
        sum(x["usd"] for x in full), full[-1]["usd"] if full else 0, now_usd)
    note = ('<p class="dim">Instances and volumes tagged %s=%s in %s, from Cost Explorer (estimates, up to a day late), read %s ago.%s</p>' % (
        html.escape(COST_TAG), html.escape(STACK), html.escape(REGION), ago(now - d["at"]),
        " Every day is $0: is the tag active as a cost allocation tag (Billing, Cost allocation tags)?" if not any(x["usd"] for x in days) else ""))
    if not any(x["usd"] for x in days):  # no bars to draw
        return head + note
    return head + chart(days, today, max(300, width - 20), max(120, height - 110)) + note


def chart(days, today, w, h):
    """Bars by day; today's, not over, is hatched and labelled, not coloured apart."""
    top = max(x["usd"] for x in days) or 1
    left, bottom, gap = 44, 16, 2
    bw = (w - left) / len(days)
    out = ['<svg width="%d" height="%d" viewBox="0 0 %d %d" role="img">' % (w, h + bottom, w, h + bottom),
           '<defs><pattern id="t" width="4" height="4" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">'
           '<rect width="2" height="4" fill="#0972d3"/></pattern></defs>',
           '<text x="0" y="10">$%.2f</text><text x="0" y="%d">$0</text>' % (top, h),
           '<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="#c6c6cd"/>' % (left, h, w, h)]
    for i, x in enumerate(days):
        bh = x["usd"] / top * (h - 4)
        fill = "url(#t)" if x["day"] == today else "#0972d3"
        out.append('<rect x="%.1f" y="%.1f" width="%.1f" height="%.1f" fill="%s" stroke="#0972d3" stroke-width="%s"><title>%s: $%.2f%s</title></rect>' % (
            left + i * bw + gap / 2, h - bh, max(1, bw - gap), bh, fill, "1" if x["day"] == today else "0",
            x["day"], x["usd"], " so far" if x["day"] == today else ""))
        if i == len(days) - 1:  # the last day, its label's end at the edge
            out.append('<text x="%d" y="%d" text-anchor="end">%s</text>' % (w, h + bottom - 2, "today" if x["day"] == today else x["day"][5:]))
        elif (len(days) - 1 - i) % 7 == 0:  # then a week apart
            out.append('<text x="%.1f" y="%d">%s</text>' % (left + i * bw, h + bottom - 2, x["day"][5:]))
    return "".join(out) + "</svg>"
