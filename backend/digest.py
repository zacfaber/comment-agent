"""The agent half. EventBridge wakes this every morning.

One rule: anything on the watchlist that hasn't been drafted yet gets drafted and mailed.
Nothing waiting means no email. No streak, no nag, no filler -- an inbox that only ever
contains real work is worth more than one that arrives daily.

Nothing is ever posted. The email is a clipboard.
"""

import html
import json
import os
import time

import boto3
from boto3.dynamodb.conditions import Key

from app import generate

TABLE = os.environ["TABLE_NAME"]
RECIPIENT = os.environ["DIGEST_TO"]
SENDER = os.environ["DIGEST_FROM"]

table = boto3.resource("dynamodb").Table(TABLE)
ses = boto3.client("ses")

def pending():
    res = table.query(
        KeyConditionExpression=Key("pk").eq("watch"),
        ScanIndexForward=False,
        Limit=10,
    )
    return [i for i in res.get("Items", []) if not i.get("drafted")]


def mark_drafted(sk):
    table.update_item(
        Key={"pk": "watch", "sk": sk},
        UpdateExpression="SET drafted = :t",
        ExpressionAttributeValues={":t": True},
    )


def build_sections():
    """Returns (sections, sks_to_mark). Nothing is marked drafted here -- that only
    happens once the email is actually out the door."""
    sections, sks = [], []
    for item in pending():
        drafts = generate(
            item.get("mode", "comment"),
            item["text"],
            "dry",
            3,
            author=item.get("author"),
        )
        sections.append({
            "heading": item.get("author", "someone in your network"),
            "context": item["text"][:400],
            "drafts": drafts,
        })
        sks.append(item["sk"])
    return sections, sks


def render(sections):
    head = "New activity on things you're watching. Copy, tweak, post on your own time."
    parts = [f"""<div style="font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;
        max-width:640px;margin:0 auto;padding:24px;color:#111">
        <div style="font-size:13px;letter-spacing:.08em;text-transform:uppercase;color:#6b7280">Comment Agent</div>
        <h1 style="font-size:22px;margin:6px 0 4px">Your drafts for today</h1>
        <p style="color:#4b5563;font-size:15px;margin:0 0 24px">{html.escape(head)}</p>"""]

    for s in sections:
        parts.append(f"""<div style="border-top:1px solid #e5e7eb;padding-top:18px;margin-top:18px">
            <div style="font-weight:600;font-size:15px">{html.escape(str(s['heading']))}</div>
            <div style="color:#6b7280;font-size:13px;line-height:1.5;margin:6px 0 14px">
                {html.escape(str(s['context']))}</div>""")
        for d in s["drafts"]:
            parts.append(f"""<div style="background:#f9fafb;border:1px solid #e5e7eb;border-radius:10px;
                padding:14px 16px;margin-bottom:10px;font-size:15px;line-height:1.55">
                {html.escape(str(d))}</div>""")
        parts.append("</div>")

    parts.append("""<p style="color:#9ca3af;font-size:12px;margin-top:28px;line-height:1.5">
        Comment Agent never posts anything. These are drafts. You decide what's worth saying.</p></div>""")
    return "".join(parts)


def handler(_event, _ctx):
    sections, sks = build_sections()
    if not sections:
        # Nothing waiting. Send nothing. A daily email you can ignore is worse than none.
        return {"sent": 0, "skipped": "nothing queued"}

    n = len(sections)
    ses.send_email(
        Source=SENDER,
        Destination={"ToAddresses": [RECIPIENT]},
        Message={
            "Subject": {"Data": f"Comment Agent: {n} thread{'s' if n > 1 else ''} waiting on you"},
            "Body": {"Html": {"Data": render(sections)}},
        },
    )
    # Only now. If SES throws, the thread stays queued and tomorrow tries again.
    for sk in sks:
        mark_drafted(sk)
    return {"sent": n}
