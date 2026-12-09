import base64, json, os, re
import boto3

sqs = boto3.client("sqs")
KEEP = ("x-github-event", "x-github-delivery", "x-hub-signature-256")
# runs-ond acts on these alone; other events are acknowledged and dropped.
EVENTS = ("workflow_job", "installation", "ping")
SIG = re.compile(r"sha256=[0-9a-f]{64}")
MAX_RAW_B64 = 340_000  # >250 KB decoded

def handler(event, _):
    ctx = event.get("requestContext") or {}
    method = (ctx.get("http") or {}).get("method") or event.get("httpMethod", "")
    if method and method != "POST":
        return {"statusCode": 405, "headers": {"allow": "POST"}}
    headers = {k.lower(): v for k, v in (event.get("headers") or {}).items() if k.lower() in KEEP}
    if not SIG.fullmatch(headers.get("x-hub-signature-256") or ""):
        return {"statusCode": 401}
    ev = headers.get("x-github-event")
    if ev not in EVENTS:
        return {"statusCode": 204}
    # installation is an optional fast wakeup and large orgs can exceed SQS's 250 KB cap.
    too_large = {"statusCode": 204 if ev == "installation" else 413}
    body = event.get("body") or ""
    if event.get("isBase64Encoded"):
        if len(body) > MAX_RAW_B64:
            return too_large
        try:
            body = base64.b64decode(body, validate=True).decode("utf-8")
        except (ValueError, UnicodeDecodeError):
            return {"statusCode": 400}
    elif len(body.encode()) > 250_000:
        return too_large
    msg = json.dumps({"headers": headers, "body": body})
    if len(msg.encode()) > 250_000:
        return too_large
    sqs.send_message(QueueUrl=os.environ["QUEUE_URL"], MessageBody=msg)
    return {"statusCode": 202}
