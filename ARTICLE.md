# Weekend Annoying Task Challenge: Comment Agent

**Tag:** `#productivity`

---

## Vision & What the App Does

LinkedIn recently shipped a "this is AI slop" button. That button exists because the
comment sections got flooded with generated text that says nothing — "Great insight!",
"This is spot on!", "Couldn't agree more!" — and everyone can tell.

Here's the annoying part of my week that sits right underneath that problem. Replying to
every comment on a post is the single thing that most reliably grows it. It's also
genuinely time-consuming, and it's the first thing that gets dropped when I have class,
work, and a Student Builder Group to run. So the comments sit there. The post dies. And
the tools that promise to fix this are the exact tools that produced the slop button.

**Comment Agent** is a drafting tool for the other outcome. You paste in a comment somebody
left on your post, or a post you want to comment on, pick a tone, and get three genuinely
different drafts written in your voice. You copy the one that's actually true and paste it
into LinkedIn yourself.

The constraint that shapes the whole thing: **it never posts anything.** No OAuth, no
write access, no automation into the feed. It's a clipboard, not a bot. That's not a
limitation I worked around, it's the product. The moment a tool can post for you, it
starts posting things you didn't mean.

The second half is an agent. Hit *Watch this thread* on anything and a scheduled Lambda
drafts it overnight and emails you at 7am Pacific. If nothing is queued, **you get no
email.** That was a real design decision I'll come back to.

## How You Built It

I started with a much bigger idea: an app that *monitors* your LinkedIn, watches for new
comments on your posts, and drafts replies automatically.

That idea died in about twenty minutes of research, and it's the most useful thing I
learned this weekend. **LinkedIn has no API that lets a third-party app read your feed,
your posts' comments, or your network's activity.** Sign-In-with-LinkedIn returns your own
profile and nothing else. Feed and comment access is partner-tier, gated behind a company
page and an approval process measured in weeks. Scraping it would violate their terms and
risk the account I'm trying to grow.

So the input is a paste box. On purpose.

I want to be straight about a wrong turn, because it's the most interesting part of the
build. My first version had an empty-state feature: if your watchlist was empty, the
morning email would still arrive with "five comments you could leave today," generated
from five scenarios I had hardcoded into the source. Fictional posts. Invented people.

It demoed beautifully. It was also the exact thing I built this app to argue against —
generated text with no real input behind it, produced on a schedule so a number stays
green. I deleted it. Now if nothing is queued, no email goes out. That is a worse
engagement metric and a much better product, and I'd rather ship the honest version.

Three bugs worth passing along, all found by actually calling the deployed endpoints
instead of trusting that the code looked right:

1. **`temperature` and `topP` can't both be set** on current Anthropic models via the
   Bedrock Converse API. It throws `ValidationException`. Every draft request was failing
   until I dropped `topP`.
2. **DynamoDB returns every number as a `Decimal`,** and `json.dumps` refuses to serialize
   it. My `GET /watch` route returned a 500 the first time an item had a TTL on it. Fixed
   with a small `default=` encoder.
3. **The digest marked items as "drafted" before the email sent.** If SES failed, the
   draft was destroyed and the thread was marked done. I moved the update to after SES
   accepts, so a failure costs a retry instead of the work.

The prompt layer is the actual product, and it's about 90 lines. Most of it is a list of
things the model must never do — no "I'm thrilled to share," no "Here's the thing," no
rocket emoji, no bullet lists, no closing with "Thoughts?", no restating the post back at
the author before saying anything. The negative space did far more for output quality than
any instruction about what to write.

## AWS Services Used / Architecture Overview

```
                    ┌──────────────────────────────┐
   Browser ────────▶│  S3 (static website)         │
                    └──────────────────────────────┘
       │
       │  fetch()
       ▼
┌──────────────────┐     ┌─────────────────┐     ┌──────────────────────┐
│  API Gateway     │────▶│  Lambda         │────▶│  Bedrock             │
│  (HTTP API)      │     │  comment-agent-api   │     │  Claude Sonnet 4.5   │
│  throttled 2 r/s │     └────────┬────────┘     └──────────────────────┘
└──────────────────┘              │
                                  ▼
                       ┌──────────────────────┐
                       │  DynamoDB            │
                       │  watchlist, 30d TTL  │
                       └──────────┬───────────┘
                                  │
┌──────────────────┐              ▼
│  EventBridge     │     ┌─────────────────┐     ┌──────────┐
│  cron(0 14 * *)  │────▶│  Lambda         │────▶│  SES     │───▶ inbox
│  = 7am Pacific   │     │  comment-agent-digest│     └──────────┘
└──────────────────┘     └─────────────────┘
```

- **Amazon Bedrock** — Claude Sonnet 4.5 via the Converse API, for every draft.
- **AWS Lambda** — two functions off one 8KB zip. `comment-agent-api` serves the routes;
  `comment-agent-digest` is the agent. No dependencies; boto3 ships in the runtime.
- **Amazon API Gateway** — HTTP API, one `$default` route. The Lambda does its own routing
  on `rawPath`. Stage throttled to 2 req/s, burst 5, because the endpoint is public and
  every call spends tokens.
- **Amazon DynamoDB** — the watchlist. On-demand billing, `ttl` attribute so watched
  threads expire after 30 days and the table cleans itself out.
- **Amazon EventBridge** — **this is how the agent is triggered.** A scheduled rule,
  `cron(0 14 * * ? *)` (14:00 UTC = 7am Pacific), invokes `comment-agent-digest` daily. No
  server, no polling loop, no always-on compute.
- **Amazon SES** — sends the morning digest.
- **Amazon S3** — hosts the front end. One HTML file, no build step, no framework.
- **AWS IAM** — one scoped execution role: Bedrock invoke, one table by ARN, SES send,
  logs.

The whole thing deploys from a single idempotent bash script that creates what's missing
and updates what exists, then prints the live URLs.

## What You Learned

**Test the deployed thing, not the code.** All three of my bugs were invisible in review
and obvious the instant I `curl`ed the real endpoint. The `Decimal` one in particular only
appeared after a record had aged enough to matter.

**Listing a Bedrock model proves nothing about access.** `list-inference-profiles` happily
returns models my account can't invoke. The only test is a real one-token `converse` call.
I also found that a model I'd assumed was my fallback had been retired out from under me —
it now returns "marked by provider as Legacy." Verify, don't assume.

**SES sandbox will bite you in production, not at deploy time.** In sandbox, both sender
*and* recipient must be verified identities. My deploy script now checks verification
status and triggers the email, but clicking the link is a human step that can't be
automated — so the code has to treat a send failure as retryable rather than fatal.

**The hardest engineering decision this weekend wasn't technical.** It was deleting a
feature that demoed well because it was dishonest. An empty state that fabricates its own
content to keep an email streak alive is exactly the behavior that got the "AI slop"
button built in the first place. Building an anti-slop tool that quietly generates slop on
a schedule would have been a very funny thing to ship by accident.

Coming from four years in restaurant kitchens before I got into cloud, the instinct
transfers directly: you don't plate something you wouldn't eat, and you don't send it just
because the ticket is up.

## Link to App and Repo

**Live app:** http://comment-agent-site-395840094720.s3-website-us-east-1.amazonaws.com
**Source:** https://github.com/zacfaber/comment-agent

Paste any LinkedIn comment or post into the box and hit *Draft it*. Nothing is stored
unless you explicitly hit *Watch this thread*, and nothing is ever posted anywhere.

The repo includes `infra/deploy.sh`, which brings the entire stack up from an empty
account — IAM role, DynamoDB table, both Lambdas, the HTTP API, the EventBridge schedule,
SES verification, and the S3 site — and is safe to re-run.
