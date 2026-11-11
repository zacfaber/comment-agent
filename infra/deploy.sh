#!/usr/bin/env bash
# Deploys all of Comment Agent. Safe to run over and over -- it updates what exists
# and creates what doesn't. Prints the two URLs at the end.
set -euo pipefail

REGION=us-east-1
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
TABLE=comment-agent-watchlist
ROLE_NAME=comment-agent-lambda
ROLE_ARN="arn:aws:iam::${ACCOUNT}:role/${ROLE_NAME}"
API_FN=comment-agent-api
DIGEST_FN=comment-agent-digest
BUCKET=${SITE_BUCKET:-comment-agent-zacfaber}  # globally unique; deliberately not the account id
RULE=comment-agent-morning            # old EventBridge rule, removed below
SCHEDULE=comment-agent-morning
SCHED_ROLE=comment-agent-scheduler
BUDGET_USD=${BUDGET_USD:-20}
MODEL_ID=${MODEL_ID:-us.anthropic.claude-sonnet-4-5-20250929-v1:0}
EMAIL=${DIGEST_EMAIL:-zacfaber@icloud.com}
RUNTIME=python3.12

export AWS_PAGER=""
export AWS_DEFAULT_REGION=$REGION

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$ROOT/build"
say(){ printf "\n\033[1m==> %s\033[0m\n" "$1"; }

# ---------------------------------------------------------------- package ---
say "Packaging Lambda code"
rm -rf "$BUILD"; mkdir -p "$BUILD"
# boto3 ships in the Lambda runtime, so the zip is just our three files.
(cd "$ROOT/backend" && zip -q "$BUILD/fn.zip" app.py voice.py digest.py)
echo "  $(du -h "$BUILD/fn.zip" | cut -f1) -- app.py voice.py digest.py"

# ------------------------------------------------------------------- iam ----
say "Syncing IAM role"
if ! aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  aws iam create-role --role-name "$ROLE_NAME" --assume-role-policy-document '{
    "Version":"2012-10-17",
    "Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},
      "Action":"sts:AssumeRole"}]}' >/dev/null
  echo "  created $ROLE_NAME"
  sleep 10  # IAM is eventually consistent; Lambda will reject the role if we race it.
else
  echo "  reusing $ROLE_NAME"
fi
# The checked-in policy is a template -- no account number lives in the repo.
sed -e "s/__REGION__/$REGION/" -e "s/__ACCOUNT__/$ACCOUNT/" -e "s/__TABLE__/$TABLE/" \
  "$ROOT/infra/lambda-policy.json" > "$BUILD/policy.json"
aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name comment-agent-perms \
  --policy-document "file://$BUILD/policy.json"

# ------------------------------------------------------------------ ddb -----
say "Syncing table"
if ! aws dynamodb describe-table --table-name "$TABLE" >/dev/null 2>&1; then
  aws dynamodb create-table --table-name "$TABLE" \
    --attribute-definitions AttributeName=pk,AttributeType=S AttributeName=sk,AttributeType=S \
    --key-schema AttributeName=pk,KeyType=HASH AttributeName=sk,KeyType=RANGE \
    --billing-mode PAY_PER_REQUEST >/dev/null
  aws dynamodb wait table-exists --table-name "$TABLE"
  echo "  created $TABLE"
fi
if [ "$(aws dynamodb describe-time-to-live --table-name "$TABLE" \
        --query TimeToLiveDescription.TimeToLiveStatus --output text)" = "DISABLED" ]; then
  aws dynamodb update-time-to-live --table-name "$TABLE" \
    --time-to-live-specification "Enabled=true,AttributeName=ttl" >/dev/null
  echo "  enabled on 'ttl' -- watched threads now expire after 30 days"
else
  echo "  already on"
fi

# -------------------------------------------------------------- lambdas -----
deploy_fn(){ # name, handler, timeout, env
  local name=$1 handler=$2 timeout=$3 env=$4
  if aws lambda get-function --function-name "$name" >/dev/null 2>&1; then
    aws lambda update-function-code --function-name "$name" \
      --zip-file "fileb://$BUILD/fn.zip" >/dev/null
    aws lambda wait function-updated --function-name "$name"
    aws lambda update-function-configuration --function-name "$name" \
      --handler "$handler" --timeout "$timeout" --memory-size 512 \
      --environment "Variables={$env}" >/dev/null
    echo "  updated $name"
  else
    aws lambda create-function --function-name "$name" --runtime "$RUNTIME" \
      --role "$ROLE_ARN" --handler "$handler" --timeout "$timeout" --memory-size 512 \
      --environment "Variables={$env}" --zip-file "fileb://$BUILD/fn.zip" >/dev/null
    echo "  created $name"
  fi
  aws lambda wait function-updated --function-name "$name"
}

say "Deploying functions"
# The owner token gates the watchlist. Reuse the live one so redeploys don't log you out.
OWNER_TOKEN=${OWNER_TOKEN:-$(aws lambda get-function-configuration --function-name "$API_FN" \
  --query Environment.Variables.OWNER_TOKEN --output text 2>/dev/null || true)}
if [ -z "$OWNER_TOKEN" ] || [ "$OWNER_TOKEN" = "None" ]; then
  OWNER_TOKEN=$(openssl rand -hex 24)
  echo "  generated a new owner token"
fi
deploy_fn "$API_FN"    app.handler    60  "TABLE_NAME=$TABLE,MODEL_ID=$MODEL_ID,OWNER_TOKEN=$OWNER_TOKEN"
deploy_fn "$DIGEST_FN" digest.handler 300 "TABLE_NAME=$TABLE,MODEL_ID=$MODEL_ID,DIGEST_TO=$EMAIL,DIGEST_FROM=$EMAIL"

# Spend guards. Throttling caps rate, not money: reserved concurrency caps how many Bedrock
# calls can be in flight at once, and the digest never retries a failed morning on its own.
aws lambda put-function-concurrency --function-name "$API_FN" \
  --reserved-concurrent-executions 2 >/dev/null \
  && echo "  $API_FN capped at 2 concurrent" \
  || echo "  !! could not reserve concurrency (account limit too low?) -- throttle only"
aws lambda put-function-event-invoke-config --function-name "$DIGEST_FN" \
  --maximum-retry-attempts 0 >/dev/null
echo "  $DIGEST_FN: no automatic retries"

API_FN_ARN=$(aws lambda get-function --function-name "$API_FN" \
  --query Configuration.FunctionArn --output text)
DIGEST_FN_ARN=$(aws lambda get-function --function-name "$DIGEST_FN" \
  --query Configuration.FunctionArn --output text)

# ------------------------------------------------------------------ api -----
say "Wiring the HTTP API"
API_ID=$(aws apigatewayv2 get-apis --query "Items[?Name=='$API_FN'].ApiId" --output text)
if [ -z "$API_ID" ]; then
  API_ID=$(aws apigatewayv2 create-api --name "$API_FN" --protocol-type HTTP \
    --query ApiId --output text)
  echo "  created api $API_ID"
else
  echo "  reusing api $API_ID"
fi

INT_ID=$(aws apigatewayv2 get-integrations --api-id "$API_ID" \
  --query "Items[?IntegrationUri=='$API_FN_ARN'].IntegrationId" --output text)
if [ -z "$INT_ID" ]; then
  INT_ID=$(aws apigatewayv2 create-integration --api-id "$API_ID" \
    --integration-type AWS_PROXY --integration-uri "$API_FN_ARN" \
    --payload-format-version 2.0 --query IntegrationId --output text)
fi

# One catch-all route; app.py does its own routing on rawPath.
if [ -z "$(aws apigatewayv2 get-routes --api-id "$API_ID" \
           --query "Items[?RouteKey=='\$default'].RouteId" --output text)" ]; then
  aws apigatewayv2 create-route --api-id "$API_ID" --route-key '$default' \
    --target "integrations/$INT_ID" >/dev/null
fi

# Throttled hard on purpose: the endpoint is public and every call costs Bedrock tokens.
if aws apigatewayv2 get-stage --api-id "$API_ID" --stage-name '$default' >/dev/null 2>&1; then
  aws apigatewayv2 update-stage --api-id "$API_ID" --stage-name '$default' \
    --auto-deploy --default-route-settings 'ThrottlingRateLimit=2,ThrottlingBurstLimit=5' >/dev/null
else
  aws apigatewayv2 create-stage --api-id "$API_ID" --stage-name '$default' \
    --auto-deploy --default-route-settings 'ThrottlingRateLimit=2,ThrottlingBurstLimit=5' >/dev/null
fi

aws lambda add-permission --function-name "$API_FN" --statement-id apigw-invoke \
  --action lambda:InvokeFunction --principal apigateway.amazonaws.com \
  --source-arn "arn:aws:execute-api:${REGION}:${ACCOUNT}:${API_ID}/*" >/dev/null 2>&1 || true

API_URL="https://${API_ID}.execute-api.${REGION}.amazonaws.com"
echo "  $API_URL"

# --------------------------------------------------------------- schedule ---
say "Scheduling the morning agent"
# EventBridge Scheduler understands time zones, so 7am stays 7am across daylight saving.
if ! aws iam get-role --role-name "$SCHED_ROLE" >/dev/null 2>&1; then
  aws iam create-role --role-name "$SCHED_ROLE" --assume-role-policy-document '{
    "Version":"2012-10-17",
    "Statement":[{"Effect":"Allow","Principal":{"Service":"scheduler.amazonaws.com"},
      "Action":"sts:AssumeRole"}]}' >/dev/null
  echo "  created $SCHED_ROLE"
  sleep 10
fi
aws iam put-role-policy --role-name "$SCHED_ROLE" --policy-name invoke-digest \
  --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",
    \"Action\":\"lambda:InvokeFunction\",\"Resource\":\"$DIGEST_FN_ARN\"}]}"
SCHED_ARGS=(--name "$SCHEDULE" --schedule-expression 'cron(0 7 * * ? *)'
  --schedule-expression-timezone America/Los_Angeles
  --flexible-time-window Mode=OFF
  --target "{\"Arn\":\"$DIGEST_FN_ARN\",\"RoleArn\":\"arn:aws:iam::${ACCOUNT}:role/${SCHED_ROLE}\",\"RetryPolicy\":{\"MaximumRetryAttempts\":0}}")
if aws scheduler get-schedule --name "$SCHEDULE" >/dev/null 2>&1; then
  aws scheduler update-schedule "${SCHED_ARGS[@]}" >/dev/null
else
  ok=""
  for i in 1 2 3; do  # a brand-new role can take a few seconds to become assumable
    if aws scheduler create-schedule "${SCHED_ARGS[@]}" >/dev/null; then ok=1; break; fi
    sleep 10
  done
  # Stop before the old rule is deleted, so a failure here never leaves you with no digest.
  [ -n "$ok" ] || { echo "  !! could not create schedule $SCHEDULE"; exit 1; }
fi
echo "  daily at 7:00 America/Los_Angeles"

# Retire the old UTC rule so the digest doesn't fire twice.
if aws events describe-rule --name "$RULE" >/dev/null 2>&1; then
  aws events remove-targets --rule "$RULE" --ids digest >/dev/null 2>&1 || true
  aws events delete-rule --name "$RULE"
  aws lambda remove-permission --function-name "$DIGEST_FN" \
    --statement-id events-invoke >/dev/null 2>&1 || true
  echo "  removed old UTC rule $RULE"
fi

# ---------------------------------------------------------------- budget ----
say "Budget alarm"
if aws budgets describe-budget --account-id "$ACCOUNT" --budget-name comment-agent >/dev/null 2>&1; then
  echo "  already set"
else
  aws budgets create-budget --account-id "$ACCOUNT" \
    --budget "{\"BudgetName\":\"comment-agent\",\"BudgetLimit\":{\"Amount\":\"$BUDGET_USD\",\"Unit\":\"USD\"},
      \"TimeUnit\":\"MONTHLY\",\"BudgetType\":\"COST\"}" \
    --notifications-with-subscribers "[{\"Notification\":{\"NotificationType\":\"ACTUAL\",
      \"ComparisonOperator\":\"GREATER_THAN\",\"Threshold\":80,\"ThresholdType\":\"PERCENTAGE\"},
      \"Subscribers\":[{\"SubscriptionType\":\"EMAIL\",\"Address\":\"$EMAIL\"}]}]" \
    && echo "  emails $EMAIL at 80% of \$$BUDGET_USD/month (whole account)" \
    || echo "  !! could not create budget -- set one by hand in the Billing console"
fi

# ------------------------------------------------------------------- ses ----
say "Checking email"
if aws ses get-identity-verification-attributes --identities "$EMAIL" \
   --query "VerificationAttributes.\"$EMAIL\".VerificationStatus" --output text 2>/dev/null \
   | grep -q Success; then
  echo "  $EMAIL verified -- the digest can send"
else
  aws ses verify-email-identity --email-address "$EMAIL" >/dev/null
  echo "  !! AWS just emailed $EMAIL a verification link. Click it, or the"
  echo "     7am digest will fail. (SES is in sandbox, so both the sender and"
  echo "     the recipient have to be verified -- here they're the same address.)"
fi

# ------------------------------------------------------------------ site ----
say "Publishing the site"
if ! aws s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then
  aws s3api create-bucket --bucket "$BUCKET" >/dev/null
  aws s3api put-public-access-block --bucket "$BUCKET" \
    --public-access-block-configuration \
    'BlockPublicAcls=false,IgnorePublicAcls=false,BlockPublicPolicy=false,RestrictPublicBuckets=false'
  aws s3api put-bucket-policy --bucket "$BUCKET" --policy "{
    \"Version\":\"2012-10-17\",
    \"Statement\":[{\"Effect\":\"Allow\",\"Principal\":\"*\",
      \"Action\":\"s3:GetObject\",\"Resource\":\"arn:aws:s3:::$BUCKET/*\"}]}"
  aws s3api put-bucket-website --bucket "$BUCKET" \
    --website-configuration '{"IndexDocument":{"Suffix":"index.html"}}'
  echo "  created $BUCKET"
fi

sed "s|__API_BASE__|$API_URL|" "$ROOT/frontend/index.html" > "$BUILD/index.html"
aws s3 cp "$BUILD/index.html" "s3://$BUCKET/index.html" \
  --content-type 'text/html; charset=utf-8' --cache-control 'no-cache' >/dev/null

SITE="http://${BUCKET}.s3-website-${REGION}.amazonaws.com"

printf "\n\033[1mLive.\033[0m\n"
printf "  Site  %s\n" "$SITE"
printf "  API   %s\n" "$API_URL"
printf "  Owner %s/#owner=%s   <- open once; keep this private\n" "$SITE" "$OWNER_TOKEN"
printf "  Test  curl -s %s/watch   (expect 403 without the owner token)\n\n" "$API_URL"
