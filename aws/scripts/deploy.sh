#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT_DIR"

VIDEO_DIR=${VIDEO_DIR:-"$ROOT_DIR/../videos"}
CREDENTIALS_FILE=${AWS_CREDENTIALS_FILE:-"$ROOT_DIR/../.aws/credentials.sh"}
if [[ -f "$CREDENTIALS_FILE" ]]; then
  # shellcheck disable=SC1090
  . "$CREDENTIALS_FILE"
fi

export MSYS2_ENV_CONV_EXCL='AWS_ACCESS_KEY_ID;AWS_SECRET_ACCESS_KEY;AWS_SESSION_TOKEN'
export AWS_PAGER=''

: "${AWS_ACCESS_KEY_ID:?AWS_ACCESS_KEY_ID is required}"
: "${AWS_SECRET_ACCESS_KEY:?AWS_SECRET_ACCESS_KEY is required}"
: "${AWS_SESSION_TOKEN:?AWS_SESSION_TOKEN is required}"
: "${AWS_DEFAULT_REGION:?AWS_DEFAULT_REGION is required}"

STACK_NAME=${STACK_NAME:-metube}
AWS=(aws --region "$AWS_DEFAULT_REGION" --no-cli-pager)

stack_output() {
  local output_key=$1
  "${AWS[@]}" cloudformation describe-stacks \
    --stack-name "$STACK_NAME" \
    --query "Stacks[0].Outputs[?OutputKey=='${output_key}'].OutputValue | [0]" \
    --output text
}

echo "Validating template.yaml"
"${AWS[@]}" cloudformation validate-template \
  --template-body file://template.yaml >/dev/null

echo "Deploying CloudFormation stack: $STACK_NAME"
"${AWS[@]}" cloudformation deploy \
  --template-file template.yaml \
  --stack-name "$STACK_NAME" \
  --capabilities CAPABILITY_IAM CAPABILITY_AUTO_EXPAND \
  --no-fail-on-empty-changeset

SITE_BUCKET=$(stack_output SiteBucketName)
VIDEO_BUCKET=$(stack_output VideoBucketName)
DISTRIBUTION_ID=$(stack_output CloudFrontDistributionId)
API_URL=$(stack_output VideoListApiUrl)
WEBSITE_URL=$(stack_output WebsiteUrl)

mkdir -p .build
python - "$API_URL" > .build/config.js <<'PY'
import json
import sys

print("window.APP_CONFIG = Object.freeze({ apiUrl: %s });" % json.dumps(sys.argv[1]))
PY

echo "Uploading static website files"
"${AWS[@]}" s3 sync site/ "s3://$SITE_BUCKET/" \
  --exclude config.js \
  --cache-control 'no-store, max-age=0' \
  --no-progress
"${AWS[@]}" s3 cp .build/config.js "s3://$SITE_BUCKET/config.js" \
  --content-type 'application/javascript; charset=utf-8' \
  --cache-control 'no-store, max-age=0' \
  --no-progress

echo "Synchronizing MP4 files"
"${AWS[@]}" s3 sync "$VIDEO_DIR/" "s3://$VIDEO_BUCKET/videos/" \
  --exclude '*' \
  --include '*.mp4' \
  --include '*.MP4' \
  --content-type video/mp4 \
  --cache-control 'max-age=3600' \
  --no-progress

echo "Invalidating updated CloudFront site files"
INVALIDATION_ID=$(MSYS2_ARG_CONV_EXCL='*' "${AWS[@]}" cloudfront create-invalidation \
  --distribution-id "$DISTRIBUTION_ID" \
  --paths '/index.html' '/styles.css' '/app.js' '/config.js' \
  --query 'Invalidation.Id' \
  --output text)
"${AWS[@]}" cloudfront wait invalidation-completed \
  --distribution-id "$DISTRIBUTION_ID" \
  --id "$INVALIDATION_ID"

printf '\nWebsite: %s\n' "$WEBSITE_URL"
printf 'CloudFront distribution: %s\n' "$DISTRIBUTION_ID"
printf 'Private video bucket: %s\n' "$VIDEO_BUCKET"
printf 'Listing API: %s\n' "$API_URL"
