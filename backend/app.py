"""Comment Agent API. One Lambda, three routes, behind an HTTP API."""

import hmac
import json
import os
import re
import time
import uuid
from decimal import Decimal

import boto3
from boto3.dynamodb.conditions import Key

from voice import build_prompt

MODEL_ID = os.environ.get("MODEL_ID", "us.anthropic.claude-sonnet-4-5-20250929-v1:0")
TABLE = os.environ["TABLE_NAME"]
# The watchlist is the owner's alone. No token configured means nobody gets in.
OWNER_TOKEN = os.environ.get("OWNER_TOKEN", "")
TONES_OK = {"dry", "warm", "contrarian", "technical", "kitchen"}

bedrock = boto3.client("bedrock-runtime")
table = boto3.resource("dynamodb").Table(TABLE)

CORS = {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Headers": "content-type,x-owner-token",
    "Access-Control-Allow-Methods": "GET,POST,DELETE,OPTIONS",
    "Content-Type": "application/json",
}


def encode(obj):
    """DynamoDB hands back Decimal for every number. json.dumps refuses them."""
    if isinstance(obj, Decimal):
        return int(obj) if obj % 1 == 0 else float(obj)
    raise TypeError(f"cannot serialize {type(obj).__name__}")


def reply(code, body):
    return {"statusCode": code, "headers": CORS, "body": json.dumps(body, default=encode)}


def is_owner(event):
    headers = {k.lower(): v for k, v in (event.get("headers") or {}).items()}
    given = headers.get("x-owner-token", "")
    return bool(OWNER_TOKEN) and hmac.compare_digest(given, OWNER_TOKEN)


def clamp_count(value):
    try:
        return max(1, min(int(value), 5))
    except (TypeError, ValueError):
        return 3


def parse_drafts(raw, count):
    """Models mostly return clean JSON. Mostly."""
    raw = raw.strip()
    raw = re.sub(r"^```(?:json)?\s*|\s*```$", "", raw).strip()
    try:
        out = json.loads(raw)
        if isinstance(out, list):
            return [str(x).strip() for x in out if str(x).strip()][:count]
    except json.JSONDecodeError:
        pass
    # Fall back to splitting on blank lines so a malformed response still ships something.
    chunks = [c.strip(" -*\n") for c in re.split(r"\n\s*\n", raw) if c.strip()]
    return chunks[:count] or [raw]


def generate(mode, text, tone, count, persona=None, author=None):
    prompt = build_prompt(mode, text, tone, count, persona, author)
    res = bedrock.converse(
        modelId=MODEL_ID,
        messages=[{"role": "user", "content": [{"text": prompt}]}],
        # Temperature only -- newer Anthropic models reject temperature and topP together.
        inferenceConfig={"maxTokens": 1500, "temperature": 0.9},
    )
    return parse_drafts(res["output"]["message"]["content"][0]["text"], count)


def handler(event, _ctx):
    method = event.get("requestContext", {}).get("http", {}).get("method", "GET")
    path = event.get("rawPath", "/")

    if method == "OPTIONS":
        return reply(200, {})

    try:
        body = json.loads(event.get("body") or "{}")
    except json.JSONDecodeError:
        return reply(400, {"error": "body was not valid JSON"})

    try:
        if path == "/draft" and method == "POST":
            text = (body.get("text") or "").strip()
            if len(text) < 15:
                return reply(400, {"error": "Paste a bit more -- there's nothing to react to yet."})
            drafts = generate(
                body.get("mode", "comment"),
                text[:6000],
                body.get("tone", "dry"),
                clamp_count(body.get("count", 3)),
                body.get("persona"),
                body.get("author"),
            )
            return reply(200, {"drafts": drafts})

        if path == "/watch" and not is_owner(event):
            return reply(403, {"error": "The watchlist is private."})

        if path == "/watch" and method == "POST":
            text = (body.get("text") or "").strip()
            if len(text) < 15:
                return reply(400, {"error": "Nothing to watch."})
            item = {
                "pk": "watch",
                "sk": f"{int(time.time())}#{uuid.uuid4().hex[:8]}",
                "text": text[:6000],
                "author": (body.get("author") or "someone in your network").strip()[:120],
                "mode": body.get("mode", "comment"),
                "tone": body.get("tone") if body.get("tone") in TONES_OK else "dry",
                "drafted": False,
                "ttl": int(time.time()) + 60 * 60 * 24 * 30,
            }
            table.put_item(Item=item)
            return reply(200, {"ok": True, "id": item["sk"]})

        if path == "/watch" and method == "GET":
            res = table.query(
                KeyConditionExpression=Key("pk").eq("watch"),
                ScanIndexForward=False,
                Limit=25,
            )
            return reply(200, {"items": res.get("Items", [])})

        if path == "/watch" and method == "DELETE":
            sk = body.get("id") or (event.get("queryStringParameters") or {}).get("id")
            if not sk:
                return reply(400, {"error": "missing id"})
            table.delete_item(Key={"pk": "watch", "sk": sk})
            return reply(200, {"ok": True})

        return reply(404, {"error": f"no route for {method} {path}"})

    except Exception as exc:  # surface the real reason instead of a bare 502
        print(f"ERROR {method} {path}: {exc}")
        return reply(500, {"error": str(exc)})
