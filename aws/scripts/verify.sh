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

SITE_BUCKET=$(stack_output SiteBucketName)
VIDEO_BUCKET=$(stack_output VideoBucketName)
DISTRIBUTION_ID=$(stack_output CloudFrontDistributionId)
API_URL=$(stack_output VideoListApiUrl)
WEBSITE_URL=$(stack_output WebsiteUrl)

mkdir -p .build

[[ "$WEBSITE_URL" == https://* ]] || {
  echo "Website URL is not HTTPS: $WEBSITE_URL" >&2
  exit 1
}

DISTRIBUTION_STATUS=$("${AWS[@]}" cloudfront get-distribution \
  --id "$DISTRIBUTION_ID" --query 'Distribution.Status' --output text)
[[ "$DISTRIBUTION_STATUS" == "Deployed" ]] || {
  echo "CloudFront distribution is not deployed: $DISTRIBUTION_STATUS" >&2
  exit 1
}

for bucket in "$SITE_BUCKET" "$VIDEO_BUCKET"; do
  read -r block_acls ignore_acls block_policy restrict_buckets < <(
    "${AWS[@]}" s3api get-public-access-block \
      --bucket "$bucket" \
      --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,IgnorePublicAcls,BlockPublicPolicy,RestrictPublicBuckets]' \
      --output text | tr -d '\r'
  )
  [[ "$block_acls" == "True" && "$ignore_acls" == "True" \
    && "$block_policy" == "True" && "$restrict_buckets" == "True" ]] || {
    echo "Public access block is incomplete for $bucket" >&2
    exit 1
  }

  policy_is_public=$("${AWS[@]}" s3api get-bucket-policy-status \
    --bucket "$bucket" --query 'PolicyStatus.IsPublic' --output text)
  [[ "$policy_is_public" == "False" ]] || {
    echo "Bucket policy is public for $bucket" >&2
    exit 1
  }
done

direct_site_status=$(curl --silent --show-error --output /dev/null --write-out '%{http_code}' \
  "https://${SITE_BUCKET}.s3.${AWS_DEFAULT_REGION}.amazonaws.com/index.html")
[[ "$direct_site_status" == "403" ]] || {
  echo "Direct SiteBucket request returned HTTP $direct_site_status instead of 403" >&2
  exit 1
}

FIRST_VIDEO=$(find "$VIDEO_DIR" -maxdepth 1 -type f -iname '*.mp4' -print -quit)
FIRST_VIDEO_NAME=$(basename "$FIRST_VIDEO")
DIRECT_VIDEO_URL=$(python - "$VIDEO_BUCKET" "$AWS_DEFAULT_REGION" "$FIRST_VIDEO_NAME" <<'PY'
import sys
from urllib.parse import quote

bucket, region, name = sys.argv[1:]
print(f"https://{bucket}.s3.{region}.amazonaws.com/videos/{quote(name)}")
PY
)
direct_video_status=$(curl --silent --show-error --output /dev/null --write-out '%{http_code}' \
  "$DIRECT_VIDEO_URL")
[[ "$direct_video_status" == "403" ]] || {
  echo "Direct VideoBucket request returned HTTP $direct_video_status instead of 403" >&2
  exit 1
}

echo "Both S3 buckets reject direct public requests"

website_status=$(curl --silent --show-error --output .build/site-response.html \
  --write-out '%{http_code}' "${WEBSITE_URL}/?verify=$(date +%s)")
[[ "$website_status" == "200" ]] || {
  echo "CloudFront website returned HTTP $website_status" >&2
  exit 1
}
grep -q 'id="video-search"' .build/site-response.html
grep -q 'class="video-toggle"' .build/site-response.html
curl --fail --silent --show-error "${WEBSITE_URL}/app.js" > .build/deployed-app.js
grep -q 'displayTitle' .build/deployed-app.js
grep -q 'applySearch' .build/deployed-app.js

echo "CloudFront website and updated UI assets returned HTTP 200"

fetch_api() {
  local destination=$1
  curl --fail --silent --show-error \
    -H 'Cache-Control: no-cache' \
    -H "Origin: $WEBSITE_URL" \
    "${API_URL}?verify=$(date +%s%N)" > "$destination"
}

fetch_api .build/api-response.json
python - .build/api-response.json "$VIDEO_DIR" "$WEBSITE_URL" <<'PY'
import json
import pathlib
import sys
import urllib.request

payload = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
video_dir = pathlib.Path(sys.argv[2])
website_url = sys.argv[3]
expected = {path.name for path in video_dir.iterdir() if path.is_file() and path.suffix.lower() == ".mp4"}
entries = payload.get("videos", [])
actual = {entry["name"] for entry in entries}
missing = sorted(expected - actual)
if missing:
    raise SystemExit(f"Missing uploaded videos: {missing}")

for entry in entries:
    if entry["name"] not in expected:
        continue
    if not entry["url"].startswith(f"{website_url}/videos/"):
        raise SystemExit(f"Video does not use the CloudFront site origin: {entry['name']}")
    request = urllib.request.Request(entry["url"], headers={"Range": "bytes=0-1023"})
    with urllib.request.urlopen(request, timeout=60) as response:
        sample = response.read(1024)
        if response.status not in (200, 206) or not sample:
            raise SystemExit(f"Video range request failed: {entry['name']}")
        print(f"Playable through CloudFront: {entry['name']} (HTTP {response.status})")

print(f"Listing API returned the expected {len(expected)} MP4 file(s)")
PY

TEST_KEY="videos/__my_tube_verification_$(date +%s).mp4"
TEST_FILE=.build/dynamic-verification.mp4
cleanup() {
  "${AWS[@]}" s3api delete-object --bucket "$VIDEO_BUCKET" --key "$TEST_KEY" >/dev/null 2>&1 || true
}
trap cleanup EXIT

printf 'first-version' > "$TEST_FILE"
"${AWS[@]}" s3 cp "$TEST_FILE" "s3://$VIDEO_BUCKET/$TEST_KEY" \
  --content-type video/mp4 --cache-control no-store --no-progress >/dev/null
fetch_api .build/api-after-add.json
FIRST_ETAG=$(python - .build/api-after-add.json "$TEST_KEY" <<'PY'
import json
import pathlib
import sys

payload = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
entry = next((item for item in payload["videos"] if item["key"] == sys.argv[2]), None)
if entry is None:
    raise SystemExit("Added object did not appear in the listing")
print(entry["etag"])
PY
)

printf 'second-version-with-a-different-size' > "$TEST_FILE"
"${AWS[@]}" s3 cp "$TEST_FILE" "s3://$VIDEO_BUCKET/$TEST_KEY" \
  --content-type video/mp4 --cache-control no-store --no-progress >/dev/null
fetch_api .build/api-after-update.json
python - .build/api-after-update.json "$TEST_KEY" "$FIRST_ETAG" <<'PY'
import json
import pathlib
import sys

payload = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
entry = next((item for item in payload["videos"] if item["key"] == sys.argv[2]), None)
if entry is None:
    raise SystemExit("Updated object disappeared from the listing")
if entry["etag"] == sys.argv[3]:
    raise SystemExit("Updated object retained its old ETag")
PY

cleanup
trap - EXIT
fetch_api .build/api-after-delete.json
python - .build/api-after-delete.json "$TEST_KEY" <<'PY'
import json
import pathlib
import sys

payload = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if any(item["key"] == sys.argv[2] for item in payload["videos"]):
    raise SystemExit("Deleted object is still present in the listing")
PY

echo "Dynamic add, update, and delete checks passed"
echo "CloudFront distribution: $DISTRIBUTION_ID"
echo "Website: $WEBSITE_URL"
echo "Listing API: $API_URL"
