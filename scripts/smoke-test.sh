#!/usr/bin/env bash
# Checks a running deployment: both health endpoints, shortening a URL and
# following the short link. Exits with a nonzero code if any check fails.
#
# Usage: scripts/smoke-test.sh <base-url>
# Example: scripts/smoke-test.sh http://localhost:8080
set -euo pipefail

BASE_URL="${1:?Usage: smoke-test.sh <base-url>}"
BASE_URL="${BASE_URL%/}"
TEST_URL="https://example.com/smoke-test/$(date +%s)"

echo "Checking frontend health: $BASE_URL/health"
curl --fail --silent --show-error --max-time 10 \
  --retry 5 --retry-delay 5 --retry-all-errors \
  "$BASE_URL/health" > /dev/null

echo "Checking backend health: $BASE_URL/api/health"
curl --fail --silent --show-error --max-time 10 \
  --retry 5 --retry-delay 5 --retry-all-errors \
  "$BASE_URL/api/health" > /dev/null

echo "Shortening $TEST_URL"
response=$(curl --fail --silent --show-error --max-time 10 \
  --request POST \
  --header "Content-Type: application/json" \
  --data "{\"url\":\"$TEST_URL\"}" \
  "$BASE_URL/api/shorten")
short_code=$(jq --raw-output '.shortCode' <<< "$response")

if [[ ! "$short_code" =~ ^[A-Za-z0-9]+$ ]]; then
  echo "Unexpected response from /api/shorten: $response" >&2
  exit 1
fi

echo "Following short link: $BASE_URL/r/$short_code"
redirect=$(curl --silent --show-error --max-time 10 \
  --output /dev/null \
  --write-out '%{http_code} %{redirect_url}' \
  "$BASE_URL/r/$short_code")

if [[ "$redirect" != "302 $TEST_URL" ]]; then
  echo "Expected '302 $TEST_URL' but got '$redirect'" >&2
  exit 1
fi

echo "Smoke test passed"
