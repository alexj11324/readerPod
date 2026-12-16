#!/usr/bin/env bash
set -euo pipefail

# ReaderPod L3: Live Synthetic Canary Gate
# Probes 5 real live targets against the ReaderPod Edge Gateway extraction, author, and Vertex AI translation pipelines.
# Exits non-zero on any failed check; reports a valid empty owner list as skipped.

EDGE_BASE_URL="${EDGE_BASE_URL:-https://readerpod-edge-gateway.orvilo-preview.workers.dev}"
EDGE_BASE_URL="${EDGE_BASE_URL%/}"
IOS_UA="ReaderPod/1.0 (https://readerpod.app; ios)"
CURL_TIMEOUT="${CANARY_TIMEOUT_SECONDS:-20}"

for dep in curl jq awk; do
  if ! command -v "$dep" >/dev/null 2>&1; then
    echo "ERROR: Required command '$dep' is not installed." >&2
    exit 1
  fi
done

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
TOTAL_COUNT=5
RESULTS=()

record_result() {
  local id="$1"
  local status="$2"
  local http_code="$3"
  local latency_ms="$4"
  local details="$5"
  if [[ "$status" == "PASS" ]]; then
    PASS_COUNT=$((PASS_COUNT + 1))
  elif [[ "$status" == "SKIP" ]]; then
    SKIP_COUNT=$((SKIP_COUNT + 1))
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
  RESULTS+=("${id}|${status}|${http_code}|${latency_ms}|${details}")
}

extract_word_count() {
  local json_file="$1"
  jq -r '
    if (.word_count? | type) == "number" then
      .word_count
    else
      ([.blocks[]? | (.plain_text // .text // "") | split(" ") | map(select(length > 0)) | length] | add // 0)
    end
  ' "$json_file" 2>/dev/null || echo "0"
}

probe_head_http_code() {
  local target_url="$1"
  curl -sS -L -I --max-time "$CURL_TIMEOUT" \
    -A "$IOS_UA" \
    -o /dev/null \
    -w "%{http_code}" \
    "$target_url" 2>/dev/null || echo "000"
}

run_post_extract() {
  local url="$1"
  local out_file="$2"
  local payload
  payload="$(jq -nc --arg u "$url" '{url: $u}')"
  curl -sS --max-time "$CURL_TIMEOUT" \
    -X POST "${EDGE_BASE_URL}/v1/extract" \
    -H "Content-Type: application/json" \
    -d "$payload" \
    -o "$out_file" \
    -w "%{http_code} %{time_total}" 2>/dev/null || echo "000 0"
}

to_ms() {
  local seconds="$1"
  awk -v s="$seconds" 'BEGIN { printf "%d", (s * 1000) + 0.5 }'
}

# ---------------------------------------------------------------------------
# Check 1: Open essay (Paul Graham)
# ---------------------------------------------------------------------------
PG_FILE="$TMP_DIR/pg.json"
read -r pg_http pg_sec <<<"$(run_post_extract "https://paulgraham.com/think.html" "$PG_FILE")"
pg_ms="$(to_ms "$pg_sec")"
pg_words="$(extract_word_count "$PG_FILE")"
pg_policy="$(jq -r '.paywall_policy // "null"' "$PG_FILE" 2>/dev/null || echo "null")"

pg_errs=()
[[ "$pg_http" == "200" ]] || pg_errs+=("HTTP $pg_http != 200")
[[ "$pg_words" -ge 500 ]] || pg_errs+=("words $pg_words < 500")
[[ "$pg_policy" == "open_web" ]] || pg_errs+=("policy=$pg_policy != open_web")

if [[ ${#pg_errs[@]} -eq 0 ]]; then
  record_result "open_essay" "PASS" "$pg_http" "$pg_ms" "words=${pg_words}, policy=${pg_policy}"
else
  record_result "open_essay" "FAIL" "$pg_http" "$pg_ms" "$(IFS='; '; echo "${pg_errs[*]}")"
fi

# ---------------------------------------------------------------------------
# Check 2: Author resolve + real portrait HEAD check (Oliver Burkeman)
# ---------------------------------------------------------------------------
AUTH_FILE="$TMP_DIR/author.json"
read -r auth_http auth_sec <<<"$(
  curl -sS --max-time "$CURL_TIMEOUT" \
    "${EDGE_BASE_URL}/v1/authors/resolve?domain=oliverburkeman.com&author=Oliver+Burkeman" \
    -o "$AUTH_FILE" \
    -w "%{http_code} %{time_total}" 2>/dev/null || echo "000 0"
)"
auth_ms="$(to_ms "$auth_sec")"
auth_avatar="$(jq -r '.avatar_url // empty' "$AUTH_FILE" 2>/dev/null || true)"
auth_articles="$(jq -r '(.articles // []) | length' "$AUTH_FILE" 2>/dev/null || echo "0")"
avatar_head="000"
if [[ -n "$auth_avatar" ]]; then
  avatar_head="$(probe_head_http_code "$auth_avatar")"
fi

auth_errs=()
[[ "$auth_http" == "200" ]] || auth_errs+=("HTTP $auth_http != 200")
[[ -n "$auth_avatar" ]] || auth_errs+=("avatar_url is null/empty")
[[ "$auth_articles" -ge 5 ]] || auth_errs+=("articles $auth_articles < 5")
if [[ -n "$auth_avatar" && "$avatar_head" != "200" ]]; then
  auth_errs+=("avatar HEAD $avatar_head != 200")
fi

if [[ ${#auth_errs[@]} -eq 0 ]]; then
  record_result "author_portrait" "PASS" "$auth_http" "$auth_ms" "articles=${auth_articles}, avatar_head=${avatar_head}"
else
  record_result "author_portrait" "FAIL" "$auth_http" "$auth_ms" "$(IFS='; '; echo "${auth_errs[*]}")"
fi

# ---------------------------------------------------------------------------
# Check 3: approved owner policy handoff, without traffic to a publisher
# ---------------------------------------------------------------------------
OWNER_FILE="$TMP_DIR/owner-policy.json"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
owner_domain="$(jq -r '.domains | sort | .[0] // empty' "$script_dir/../backend/apps/discovery/discover_owner_paywall.json")"
if [[ -z "$owner_domain" ]]; then
  record_result "non_allowlisted_paywall" "SKIP" "000" "0" "no owner-listed domain to probe"
else
  read -r owner_http owner_sec <<<"$(run_post_extract "https://$owner_domain/" "$OWNER_FILE")"
  owner_ms="$(to_ms "$owner_sec")"
  if [[ "$owner_http" == "200" && "$owner_ms" -lt 3000 ]] &&
      jq -e 'type == "object" and .paywall_policy == "owner_paywall" and .fallback_reason == "owner_paywall_policy" and (.blocks | type == "array" and length == 0)' "$OWNER_FILE" >/dev/null 2>&1; then
    record_result "non_allowlisted_paywall" "PASS" "$owner_http" "$owner_ms" "owner policy, no body"
  else
    record_result "non_allowlisted_paywall" "FAIL" "$owner_http" "$owner_ms" "unexpected or slow owner policy response"
  fi
fi

# ---------------------------------------------------------------------------
# Check 4: Open illustrated article (The Guardian - Oliver Burkeman)
# ---------------------------------------------------------------------------
ILL_URL="https://www.theguardian.com/lifeandstyle/2020/sep/04/oliver-burkemans-last-column-the-eight-secrets-to-a-fairly-fulfilled-life"
ILL_FILE="$TMP_DIR/illustrated.json"
read -r ill_http ill_sec <<<"$(run_post_extract "$ILL_URL" "$ILL_FILE")"
ill_ms="$(to_ms "$ill_sec")"
ill_words="$(extract_word_count "$ILL_FILE")"
ill_policy="$(jq -r '.paywall_policy // "null"' "$ILL_FILE" 2>/dev/null || echo "null")"
ill_img="$(jq -r '.hero_image_url // .cover_image_url // empty' "$ILL_FILE" 2>/dev/null || true)"
ill_img_head="000"
if [[ -n "$ill_img" ]]; then
  ill_img_head="$(probe_head_http_code "$ill_img")"
fi

ill_errs=()
[[ "$ill_http" == "200" ]] || ill_errs+=("HTTP $ill_http != 200")
[[ -n "$ill_img" ]] || ill_errs+=("hero_image_url/cover_image_url is null/empty")
[[ "$ill_words" -ge 500 ]] || ill_errs+=("words $ill_words < 500")
[[ "$ill_policy" == "open_web" ]] || ill_errs+=("policy=$ill_policy != open_web")
if [[ -n "$ill_img" && "$ill_img_head" != "200" ]]; then
  ill_errs+=("image HEAD $ill_img_head != 200")
fi

if [[ ${#ill_errs[@]} -eq 0 ]]; then
  record_result "open_illustrated" "PASS" "$ill_http" "$ill_ms" "words=${ill_words}, img_head=${ill_img_head}, policy=${ill_policy}"
else
  record_result "open_illustrated" "FAIL" "$ill_http" "$ill_ms" "$(IFS='; '; echo "${ill_errs[*]}")"
fi

# ---------------------------------------------------------------------------
# Check 5: Live Vertex AI block translation (en -> zh-Hans)
# ---------------------------------------------------------------------------
TRANS_FILE="$TMP_DIR/translation.json"
TRANS_PAYLOAD="$(jq -nc '{
  target_lang: "zh-Hans",
  article_title: "Synthetic Canary",
  blocks: [
    {
      locator_id: "canary_b1",
      text: "Good engineering teams verify critical paths with live synthetic checks before users notice a failure."
    }
  ]
}')"
read -r trans_http trans_sec <<<"$(
  curl -sS --max-time "$CURL_TIMEOUT" \
    -X POST "${EDGE_BASE_URL}/v1/translations/blocks" \
    -H "Content-Type: application/json" \
    -d "$TRANS_PAYLOAD" \
    -o "$TRANS_FILE" \
    -w "%{http_code} %{time_total}" 2>/dev/null || echo "000 0"
)"
trans_ms="$(to_ms "$trans_sec")"
trans_text="$(jq -r '.blocks[0].translated_text // empty' "$TRANS_FILE" 2>/dev/null || true)"
trans_cjk_chars="$(jq -r '(.blocks[0].translated_text // "") | explode | map(select(. >= 19968 and . <= 40959)) | length' "$TRANS_FILE" 2>/dev/null || echo "0")"
trans_model="$(jq -r '.provider_model // "unknown"' "$TRANS_FILE" 2>/dev/null || echo "unknown")"

trans_errs=()
[[ "$trans_http" == "200" ]] || trans_errs+=("HTTP $trans_http != 200")
[[ -n "$trans_text" ]] || trans_errs+=("translated_text is empty")
[[ "$trans_cjk_chars" -ge 4 ]] || trans_errs+=("cjk_chars $trans_cjk_chars < 4")

if [[ ${#trans_errs[@]} -eq 0 ]]; then
  record_result "live_translation" "PASS" "$trans_http" "$trans_ms" "cjk_chars=${trans_cjk_chars}, model=${trans_model}"
else
  record_result "live_translation" "FAIL" "$trans_http" "$trans_ms" "$(IFS='; '; echo "${trans_errs[*]}")"
fi

# ---------------------------------------------------------------------------
# Report table
# ---------------------------------------------------------------------------
echo ""
echo "ReaderPod L3 Synthetic Canary — Target: ${EDGE_BASE_URL}"
printf "%-25s %-6s %-6s %-10s %s\n" "CHECK" "STATUS" "HTTP" "LATENCY" "DETAILS"
printf "%-25s %-6s %-6s %-10s %s\n" "-------------------------" "------" "------" "----------" "----------------------------------------"
for row in "${RESULTS[@]}"; do
  IFS='|' read -r r_id r_status r_http r_ms r_details <<<"$row"
  printf "%-25s %-6s %-6s %-10s %s\n" "$r_id" "$r_status" "$r_http" "${r_ms}ms" "$r_details"
done
echo ""
echo "Summary: ${PASS_COUNT}/${TOTAL_COUNT} PASS (${FAIL_COUNT} FAIL, ${SKIP_COUNT} SKIP)"

if [[ "$FAIL_COUNT" -gt 0 ]]; then
  exit 1
fi
exit 0
