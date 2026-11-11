# Comment Agent

Replying to every comment is what actually grows a LinkedIn post, and it's the part nobody
has time for. Paste the thread, get drafts that sound like you. Nothing is ever posted for
you — the app is a clipboard, not an autopilot.

**Live** http://comment-agent-zacfaber.s3-website-us-east-1.amazonaws.com
**API** https://sffg13b1zh.execute-api.us-east-1.amazonaws.com
**Repo** https://github.com/zacfaber/comment-agent

## The two halves

**On demand.** Paste a comment someone left on your post, or a post you want to comment on.
Pick a tone. Get 3 distinct drafts, copy the one that's true.

**The morning agent.** Anything you hit *Watch this thread* on gets drafted overnight and
emailed at 7am Pacific. Nothing queued means no email — no streak, no nag, no filler.

## Shape

```
S3 static site ──▶ HTTP API ──▶ comment-agent-api ──▶ Bedrock (Claude Sonnet 4.5)
                                      └────────▶ DynamoDB  comment-agent-watchlist
Scheduler 7am PT ──▶ comment-agent-digest ──▶ Bedrock ──▶ SES ──▶ inbox
```

| File | What it is |
|---|---|
| `backend/voice.py` | The prompt layer. **This is the product** — the banned-phrases list does most of the work. |
| `backend/app.py` | Three routes: `POST /draft`, `POST/GET/DELETE /watch`. |
| `backend/digest.py` | The 7am agent. Drafts the watchlist, emails, marks done. |
| `frontend/index.html` | Whole UI, one file, no build step. `__API_BASE__` is swapped at deploy. |
| `infra/deploy.sh` | Creates or updates everything. Idempotent — run it as often as you like. |
| `infra/lambda-policy.json` | Bedrock, one table, SES, logs. |

## Deploying

```bash
bash infra/deploy.sh
```

Packages the Lambdas, syncs IAM, enables table TTL, wires the API and the schedule,
uploads the site, prints both URLs. Overrides:

```bash
MODEL_ID=us.anthropic.claude-opus-4-5-20251101-v1:0 DIGEST_EMAIL=you@example.com \
  bash infra/deploy.sh
```

## One manual step

SES is in sandbox on this account, so **both** the sender and the recipient must be a
verified address — here they're the same one. The deploy script triggers the verification
email; you click the link. Until then the digest raises and watched threads stay queued.

```bash
aws ses get-identity-verification-attributes --identities zacfaber@icloud.com
```

## Notes to self

- `/draft` is public. `/watch` needs an `x-owner-token` header that matches the Lambda's
  `OWNER_TOKEN`, so the watchlist and the morning email are yours alone. Deploy prints an
  `/#owner=…` link; open it once and the browser keeps the token. Visitors without it never
  see the Watch button.
- Spend guards: stage throttled to 2 req/s (burst 5), API Lambda capped at 2 concurrent
  executions, and a monthly AWS Budgets alert (`BUDGET_USD`, default $20) to the digest address.
- The digest runs on EventBridge Scheduler in `America/Los_Angeles`, so it's 7am year-round.
  It never retries on its own, and one failed draft doesn't sink the rest.
- Watched threads carry a 30-day `ttl`, so the table cleans itself out.
- `digest.py` marks an item `drafted` only *after* SES accepts the email. A send failure
  costs a retry, not the draft.
- Anthropic models reject `temperature` and `topP` in the same request. Temperature only.
- DynamoDB returns every number as `Decimal`, which `json.dumps` refuses. See `encode()`.

## What this deliberately does not do

The original idea was for it to *monitor* LinkedIn. LinkedIn has no API that lets an app
read your feed, your posts' replies, or your network's posts — that tier is partner-gated,
and scraping violates their terms. So the input is a paste box, on purpose. An earlier
version papered over this with five hardcoded fictional posts as an empty-state fallback;
that got cut, because a tool that invents its own input isn't monitoring anything.
