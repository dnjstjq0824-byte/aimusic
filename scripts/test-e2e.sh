#!/usr/bin/env bash
# Phase 5 end-to-end verification for the AVIBE platform.
#
# Covers (grounded in backend/internal/handler/router.go + domain/errors.go):
#   T01  GET /healthz
#   T02  auth bootstrap (register/login, partner APPROVED, subscription VERIFIED)
#        + C9 age gate: missing ageConfirmed -> 400
#   T03  pre-check 403 on Suno Free      -> ERR_NON_COMMERCIAL_TIER
#   T04  pre-check 403 out-of-window date -> ERR_RETROACTIVE_GENERATION_DATE (+expired -> ERR_NON_COMMERCIAL_TIER)
#   T05  pre-check 403 SYNC-only license  -> ERR_SYNC_ONLY_LICENSE (SOUNDRAW/MUBERT seed FALSE)
#   T05b pre-check 403 post-cutoff UDIO   -> ERR_NON_COMMERCIAL_TIER (B2 2025-10-30)
#   T05c ownership gate: ELEVENLABS Creator 200, Starter 403, SOUNDRAW Artist 403 (SYNC_ONLY)
#   T06  duplicate SHA-256 block          -> 409 ERR_DUPLICATE_AUDIO_FILE
#        + finalize sha-mismatch bypass    -> 403 ERR_FORBIDDEN
#        + finalize missing warranty       -> 400 ERR_INVALID_INPUT
#        + finalize collective TRUSTED     -> 400 (C3 KOMCA refusal)
#   T07  worker FFprobe block on Free-Trial-tagged fixture
#        (admin adds "free-trial" to SUNO blocked_metadata_keywords, fixture tag triggers
#         transcoding_jobs FAILED + tracks LICENSE_GATE_REJECTED; see worker/main.go + audio/processor.go)
#   T08  happy path: HLS + APPROVED + playlist + stream + heartbeat
#        (heartbeat deltas accumulate: 12s x3 crosses 30s on the third)
#   T09  dispute lifecycle mapping (no TAKEDOWN_TEMP enum in schema; mapped to real states):
#          TAKEDOWN_TEMP = tracks TAKEN_DOWN via POST /admin/curation/takedown (temporary, pending dispute)
#          skip        = GET /tracks/:id/stream + heartbeat + playlist-add -> 403 ERR_NOT_STREAMABLE,
#                        GET /tracks list excludes the id
#          counter     = POST /disputes/:id/counter -> UNDER_REVIEW + "[COUNTER]" in description
#          restore     = POST /admin/disputes/:id/resolve uphold=false -> DISMISSED, then
#                        POST /admin/review approve=true -> 400 (P1: purged TAKEN_DOWN
#                        bytes are gone, so re-approval is refused and stream stays 403)
#          permanent   = resolve uphold=true -> UPHELD_TAKEDOWN + TAKEN_DOWN + strike_applied=true
#          D1          = §103 timeline stamps verified via psql
#   T10  strike_count 3 -> partner SUSPENDED (user_blocks strike_number 3, expires_at NULL)
#   T11  settlement FORFEITED_VIOLATION + 3.3% check
#        + AES-256-GCM account at rest + masked admin preview
#        + B9 OTHER_88 8.8% withholding variant
#        (gross=plays*rate, withholding=gross*33/1000, net=gross-withholding;
#         violated -> FORFEITED + FORFEITED_VIOLATION + net 0; approve from FORFEITED fails)
#   T12  batch2 APIs: password reset (request/confirm/login-rotation/single-use),
#        oauth providers/start guards, billing plans/orders guards (C6 consent), admin overview
#   T13  audit regressions (2026-11-12 WI-D3): public track has no
#        originalObjectKey (B-05), SQ grants never mint master URLs (B-04 edge;
#        Worker-side 403 is covered by scripts/worker-grant.test.mjs), repurchase
#        while ACTIVE -> 409 (B-08; 503 without Toss keys), cancel without mode
#        -> 400 (U-04), store heartbeat x3 -> 1 row (B-01)
#
#   T14  site search v2 (R5): 5-locale title match (en/ko/ja/zh/th partial),
#        creator display-name match, tag display-name expansion, relevant sort
#        (+ fallback without q), bogus sort 400, mood filter, certified filter,
#        creatorName in list items
#   T15  discovery APIs (R5): H-11 200 {data:null} (unissued/unknown/malformed),
#        issued cert still 200 with number, charts week/month/all (+ bogus 400),
#        playback recent, public playlists (guest list + by-track)
#   T16  engagement (R6): like/unlike/state/list (+ idempotent + 400/404),
#        save/unsave/state/list (+ private foreign 403), follow/unfollow/list
#        (+ bad type 400), N-01 public detail guest 200 (+ ownerName),
#        private detail guest 403
#   T17  business inquiries + waitlist (R7): submit 201 + row, honeypot 200
#        without row, invalid 400, admin list/status (+ guest 401, bad status
#        400), waitlist join + idempotent rejoin + bad email 400
#   T18  profile nickname (R8): rename 200 + match, empty 400, guest 401
#   T19  email verification + locale (A2): signup unverified (login ok, me
#        emailVerified false + locale ko), locale switch ja + bogus 400 +
#        guest 401, orders/pre-check/stores/generations 403 EMAIL_NOT_VERIFIED,
#        stream open unverified, request 202 + row, bogus confirm 401,
#        confirm 200 + login tokens + verified, replay 401, orders open after
#        verify (503/201), locale CHECK covers 5
#   T20  search exposure (S1~S5): slug/short resolution + canonical resolve,
#        creator handle claim/taken guards, sitemap types + cursor, landing
#        gate, oEmbed track/playlist/foreign/private, events batch + PII
#        strip, admin seo status/indexnow-no-key/purge-no-token, overview
#        signupsByLocale + inquiries
#   T21  business roles + console (R10/R11): 000026 schema + G-ROLE backfill
#        (store owner, BUSINESS grant), /auth/register/business KR checksum
#        approve vs foreign PENDING + admin review, /business console store/
#        device/schedule/log CRUD + cross-owner 403, role guards
#        (listener/business/partner/guest), admin role-grants/oauth-stats/
#        businesses, me.roles
#   T22  generation AI prep (G0/G1/G5 server): 000027 schema + append-only
#        triggers, AVIBE policy row, multilingual guard (ko/en/ja/th 400 +
#        strike rows), seed/modelVersion pins (201 + readback + bad seed
#        400), AVIBE self-declared pre-check 403, tracks.origin default
#   T23  studio track edit + withdraw (PATCH/DELETE /partner/tracks/:id):
#        owned patch 200 + normalization, bounds 400 (genre 41/mood 33/
#        9 moods/lyrics 10001), foreign 403, missing 404, malformed 400,
#        guest 401, withdraw 200 + TAKEN_DOWN + idempotent re-delete,
#        post-withdraw edit 403 ERR_NOT_STREAMABLE
#
# Tooling: curl (API + presigned PUT + HLS GET), psql (state assertions), redis-cli (queue depth).
# Does NOT require docker itself; the stack must already be up (see scripts/start-local.sh).
#
# Usage:
#   ./scripts/test-e2e.sh
#   BASE_URL=http://localhost:8080 ./scripts/test-e2e.sh
#
# Env overrides: BASE_URL, DB_HOST, DB_PORT, DB_NAME, DB_USER, DB_PASSWORD,
#   REDIS_HOST, REDIS_PORT, S3_PORT, S3_PUBLIC_ENDPOINT, E2E_KEEP_FIXTURES=1
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Explicit environment wins over .env (container runs pass service hostnames
# via -e; a blind `. .env` once retargeted everything at localhost).
E2E_ENV_VARS="BASE_URL DB_HOST DB_PORT DB_NAME DB_USER DB_PASSWORD REDIS_HOST REDIS_PORT S3_PORT S3_PUBLIC_ENDPOINT E2E_KEEP_FIXTURES"
for _v in $E2E_ENV_VARS; do
  if [ -n "${!_v+x}" ]; then
    printf -v "_e2e_saved_${_v}" '%s' "${!_v}"
  fi
done
if [ -f "$ROOT/.env" ]; then
  set -a
  # shellcheck disable=SC1091
  . "$ROOT/.env"
  set +a
fi
for _v in $E2E_ENV_VARS; do
  _s="_e2e_saved_${_v}"
  if [ -n "${!_s+x}" ]; then
    printf -v "$_v" '%s' "${!_s}"
  fi
  unset "$_s"
done
unset _v _s E2E_ENV_VARS

BASE_URL="${BASE_URL:-http://localhost:${API_PORT:-8080}}"
API="$BASE_URL/api/v1"
DB_HOST="${DB_HOST:-localhost}"
DB_PORT="${DB_PORT:-5432}"
DB_NAME="${DB_NAME:-avibe}"
DB_USER="${DB_USER:-avibe}"
DB_PASSWORD="${DB_PASSWORD:-}"
REDIS_HOST="${REDIS_HOST:-localhost}"
REDIS_PORT="${REDIS_PORT:-6379}"
# Public S3 base reachable from this host (published LocalStack port). The API
# signs staging URLs with the in-cluster endpoint, which host curl cannot
# resolve; upload_presigned retargets those URLs here.
S3_PUBLIC_ENDPOINT="${S3_PUBLIC_ENDPOINT:-http://localhost:${S3_PORT:-4566}}"

TMP_DIR="$(mktemp -d -t avibe-e2e.XXXXXX)"
BODY="$TMP_DIR/body.json"
touch "$BODY"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

c_green=""; c_red=""; c_yellow=""; c_reset=""
if [ -t 1 ]; then
  c_green="$(printf '\033[32m')"; c_red="$(printf '\033[31m')"
  c_yellow="$(printf '\033[33m')"; c_reset="$(printf '\033[0m')"
fi

section() { printf '\n%s=== %s ===%s\n' "$c_yellow" "$1" "$c_reset"; }
# auth_cooldown: the /auth group is rate-limited per IP (10 rps, burst 20,
# router.go). Fast CI runners drain the bucket in back-to-back auth blocks;
# pause so the bucket refills instead of asserting on a 429.
auth_cooldown() { sleep "${AUTH_COOLDOWN_SECS:-3}"; }
info()  { printf '[INFO] %s\n' "$1"; }
pass()  { PASS_COUNT=$((PASS_COUNT+1)); printf '%sPASS%s %s\n' "$c_green" "$c_reset" "$1"; }
fail()  { FAIL_COUNT=$((FAIL_COUNT+1)); printf '%sFAIL%s %s\n' "$c_red" "$c_reset" "$1"; }
skip()  { SKIP_COUNT=$((SKIP_COUNT+1)); printf '%sSKIP%s %s\n' "$c_yellow" "$c_reset" "$1"; }

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    fail "missing required command: $1"
    echo "Install $1 and re-run." >&2
    exit 1
  fi
}
need_cmd curl
need_cmd psql
need_cmd redis-cli
need_cmd python3

# retarget_hls swaps a signed grant's CDN host for the local S3 endpoint.
# The grant signature is verified by the edge worker in prod; LocalStack
# ignores the query, so this proves packaging + bytes, not the tunnel.
retarget_hls() {
  GRANT_URL="$1" PUBLIC_EP="$S3_PUBLIC_ENDPOINT" python3 -c "
import os
from urllib.parse import urlsplit, urlunsplit
g = urlsplit(os.environ['GRANT_URL'])
p = urlsplit(os.environ['PUBLIC_EP'])
print(urlunsplit((p.scheme, p.netloc, g.path, g.query, '')))
"
}

# --- HTTP helper: api METHOD PATH TOKEN DATA -> prints status code, body in $BODY ---
api() {
  local method="$1"; local path="$2"; local token="${3:-}"; local data="${4:-}"
  # Percent-encode like every real HTTP client: raw multibyte bytes depend
  # on the pipe locale and arrive corrupted on some platforms. '%' stays
  # untouched so pre-encoded call sites never double-encode. The path goes
  # over stdin (never argv/env): MSYS2 rewrites slash-leading args and env
  # values to Windows paths, and stdin bytes pass through untouched.
  path="$(printf '%s' "$path" | PYTHONIOENCODING=utf-8 python3 -c "import sys,urllib.parse;print(urllib.parse.quote(sys.stdin.buffer.read().decode('utf-8'),safe='/:?=&%'))")"
  local -a args=(-s -o "$BODY" -w "%{http_code}" -X "$method" "$API$path"
    -H "Content-Type: application/json" --max-time 20)
  if [ -n "$token" ]; then args+=(-H "Authorization: Bearer $token"); fi
  # Bodies spool through a file: argv bytes are locale-mangled for non-ASCII
  # on some platforms (ja/th prompts arrived as mojibake), while file bytes
  # pass through untouched. --data-binary preserves the body exactly.
  if [ -n "$data" ]; then
    printf '%s' "$data" >"$TMP_DIR/curl-data.bin"
    args+=(--data-binary "@$TMP_DIR/curl-data.bin")
  fi
  local code=""
  code="$(curl "${args[@]}" 2>"$TMP_DIR/curl.err" || echo "000")"
  # Transport-only retry: a "000" means curl never reached the API
  # (Docker host-gateway hiccup on Windows runners). App failures always
  # carry a real HTTP status and never retry. One retry, then report.
  case "$code" in
    000*)
      sleep 2
      code="$(curl "${args[@]}" 2>"$TMP_DIR/curl.err" || echo "000")"
      ;;
  esac
  touch "$BODY"
  printf '%s' "$code"
}

# --- JSON field helper: jget "a.b.c" reads $BODY, prints scalar or compact JSON ---
jget() {
  local path="$1"
  # Explicit UTF-8 both ways: Windows python defaults to the locale codec
  # (cp949) and dies on CJK response bodies.
  BODY_PATH="$BODY" FIELD_PATH="$path" PYTHONIOENCODING=utf-8 python3 - <<'PY' 2>/dev/null || echo ""
import json, os
body = os.environ.get("BODY_PATH", "")
path = os.environ.get("FIELD_PATH", "")
try:
  with open(body, encoding="utf-8") as f:
    d = json.load(f)
except Exception:
  print("")
  raise SystemExit(0)
cur = d
for part in path.split("."):
  if part == "":
    continue
  if isinstance(cur, dict) and part in cur:
    cur = cur[part]
  else:
    print("")
    raise SystemExit(0)
if cur is None:
  print("")
elif isinstance(cur, (dict, list)):
  print(json.dumps(cur, separators=(",", ":")))
else:
  print(cur)
PY
}

body_head() { head -c 600 "$BODY" 2>/dev/null | tr '\n' ' ' || true; }

assert_status() {
  local name="$1"; local want="$2"; local got="$3"
  if [ "$want" = "$got" ]; then pass "$name (status $got)";
  else fail "$name (want $want, got $got; body: $(body_head))"; fi
}

assert_contains() {
  local name="$1"; local needle="$2"; local haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then pass "$name (contains $needle)";
  else fail "$name (missing '$needle' in: $(printf '%s' "$haystack" | head -c 600))"; fi
}

assert_eq() {
  local name="$1"; local want="$2"; local got="$3"
  if [ "$want" = "$got" ]; then pass "$name ($got)";
  else fail "$name (want '$want', got '$got')"; fi
}

psql_q() {
  local sql="$1"
  # -q suppresses command tags ("INSERT 0 1"); without it RETURNING output
  # gets the tag glued to the value and poisons downstream UUIDs.
  PGPASSWORD="$DB_PASSWORD" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" \
    -q -t -A -c "$sql" 2>"$TMP_DIR/psql.err" || echo "__PSQL_ERROR__"
}

redis_q() {
  redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" "$@" 2>"$TMP_DIR/redis.err" || echo "__REDIS_ERROR__"
}

# Wait until psql query output equals want (timeout secs). Returns 0 on match.
wait_psql_eq() {
  local sql="$1"; local want="$2"; local timeout="${3:-120}"
  local start now out
  start="$(date +%s)"
  while true; do
    out="$(psql_q "$sql" | tr -d ' \r\n')"
    if [ "$out" = "$want" ]; then return 0; fi
    now="$(date +%s)"
    if [ $((now - start)) -ge "$timeout" ]; then return 1; fi
    sleep 3
  done
}

rand_hex() { python3 -c "import secrets; print(secrets.token_hex($1))"; }
# Real SHA-256 of a fixture file (the worker verifies staged bytes against the
# declared hash, so upload sites must use this instead of rand_hex).
file_sha256() { python3 -c "import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],'rb').read()).hexdigest())" "$1"; }
now_rfc3339() { python3 -c "import datetime; print(datetime.datetime.now(datetime.timezone.utc).isoformat().replace('+00:00','Z'))"; }
# Mint the current 30s-step 6-digit TOTP for a base32 secret (stdlib only).
totp_now() {
  SECRET_B32="$1" python3 - <<'PY'
import base64, hashlib, hmac, os, struct, time
s = os.environ["SECRET_B32"].upper()
s += "=" * (-len(s) % 8)
key = base64.b32decode(s)
ctr = struct.pack(">Q", int(time.time()) // 30)
d = hmac.new(key, ctr, hashlib.sha1).digest()
o = d[-1] & 0x0F
code = (struct.unpack(">I", d[o:o+4])[0] & 0x7FFFFFFF) % 1000000
print(f"{code:06d}")
PY
}

# ============ T01 health ============
section "T01 healthz + infra sanity"
code="$(curl -s -o "$BODY" -w "%{http_code}" --max-time 10 "$BASE_URL/healthz" 2>/dev/null || echo "000")"
assert_status "GET /healthz" "200" "$code"
assert_contains "healthz body ok" '"ok"' "$(cat "$BODY" 2>/dev/null || echo "")"
code="$(curl -s -o "$BODY" -w "%{http_code}" --max-time 10 "$BASE_URL/readyz" 2>/dev/null || echo "000")"
assert_status "GET /readyz" "200" "$code"
assert_contains "readyz db up" '"db":"up"' "$(cat "$BODY" 2>/dev/null | tr -d ' ' || echo "")"
assert_contains "readyz redis up" '"redis":"up"' "$(cat "$BODY" 2>/dev/null | tr -d ' ' || echo "")"
pg_ok="$(psql_q "SELECT 1;" | tr -d ' \r\n')"
assert_eq "psql SELECT 1" "1" "$pg_ok"
redis_pong="$(redis_q ping 2>/dev/null | tr -d '\r\n')"
assert_eq "redis-cli ping" "PONG" "$redis_pong"
# Schema completeness: start-local must apply every *.up.sql (000008+ drift
# once 500'd all track reads; this fails the suite before fixtures instead).
for obj in \
  "SELECT to_regclass('public.generation_jobs') IS NOT NULL" \
  "SELECT to_regclass('public.store_businesses') IS NOT NULL" \
  "SELECT to_regclass('public.store_devices') IS NOT NULL" \
  "SELECT to_regclass('public.generation_violations') IS NOT NULL" \
  "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='track_rights_declarations' AND column_name='cert_snapshot_json'" \
  "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='tracks' AND column_name='isrc'" \
  "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='generation_jobs' AND column_name='license_ref'" \
  "SELECT to_regclass('public.email_verifications') IS NOT NULL" \
  "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='users' AND column_name='locale'" \
  "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='users' AND column_name='email_verified_at'" \
  "SELECT to_regclass('public.user_roles') IS NOT NULL" \
  "SELECT to_regclass('public.business_profiles') IS NOT NULL" \
  "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='store_businesses' AND column_name='owner_user_id'" ; do
  case "$obj" in
    SELECT\ to_regclass*) want="t" ;;
    *) want="1" ;;
  esac
  got="$(psql_q "$obj;" | tr -d ' \r\n')"
  assert_eq "schema: $obj" "$want" "$got"
done

# ============ T02 auth bootstrap ============
section "T02 auth bootstrap (admin promote, partners, listener)"
STAMP="$(date +%s)-$(rand_hex 3)"
ADMIN_EMAIL="e2e-admin-$STAMP@example.com"
PARTNER_FREE_EMAIL="e2e-pfree-$STAMP@example.com"
PARTNER_A_EMAIL="e2e-pa-$STAMP@example.com"
PARTNER_B_EMAIL="e2e-pb-$STAMP@example.com"
USER_EMAIL="e2e-user-$STAMP@example.com"
PW="E2ePass123!"

code="$(api POST "/auth/register" "" "{\"email\":\"$ADMIN_EMAIL\",\"password\":\"$PW\",\"displayName\":\"e2e-admin\",\"ageConfirmed\":true}")"
assert_status "register admin-candidate" "201" "$code"
ADMIN_USER_ID="$(jget "data.id")"
if [ -z "$ADMIN_USER_ID" ]; then fail "admin user id empty"; else pass "admin user id $ADMIN_USER_ID"; fi
psql_q "UPDATE users SET role='ADMIN' WHERE id='$ADMIN_USER_ID'::uuid;" >/dev/null
role_after="$(psql_q "SELECT role FROM users WHERE id='$ADMIN_USER_ID'::uuid;" | tr -d ' \r\n')"
assert_eq "promote to ADMIN via psql" "ADMIN" "$role_after"

code="$(api POST "/auth/login" "" "{\"email\":\"$ADMIN_EMAIL\",\"password\":\"$PW\"}")"
assert_status "login admin" "200" "$code"
ADMIN_TOKEN="$(jget "data.tokens.accessToken")"
if [ -z "$ADMIN_TOKEN" ]; then fail "admin token empty"; else pass "admin token issued"; fi

register_partner() {
  local email="$1"; local company="$2"
  api POST "/auth/register/partner" "" "{\"email\":\"$email\",\"password\":\"$PW\",\"displayName\":\"$company\",\"company\":\"$company\",\"ageConfirmed\":true}"
}
code="$(register_partner "$PARTNER_FREE_EMAIL" "E2EFreeMusic")"
assert_status "register partnerFree" "201" "$code"
PFREE_USER_ID="$(jget "data.user.id")"
PFREE_PARTNER_ID="$(jget "data.partner.id")"
code="$(register_partner "$PARTNER_A_EMAIL" "E2EA-Music")"
assert_status "register partnerA" "201" "$code"
PA_USER_ID="$(jget "data.user.id")"
PA_PARTNER_ID="$(jget "data.partner.id")"
code="$(register_partner "$PARTNER_B_EMAIL" "E2EB-Music")"
assert_status "register partnerB" "201" "$code"
PB_USER_ID="$(jget "data.user.id")"
PB_PARTNER_ID="$(jget "data.partner.id")"
code="$(api POST "/auth/register" "" "{\"email\":\"$USER_EMAIL\",\"password\":\"$PW\",\"displayName\":\"e2e-listener\",\"ageConfirmed\":true}")"
assert_status "register listener" "201" "$code"
USER_ID="$(jget "data.id")"
# C9 age gate: missing 14+ confirmation is rejected.
code="$(api POST "/auth/register" "" "{\"email\":\"e2e-noage-$STAMP@example.com\",\"password\":\"$PW\",\"displayName\":\"e2e-noage\"}")"
assert_status "register without ageConfirmed -> 400" "400" "$code"

code="$(api POST "/auth/login" "" "{\"email\":\"$PARTNER_A_EMAIL\",\"password\":\"$PW\"}")"
assert_status "login partnerA" "200" "$code"
PA_TOKEN="$(jget "data.tokens.accessToken")"
code="$(api POST "/auth/login" "" "{\"email\":\"$PARTNER_B_EMAIL\",\"password\":\"$PW\"}")"
assert_status "login partnerB" "200" "$code"
PB_TOKEN="$(jget "data.tokens.accessToken")"
code="$(api POST "/auth/login" "" "{\"email\":\"$PARTNER_FREE_EMAIL\",\"password\":\"$PW\"}")"
assert_status "login partnerFree" "200" "$code"
PFREE_TOKEN="$(jget "data.tokens.accessToken")"
code="$(api POST "/auth/login" "" "{\"email\":\"$USER_EMAIL\",\"password\":\"$PW\"}")"
assert_status "login listener" "200" "$code"
USER_TOKEN="$(jget "data.tokens.accessToken")"

# A2: fixtures predate email verification; existing users count as verified.
psql_q "UPDATE users SET email_verified_at = COALESCE(email_verified_at, NOW()) WHERE email IN ('$ADMIN_EMAIL','$PARTNER_FREE_EMAIL','$PARTNER_A_EMAIL','$PARTNER_B_EMAIL','$USER_EMAIL');" >/dev/null
VRFY_COUNT="$(psql_q "SELECT COUNT(*) FROM users WHERE email_verified_at IS NOT NULL AND email IN ('$ADMIN_EMAIL','$PARTNER_FREE_EMAIL','$PARTNER_A_EMAIL','$PARTNER_B_EMAIL','$USER_EMAIL');" | tr -d ' \r\n')"
assert_eq "fixtures verified (A2 backfill)" "5" "$VRFY_COUNT"

# Terms consent bootstrap: commercial surfaces (stream/orders/pre-check)
# require consent to the latest required terms; consent every fixture user.
consent_all_required() {
  local token="$1"
  API_URL="$API" API_TOKEN="$token" python3 - <<'PY'
import json, os, urllib.request
api, tok = os.environ["API_URL"], os.environ["API_TOKEN"]
def call(method, path, data=None):
    # Transport-only retry (Docker host-gateway hiccup): HTTP errors
    # propagate, but a dead network retries instead of killing the run.
    last = None
    for attempt in range(3):
        try:
            req = urllib.request.Request(api + path, method=method,
                data=json.dumps(data).encode() if data is not None else None,
                headers={"Authorization": "Bearer " + tok, "Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=20) as r:
                return r.status, json.load(r)
        except urllib.error.HTTPError:
            raise
        except Exception as e:
            last = e
            if attempt < 2:
                __import__("time").sleep(2)
    raise last
_, pending = call("GET", "/legal/consents/pending")
n = 0
for t in pending.get("data", []):
    st, _ = call("POST", "/legal/consents", {"termsId": t["id"]})
    assert st in (200, 201), st
    n += 1
print(n)
PY
}
for tok in "$ADMIN_TOKEN" "$PFREE_TOKEN" "$PA_TOKEN" "$PB_TOKEN" "$USER_TOKEN"; do
  consented="$(consent_all_required "$tok")"
  if [ "$consented" -ge 1 ] 2>/dev/null; then pass "consented $consented required terms"; else fail "consent bootstrap consented=$consented"; fi
done
code="$(api GET "/legal/consents/pending" "$USER_TOKEN" "")"
assert_status "pending consents empty after bootstrap" "200" "$code"
assert_contains "no pending terms" '"data":[]' "$(cat "$BODY" | tr -d ' \n')"

for pid in "$PFREE_PARTNER_ID" "$PA_PARTNER_ID" "$PB_PARTNER_ID"; do
  code="$(api POST "/admin/review/partner" "$ADMIN_TOKEN" "{\"partnerId\":\"$pid\",\"approve\":true}")"
  assert_status "admin approve partner $pid" "200" "$code"
  assert_contains "partner APPROVED $pid" "APPROVED" "$(cat "$BODY")"
done
pa_status="$(psql_q "SELECT status FROM partner_profiles WHERE id='$PA_PARTNER_ID'::uuid;" | tr -d ' \r\n')"
assert_eq "partnerA APPROVED via psql" "APPROVED" "$pa_status"

# ---- subscriptions: Free stays PENDING, A/B Pro become VERIFIED ----
section "T02b subscriptions (Free PENDING, Pro VERIFIED)"
code="$(api POST "/partner/subscriptions" "$PFREE_TOKEN" '{"provider":"SUNO","planName":"Free"}')"
assert_status "partnerFree create SUNO Free" "201" "$code"
PFREE_SUB_ID="$(jget "data.id")"
code="$(api POST "/partner/subscriptions" "$PA_TOKEN" '{"provider":"SUNO","planName":"Pro"}')"
assert_status "partnerA create SUNO Pro" "201" "$code"
PA_SUB_ID="$(jget "data.id")"
code="$(api POST "/partner/subscriptions" "$PB_TOKEN" '{"provider":"SUNO","planName":"Pro"}')"
assert_status "partnerB create SUNO Pro" "201" "$code"
PB_SUB_ID="$(jget "data.id")"
EXPIRES_FUTURE="$(python3 -c "import datetime; print((datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(days=30)).isoformat().replace('+00:00','Z'))")"
code="$(api POST "/admin/review/subscription" "$ADMIN_TOKEN" "{\"subscriptionId\":\"$PA_SUB_ID\",\"approve\":true,\"expiresAt\":\"$EXPIRES_FUTURE\"}")"
assert_status "admin verify partnerA SUNO Pro" "200" "$code"
assert_contains "partnerA sub VERIFIED" "VERIFIED" "$(cat "$BODY")"
code="$(api POST "/admin/review/subscription" "$ADMIN_TOKEN" "{\"subscriptionId\":\"$PB_SUB_ID\",\"approve\":true,\"expiresAt\":\"$EXPIRES_FUTURE\"}")"
assert_status "admin verify partnerB SUNO Pro" "200" "$code"
pfree_status="$(psql_q "SELECT status FROM partner_ai_subscriptions WHERE id='$PFREE_SUB_ID'::uuid;" | tr -d ' \r\n')"
assert_eq "partnerFree SUNO Free stays PENDING" "PENDING" "$pfree_status"

section "T02c TOTP 2FA enroll -> gate -> recovery -> logout-all -> disable"
code="$(api POST "/auth/totp/enroll" "$USER_TOKEN" "{}")"
assert_status "totp enroll" "200" "$code"
TOTP_SECRET="$(jget "data.secret")"
if [ -z "$TOTP_SECRET" ]; then fail "totp secret empty"; else pass "totp secret issued"; fi
code="$(api POST "/auth/totp/confirm" "$USER_TOKEN" "{\"code\":\"000000\"}")"
assert_status "totp confirm wrong code -> 401" "401" "$code"
TOTP_CODE="$(totp_now "$TOTP_SECRET")"
code="$(api POST "/auth/totp/confirm" "$USER_TOKEN" "{\"code\":\"$TOTP_CODE\"}")"
assert_status "totp confirm correct code" "200" "$code"
RECOVERY0="$(BODY_PATH="$BODY" PYTHONIOENCODING=utf-8 python3 -c "import json,os; print(json.load(open(os.environ['BODY_PATH'],encoding='utf-8'))['data']['recoveryCodes'][0])" 2>/dev/null || echo "")"
if [ -z "$RECOVERY0" ]; then fail "recovery codes empty"; else pass "recovery codes issued"; fi
code="$(api POST "/auth/login" "" "{\"email\":\"$USER_EMAIL\",\"password\":\"$PW\"}")"
assert_status "login without totp -> 403" "403" "$code"
assert_contains "totp required code" "ERR_TOTP_REQUIRED" "$(cat "$BODY")"
code="$(api POST "/auth/login" "" "{\"email\":\"$USER_EMAIL\",\"password\":\"$PW\",\"totpCode\":\"000000\"}")"
assert_status "login wrong totp -> 401" "401" "$code"
assert_contains "totp invalid code" "ERR_TOTP_INVALID" "$(cat "$BODY")"
TOTP_CODE2="$(totp_now "$TOTP_SECRET")"
TOTP_STEP2=$(( $(date +%s) / 30 ))
code="$(api POST "/auth/login" "" "{\"email\":\"$USER_EMAIL\",\"password\":\"$PW\",\"totpCode\":\"$TOTP_CODE2\"}")"
assert_status "login with totp" "200" "$code"
USER_TOKEN_NEW="$(jget "data.tokens.accessToken")"
if [ -z "$USER_TOKEN_NEW" ]; then fail "totp login token empty"; else pass "totp login token issued"; fi
code="$(api POST "/auth/login" "" "{\"email\":\"$USER_EMAIL\",\"password\":\"$PW\",\"totpCode\":\"$RECOVERY0\"}")"
assert_status "login with recovery code" "200" "$code"
code="$(api POST "/auth/login" "" "{\"email\":\"$USER_EMAIL\",\"password\":\"$PW\",\"totpCode\":\"$RECOVERY0\"}")"
assert_status "reused recovery code -> 401" "401" "$code"
code="$(api POST "/auth/logout-all" "$USER_TOKEN_NEW" "{}")"
assert_status "logout-all" "200" "$code"
code="$(api GET "/auth/me" "$USER_TOKEN" "")"
assert_status "pre-logout-all token rejected" "401" "$code"
code="$(api GET "/auth/me" "$USER_TOKEN_NEW" "")"
assert_status "post-logout-all token rejected" "401" "$code"
# TOTP codes are single-use per step: replaying the consumed code fails.
code="$(api POST "/auth/login" "" "{\"email\":\"$USER_EMAIL\",\"password\":\"$PW\",\"totpCode\":\"$TOTP_CODE2\"}")"
assert_status "replayed totp code -> 401" "401" "$code"
# Mint the next code on a fresh step (codes never span a rollover here).
while [ $(( $(date +%s) / 30 )) -eq "$TOTP_STEP2" ]; do sleep 1; done
TOTP_CODE3="$(totp_now "$TOTP_SECRET")"
code="$(api POST "/auth/login" "" "{\"email\":\"$USER_EMAIL\",\"password\":\"$PW\",\"totpCode\":\"$TOTP_CODE3\"}")"
assert_status "login after logout-all" "200" "$code"
USER_TOKEN="$(jget "data.tokens.accessToken")"
code="$(api POST "/auth/totp/disable" "$USER_TOKEN" "{\"password\":\"$PW\"}")"
assert_status "totp disable with password" "200" "$code"
code="$(api POST "/auth/login" "" "{\"email\":\"$USER_EMAIL\",\"password\":\"$PW\"}")"
assert_status "login without totp after disable" "200" "$code"
USER_TOKEN="$(jget "data.tokens.accessToken")"

GEN_NOW="$(now_rfc3339)"
GEN_OK="$(python3 -c "import datetime; print((datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(minutes=1)).isoformat().replace('+00:00','Z'))")"

section "T03 pre-check 403 on Suno Free (ERR_NON_COMMERCIAL_TIER)"
SHA_FREE="$(rand_hex 32)"
code="$(api POST "/partner/pre-check" "$PFREE_TOKEN" "{\"provider\":\"SUNO\",\"audioSha256\":\"$SHA_FREE\",\"fileName\":\"free-demo.mp3\",\"generatedAt\":\"$GEN_OK\",\"subscriptionId\":\"$PFREE_SUB_ID\",\"requiresActiveSub\":true}")"
assert_status "pre-check Suno Free -> 403" "403" "$code"
assert_contains "Suno Free gate code" "ERR_NON_COMMERCIAL_TIER" "$(cat "$BODY")"

section "T04 pre-check 403 on out-of-window generated date"
GEN_RETRO="2020-01-01T00:00:00Z"
SHA_RETRO="$(rand_hex 32)"
code="$(api POST "/partner/pre-check" "$PA_TOKEN" "{\"provider\":\"SUNO\",\"audioSha256\":\"$SHA_RETRO\",\"fileName\":\"retro.mp3\",\"generatedAt\":\"$GEN_RETRO\",\"subscriptionId\":\"$PA_SUB_ID\",\"requiresActiveSub\":true}")"
assert_status "pre-check retroactive date -> 403" "403" "$code"
assert_contains "retroactive gate code" "ERR_RETROACTIVE_GENERATION_DATE" "$(cat "$BODY")"
GEN_AFTER_EXPIRY="$(python3 -c "import datetime; print((datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(days=31)).isoformat().replace('+00:00','Z'))")"
SHA_AFTER="$(rand_hex 32)"
code="$(api POST "/partner/pre-check" "$PA_TOKEN" "{\"provider\":\"SUNO\",\"audioSha256\":\"$SHA_AFTER\",\"fileName\":\"after-expiry.mp3\",\"generatedAt\":\"$GEN_AFTER_EXPIRY\",\"subscriptionId\":\"$PA_SUB_ID\",\"requiresActiveSub\":true}")"
assert_status "pre-check after expiry -> 403" "403" "$code"
assert_contains "after-expiry gate code" "ERR_NON_COMMERCIAL_TIER" "$(cat "$BODY")"

section "T05 pre-check 403 on SYNC-only plan (ERR_SYNC_ONLY_LICENSE)"
SHA_SYNC="$(rand_hex 32)"
code="$(api POST "/partner/pre-check" "$PA_TOKEN" "{\"provider\":\"SOUNDRAW\",\"audioSha256\":\"$SHA_SYNC\",\"fileName\":\"sync-only.mp3\",\"generatedAt\":\"$GEN_OK\",\"requiresActiveSub\":false}")"
assert_status "pre-check SOUNDRAW SYNC-only -> 403" "403" "$code"
assert_contains "sync-only gate code" "ERR_SYNC_ONLY_LICENSE" "$(cat "$BODY")"
SHA_AIVA_STD="$(rand_hex 32)"
code="$(api POST "/partner/pre-check" "$PA_TOKEN" "{\"provider\":\"AIVA\",\"planTierUsed\":\"Standard\",\"audioSha256\":\"$SHA_AIVA_STD\",\"fileName\":\"aiva-std.mp3\",\"generatedAt\":\"$GEN_OK\",\"requiresActiveSub\":false}")"
assert_status "pre-check AIVA Standard SYNC-only -> 403" "403" "$code"
assert_contains "AIVA Standard sync-only gate code" "ERR_SYNC_ONLY_LICENSE" "$(cat "$BODY")"
policy_allows="$(psql_q "SELECT allows_standalone_streaming FROM ai_provider_policies WHERE provider='SOUNDRAW';" | tr -d ' \r\n')"
assert_eq "SOUNDRAW allows_standalone_streaming=false via psql" "f" "$policy_allows"

section "T05b pre-check 403 on post-cutoff generation (B2 Udio 2025-10-30)"
SHA_CUTOFF="$(rand_hex 32)"
code="$(api POST "/partner/pre-check" "$PA_TOKEN" "{\"provider\":\"UDIO\",\"audioSha256\":\"$SHA_CUTOFF\",\"fileName\":\"post-cutoff.mp3\",\"generatedAt\":\"$GEN_OK\",\"requiresActiveSub\":false}")"
assert_status "pre-check UDIO post-cutoff -> 403" "403" "$code"
assert_contains "cutoff gate code" "ERR_NON_COMMERCIAL_TIER" "$(cat "$BODY")"
assert_contains "cutoff message" "not eligible for distribution" "$(cat "$BODY")"
cutoff_db="$(psql_q "SELECT max_generated_at::date::text FROM ai_provider_policies WHERE provider='UDIO';" | tr -d ' \r\n')"
assert_eq "UDIO max_generated_at=2025-10-30 via psql" "2025-10-30" "$cutoff_db"

section "T05c ownership gate: ELEVENLABS allow + SOUNDRAW full block"
code="$(api POST "/partner/subscriptions" "$PA_TOKEN" '{"provider":"ELEVENLABS","planName":"Creator"}')"
assert_status "partnerA create ELEVENLABS Creator" "201" "$code"
EL_SUB_ID="$(jget "data.id")"
code="$(api POST "/admin/review/subscription" "$ADMIN_TOKEN" "{\"subscriptionId\":\"$EL_SUB_ID\",\"approve\":true,\"expiresAt\":\"$EXPIRES_FUTURE\"}")"
assert_status "admin verify ELEVENLABS Creator" "200" "$code"
assert_contains "elevenlabs sub VERIFIED" "VERIFIED" "$(cat "$BODY")"
SHA_EL="$(rand_hex 32)"
code="$(api POST "/partner/pre-check" "$PA_TOKEN" "{\"provider\":\"ELEVENLABS\",\"planTierUsed\":\"Creator\",\"audioSha256\":\"$SHA_EL\",\"fileName\":\"eleven.wav\",\"generatedAt\":\"$GEN_OK\",\"subscriptionId\":\"$EL_SUB_ID\",\"requiresActiveSub\":true}")"
assert_status "pre-check ELEVENLABS Creator -> 200" "200" "$code"
SHA_EL_S="$(rand_hex 32)"
code="$(api POST "/partner/pre-check" "$PA_TOKEN" "{\"provider\":\"ELEVENLABS\",\"planTierUsed\":\"Starter\",\"audioSha256\":\"$SHA_EL_S\",\"fileName\":\"eleven-starter.wav\",\"generatedAt\":\"$GEN_OK\",\"subscriptionId\":\"$EL_SUB_ID\",\"requiresActiveSub\":true}")"
assert_status "pre-check ELEVENLABS Starter -> 403" "403" "$code"
assert_contains "starter gate code" "ERR_NON_COMMERCIAL_TIER" "$(cat "$BODY")"
SHA_SR_A="$(rand_hex 32)"
code="$(api POST "/partner/pre-check" "$PA_TOKEN" "{\"provider\":\"SOUNDRAW\",\"planTierUsed\":\"Artist Pro\",\"audioSha256\":\"$SHA_SR_A\",\"fileName\":\"soundraw-artist.mp3\",\"generatedAt\":\"$GEN_OK\",\"requiresActiveSub\":false}")"
assert_status "pre-check SOUNDRAW Artist -> 403" "403" "$code"
assert_contains "soundraw ownership code" "ERR_SYNC_ONLY_LICENSE" "$(cat "$BODY")"
assert_contains "soundraw ownership message" "소유권" "$(cat "$BODY")"

# ---- fixture helpers (ffmpeg sine fixtures; WAV bypasses bitrate gate, MP3 enforces it) ----
FIX_DIR="$TMP_DIR/fixtures"
mkdir -p "$FIX_DIR"
# Unique per run: fixtures must not collide with rows committed by previous
# runs against the same persistent DB (duplicate SHA-256 is a 409 by design).
RUN_ID="e2e-$(date +%s)-$$"
HAVE_FFMPEG=1
command -v ffmpeg >/dev/null 2>&1 || HAVE_FFMPEG=0
command -v ffprobe >/dev/null 2>&1 || HAVE_FFMPEG=0

make_fixture() {
  local out="$1"; local meta_args="${2:-}"; local secs="${3:-5}"
  if [ "$HAVE_FFMPEG" -eq 0 ]; then return 1; fi
  # Re-parse honoring embedded quotes: metadata values contain spaces.
  # (Callers are hardcoded below; no untrusted input reaches this eval.)
  local -a extra=()
  if [ -n "$meta_args" ]; then
    # shellcheck disable=SC2206
    eval "extra=($meta_args)"
  fi
  ffmpeg -hide_banner -loglevel error -y -f lavfi -i "sine=frequency=440:duration=$secs" \
    -ar 44100 -ac 2 -metadata comment="avibe-e2e run $RUN_ID" "${extra[@]}" "$out"
}

upload_presigned() {
  local url="$1"; local file="$2"
  # Retarget cluster-local signed hosts to the host-reachable S3 endpoint.
  # SigV4 signs the host header, so a retargeted URL must drop the query
  # signature (LocalStack accepts the unsigned PUT; the signature path itself
  # is covered by backend storage unit tests). URLs whose host is already
  # reachable keep their signature untouched.
  url="$(SIGNED_URL="$url" PUBLIC_EP="$S3_PUBLIC_ENDPOINT" python3 -c "
import os
from urllib.parse import urlsplit, urlunsplit
raw = os.environ.get('SIGNED_URL', '')
try:
  u = urlsplit(raw)
  p = urlsplit(os.environ.get('PUBLIC_EP', ''))
  if u.scheme and p.scheme and u.netloc != p.netloc:
    print(urlunsplit((p.scheme, p.netloc, u.path, '', '')))
  else:
    print(raw)
except Exception:
  print(raw)
" 2>/dev/null || printf '%s' "$url")"
  curl -s -o /dev/null -w "%{http_code}" --max-time 60 -X PUT --data-binary "@$file" "$url" 2>/dev/null || echo "000"
}

# precheck_and_upload: args token provider sha filename generatedAt subId requiresActiveSub fixture
# Prints pre-check status to stdout; writes stagingKey/uploadUrl to
# $TMP_DIR/precheck.key and $TMP_DIR/precheck.url (safe under command substitution).
precheck_and_upload() {
  local token="$1" provider="$2" sha="$3" fname="$4" gen="$5" sub="$6" reqsub="$7" fixture="$8"
  local payload
  payload="$(python3 -c "import json; print(json.dumps({'provider':'$provider','audioSha256':'$sha','fileName':'$fname','generatedAt':'$gen','subscriptionId':'$sub','requiresActiveSub': True if '$reqsub'=='true' else False}))")"
  local code key url
  code="$(api POST "/partner/pre-check" "$token" "$payload")"
  key="$(jget "data.stagingKey")"
  url="$(jget "data.uploadUrl")"
  printf '%s' "$key" >"$TMP_DIR/precheck.key"
  printf '%s' "$url" >"$TMP_DIR/precheck.url"
  if [ "$code" = "200" ] && [ -n "$url" ] && [ -f "$fixture" ]; then
    local up
    up="$(upload_presigned "$url" "$fixture")"
    if [ "$up" != "200" ] && [ "$up" != "201" ] && [ "$up" != "204" ]; then
      echo "UPLOAD:$up" >&2
    fi
  fi
  printf '%s' "$code"
}

finalize_track() {
  local token="$1" key="$2" title="$3" provider="$4" sub="$5" sha="$6" generated="$7"
  local payload
  payload="$(python3 -c "import json; print(json.dumps({'stagingKey':'$key','title':'$title','provider':'$provider','audioSha256':'$sha','generatedAt':'$generated','subscriptionId':'$sub','disclosure':'AI-generated with $provider (commercial tier)','rights':{'declaresOwnership':True,'declaresNoVoiceClone':True,'declaresTrainingConsent':True,'subscriptionId':'$sub'}}))")"
  api POST "/partner/finalize" "$token" "$payload"
}

section "T06 duplicate SHA-256 block (409 ERR_DUPLICATE_AUDIO_FILE)"
if [ "$HAVE_FFMPEG" -eq 0 ]; then
  skip "T06 needs ffmpeg/ffprobe for upload fixtures"
else
  DUP_FIX="$FIX_DIR/dup.wav"
  make_fixture "$DUP_FIX" "" 3
  DUP_SHA="$(file_sha256 "$DUP_FIX")"
  code="$(precheck_and_upload "$PA_TOKEN" "SUNO" "$DUP_SHA" "dup.wav" "$GEN_OK" "$PA_SUB_ID" "true" "$DUP_FIX")"
  assert_status "dup first pre-check pass" "200" "$code"
  DUP_KEY="$(cat "$TMP_DIR/precheck.key" 2>/dev/null || echo "")"
  if [ -z "$DUP_KEY" ]; then fail "dup stagingKey empty";
  else
    code="$(finalize_track "$PA_TOKEN" "$DUP_KEY" "E2E Dup Track" "SUNO" "$PA_SUB_ID" "$DUP_SHA" "$GEN_OK")"
    assert_status "dup finalize -> 201" "201" "$code"
    DUP_TRACK_ID="$(jget "data.trackId")"
    DUP_JOB_ID="$(jget "data.jobId")"
    if [ -z "$DUP_TRACK_ID" ]; then fail "dup trackId empty"; else pass "dup track $DUP_TRACK_ID job $DUP_JOB_ID"; fi
  fi
  code="$(api POST "/partner/pre-check" "$PA_TOKEN" "{\"provider\":\"SUNO\",\"audioSha256\":\"$DUP_SHA\",\"fileName\":\"dup-again.wav\",\"generatedAt\":\"$GEN_OK\",\"subscriptionId\":\"$PA_SUB_ID\",\"requiresActiveSub\":true}")"
  assert_status "dup second pre-check -> 409" "409" "$code"
  assert_contains "dup gate code" "ERR_DUPLICATE_AUDIO_FILE" "$(cat "$BODY")"
  dup_count="$(psql_q "SELECT COUNT(*) FROM tracks WHERE original_object_key LIKE '%$DUP_SHA%';" | tr -d ' \r\n')"
  assert_eq "dup sha present once via psql" "1" "$dup_count"
  if [ -n "${DUP_KEY:-}" ]; then
    WRONG_SHA="ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
    code="$(finalize_track "$PA_TOKEN" "$DUP_KEY" "E2E Bypass Attempt" "SUNO" "$PA_SUB_ID" "$WRONG_SHA" "$GEN_OK")"
    assert_status "finalize sha mismatch -> 403" "403" "$code"
    assert_contains "finalize bypass code" "ERR_FORBIDDEN" "$(cat "$BODY")"
    # Rights warranties are enforced server-side (missing declares -> 400,
    # checked before the duplicate gate so this payload is deterministic).
    RIGHTS_BYPASS="$(python3 -c "import json; print(json.dumps({'stagingKey':'$DUP_KEY','title':'E2E Rights Bypass','provider':'SUNO','audioSha256':'$DUP_SHA','generatedAt':'$GEN_OK','subscriptionId':'$PA_SUB_ID','rights':{'declaresOwnership':False,'declaresNoVoiceClone':True,'declaresTrainingConsent':True,'subscriptionId':'$PA_SUB_ID'}}))")"
    code="$(api POST "/partner/finalize" "$PA_TOKEN" "$RIGHTS_BYPASS")"
    assert_status "finalize missing warranty -> 400" "400" "$code"
    assert_contains "finalize warranty code" "ERR_INVALID_INPUT" "$(cat "$BODY")"
    # KOMCA-trusted tracks are refused (C3).
    TRUSTED_BYPASS="$(python3 -c "import json; print(json.dumps({'stagingKey':'$DUP_KEY','title':'E2E Trusted Bypass','provider':'SUNO','audioSha256':'$DUP_SHA','generatedAt':'$GEN_OK','subscriptionId':'$PA_SUB_ID','rights':{'declaresOwnership':True,'declaresNoVoiceClone':True,'declaresTrainingConsent':True,'subscriptionId':'$PA_SUB_ID','collectiveTrustStatus':'TRUSTED','collectiveName':'KOMCA'}}))")"
    code="$(api POST "/partner/finalize" "$PA_TOKEN" "$TRUSTED_BYPASS")"
    assert_status "finalize collective TRUSTED -> 400" "400" "$code"
  fi
fi

section "T07 worker FFprobe block on Free-Trial-tagged fixture"
if [ "$HAVE_FFMPEG" -eq 0 ]; then
  skip "T07 needs ffmpeg/ffprobe"
else
  code="$(api GET "/admin/policies" "$ADMIN_TOKEN" "")"
  assert_status "admin list policies" "200" "$code"
  ORIG_BLOCKED="$(psql_q "SELECT COALESCE(array_to_string(blocked_metadata_keywords, '|'),'') FROM ai_provider_policies WHERE provider='SUNO';" | tr -d '\r\n')"
  info "SUNO blocked before: $ORIG_BLOCKED"
  # Add free-trial (and keep existing) via real admin API; min 192, allows true.
  NEW_BLOCKED_JSON="$(python3 -c "
import json
orig='''$ORIG_BLOCKED'''.split('|') if '''$ORIG_BLOCKED''' else []
seen=[]
for k in orig+['free-trial','Free Trial']:
  k=k.strip()
  if k and k not in seen: seen.append(k)
print(json.dumps(seen))
")"
  UPDATE_PAYLOAD="$(python3 -c "
import json
print(json.dumps({'allowsStandaloneStreaming':True,'minBitrateKbps':192,'blockedMetadataKeywords':json.loads('''$NEW_BLOCKED_JSON'''),'rejectionMessageKo':'Suno 무료 플랜 음원은 단독 스트리밍이 불가합니다.'}))
")"
  code="$(api PUT "/admin/policies/SUNO" "$ADMIN_TOKEN" "$UPDATE_PAYLOAD")"
  assert_status "admin add free-trial keyword" "200" "$code"
  assert_contains "policy has free-trial" "free-trial" "$(cat "$BODY")"
  BLOCK_FIX="$FIX_DIR/blocked.mp3"
  # MP3 with comment tag containing free-trial triggers CheckBlockedMetadata.
  make_fixture "$BLOCK_FIX" "-metadata comment=\"free-trial demo render $RUN_ID\" -codec:a libmp3lame -b:a 128k" 4
  BLOCK_SHA="$(file_sha256 "$BLOCK_FIX")"
  code="$(precheck_and_upload "$PA_TOKEN" "SUNO" "$BLOCK_SHA" "blocked.mp3" "$GEN_OK" "$PA_SUB_ID" "true" "$BLOCK_FIX")"
  assert_status "blocked pre-check passes (gate has no metadata yet)" "200" "$code"
  BLOCK_KEY="$(cat "$TMP_DIR/precheck.key" 2>/dev/null || echo "")"
  code="$(finalize_track "$PA_TOKEN" "$BLOCK_KEY" "E2E Blocked FreeTrial" "SUNO" "$PA_SUB_ID" "$BLOCK_SHA" "$GEN_OK")"
  assert_status "blocked finalize -> 201" "201" "$code"
  BLOCK_TRACK_ID="$(jget "data.trackId")"
  BLOCK_JOB_ID="$(jget "data.jobId")"
  if wait_psql_eq "SELECT status FROM tracks WHERE id='$BLOCK_TRACK_ID'::uuid;" "LICENSE_GATE_REJECTED" 150; then
    pass "worker rejected Free-Trial fixture (LICENSE_GATE_REJECTED)"
  else
    got="$(psql_q "SELECT status FROM tracks WHERE id='$BLOCK_TRACK_ID'::uuid;" | tr -d ' \r\n')"
    fail "worker reject timeout (track status=$got)"
  fi
  job_status="$(psql_q "SELECT status FROM transcoding_jobs WHERE id='$BLOCK_JOB_ID'::uuid;" | tr -d ' \r\n')"
  assert_eq "blocked job FAILED" "FAILED" "$job_status"
  rej_reason="$(psql_q "SELECT COALESCE(rejection_reason_ko,'') FROM tracks WHERE id='$BLOCK_TRACK_ID'::uuid;")"
  assert_contains "rejection reason Korean" "차단된 메타데이터" "$rej_reason"
  # Restore original policy so happy path is unaffected.
  RESTORE_JSON="$(python3 -c "
import json
orig='''$ORIG_BLOCKED'''.split('|') if '''$ORIG_BLOCKED''' else []
print(json.dumps([k for k in orig if k.strip()]))
")"
  RESTORE_PAYLOAD="$(python3 -c "
import json
print(json.dumps({'allowsStandaloneStreaming':True,'minBitrateKbps':192,'blockedMetadataKeywords':json.loads('''$RESTORE_JSON'''),'rejectionMessageKo':'Suno 무료 플랜 음원은 단독 스트리밍이 불가합니다.'}))
")"
  code="$(api PUT "/admin/policies/SUNO" "$ADMIN_TOKEN" "$RESTORE_PAYLOAD")"
  assert_status "restore SUNO policy" "200" "$code"
  # Tampered upload: declared SHA differs from staged bytes -> worker rejects.
  TAMPER_FIX="$FIX_DIR/tamper.wav"
  make_fixture "$TAMPER_FIX" "" 2
  TAMPER_SHA="$(rand_hex 32)"
  code="$(precheck_and_upload "$PA_TOKEN" "SUNO" "$TAMPER_SHA" "tamper.wav" "$GEN_OK" "$PA_SUB_ID" "true" "$TAMPER_FIX")"
  assert_status "tampered pre-check pass (bytes unchecked yet)" "200" "$code"
  TAMPER_KEY="$(cat "$TMP_DIR/precheck.key" 2>/dev/null || echo "")"
  code="$(finalize_track "$PA_TOKEN" "$TAMPER_KEY" "E2E Tampered Track" "SUNO" "$PA_SUB_ID" "$TAMPER_SHA" "$GEN_OK")"
  assert_status "tampered finalize -> 201" "201" "$code"
  TAMPER_TRACK_ID="$(jget "data.trackId")"
  if wait_psql_eq "SELECT status FROM tracks WHERE id='$TAMPER_TRACK_ID'::uuid;" "LICENSE_GATE_REJECTED" 150; then
    pass "worker rejected tampered bytes (LICENSE_GATE_REJECTED)"
  else
    got="$(psql_q "SELECT status FROM tracks WHERE id='$TAMPER_TRACK_ID'::uuid;" | tr -d ' \r\n')"
    fail "tamper reject timeout (track status=$got)"
  fi
  tamper_reason="$(psql_q "SELECT COALESCE(rejection_reason_ko,'') FROM tracks WHERE id='$TAMPER_TRACK_ID'::uuid;")"
  assert_contains "tamper reason integrity" "무결성 검증 실패" "$tamper_reason"
fi

# Multipart cover upload: api() always sends JSON, so covers get their own helper.
upload_cover() {
  local token="$1"; local pid="$2"; local file="$3"
  local -a args=(-s -o "$BODY" -w "%{http_code}" -X PUT "$API/playlists/$pid/cover"
    -F "cover=@$file" --max-time 30)
  if [ -n "$token" ]; then args+=(-H "Authorization: Bearer $token"); fi
  curl "${args[@]}" 2>"$TMP_DIR/curl.err" || echo "000"
}

section "T08 happy path: HLS + APPROVED + playlist + stream"
if [ "$HAVE_FFMPEG" -eq 0 ]; then
  skip "T08 needs ffmpeg/ffprobe"
else
  HAPPY_FIX="$FIX_DIR/happy.wav"
  make_fixture "$HAPPY_FIX" '-metadata title="E2E Happy" -metadata artist="E2E"' 6
  HAPPY_SHA="$(file_sha256 "$HAPPY_FIX")"
  code="$(precheck_and_upload "$PA_TOKEN" "SUNO" "$HAPPY_SHA" "happy.wav" "$GEN_OK" "$PA_SUB_ID" "true" "$HAPPY_FIX")"
  assert_status "happy pre-check pass" "200" "$code"
  HAPPY_KEY="$(cat "$TMP_DIR/precheck.key" 2>/dev/null || echo "")"
  code="$(finalize_track "$PA_TOKEN" "$HAPPY_KEY" "E2E Happy Track" "SUNO" "$PA_SUB_ID" "$HAPPY_SHA" "$GEN_OK")"
  assert_status "happy finalize -> 201" "201" "$code"
  HAPPY_TRACK_ID="$(jget "data.trackId")"
  HAPPY_JOB_ID="$(jget "data.jobId")"
  if [ -z "$HAPPY_TRACK_ID" ]; then fail "happy trackId empty"; else pass "happy track $HAPPY_TRACK_ID job $HAPPY_JOB_ID"; fi
  if wait_psql_eq "SELECT status FROM tracks WHERE id='$HAPPY_TRACK_ID'::uuid;" "LICENSE_GATE_PENDING" 240; then
    pass "happy track LICENSE_GATE_PENDING (worker HLS done, awaiting Gate 4 admin review)"
  else
    got="$(psql_q "SELECT status FROM tracks WHERE id='$HAPPY_TRACK_ID'::uuid;" | tr -d ' \r\n')"
    fail "happy LICENSE_GATE_PENDING timeout (status=$got)"
  fi
  job_ok="$(psql_q "SELECT status FROM transcoding_jobs WHERE id='$HAPPY_JOB_ID'::uuid;" | tr -d ' \r\n')"
  assert_eq "happy job SUCCEEDED" "SUCCEEDED" "$job_ok"
  hls_prefix="$(psql_q "SELECT COALESCE(hls_prefix,'') FROM tracks WHERE id='$HAPPY_TRACK_ID'::uuid;" | tr -d '\r\n')"
  if [ -z "$hls_prefix" ]; then fail "happy hls_prefix empty"; else pass "happy hls_prefix $hls_prefix"; fi
  qdepth="$(redis_q LLEN transcode:queue 2>/dev/null | tr -d '\r\n')"
  assert_eq "redis transcode:queue drained" "0" "$qdepth"
  # Gate 4 pre-approval check: user cannot stream before admin approval.
  code="$(api GET "/tracks/$HAPPY_TRACK_ID/stream" "$USER_TOKEN" "")"
  assert_status "stream before Gate 4 approval -> 403" "403" "$code"
  # APPROVED: admin review approve transitions LICENSE_GATE_PENDING -> READY.
  code="$(api POST "/admin/review" "$ADMIN_TOKEN" "{\"trackId\":\"$HAPPY_TRACK_ID\",\"approve\":true}")"
  assert_status "admin review approve happy" "200" "$code"
  assert_contains "happy now READY" "READY" "$(cat "$BODY")"
  code="$(api GET "/tracks?limit=50" "" "")"
  assert_status "public list tracks" "200" "$code"
  assert_contains "happy in public list" "$HAPPY_TRACK_ID" "$(cat "$BODY")"
  assert_contains "list envelope carries total" '"total"' "$(cat "$BODY")"
  # Server-side search + sort: q matches the happy-path title, unknown sort 400s.
  code="$(api GET "/tracks?q=e2e&sort=recent&limit=10" "" "")"
  assert_status "track search q+sort" "200" "$code"
  assert_contains "search finds happy track" "$HAPPY_TRACK_ID" "$(cat "$BODY")"
  code="$(api GET "/tracks?sort=bogus" "" "")"
  assert_status "unknown sort rejected" "400" "$code"
  # Playlist: create + add + list.
  code="$(api POST "/playlists" "$USER_TOKEN" '{"title":"E2E Mix","isPublic":false}')"
  assert_status "playlist create" "201" "$code"
  PLAYLIST_ID="$(jget "data.id")"
  code="$(api POST "/playlists/$PLAYLIST_ID/tracks" "$USER_TOKEN" "{\"trackId\":\"$HAPPY_TRACK_ID\"}")"
  assert_status "playlist add happy track" "201" "$code"
  code="$(api GET "/playlists/$PLAYLIST_ID/tracks" "$USER_TOKEN" "")"
  assert_status "playlist list tracks" "200" "$code"
  assert_contains "playlist contains happy" "$HAPPY_TRACK_ID" "$(cat "$BODY")"
  # Playlist lifecycle: get + update + reorder + remove + delete.
  code="$(api GET "/playlists/$PLAYLIST_ID" "$USER_TOKEN" "")"
  assert_status "playlist get" "200" "$code"
  code="$(api PUT "/playlists/$PLAYLIST_ID" "$USER_TOKEN" '{"title":"E2E Mix v2","isPublic":true}')"
  assert_status "playlist rename" "200" "$code"
  assert_contains "playlist renamed" "E2E Mix v2" "$(cat "$BODY")"
  code="$(api PUT "/playlists/$PLAYLIST_ID/tracks/reorder" "$USER_TOKEN" "{\"trackIds\":[\"$HAPPY_TRACK_ID\"]}")"
  assert_status "playlist reorder" "200" "$code"
  code="$(api DELETE "/playlists/$PLAYLIST_ID/tracks/$HAPPY_TRACK_ID" "$USER_TOKEN" "")"
  assert_status "playlist remove track" "200" "$code"
  code="$(api GET "/playlists/$PLAYLIST_ID/tracks" "$USER_TOKEN" "")"
  assert_status "playlist tracks after remove" "200" "$code"
  # Playlist cover: upload + serve + guards + remove.
  ffmpeg -hide_banner -loglevel error -y -f lavfi -i testsrc=size=640x480:rate=1 -frames:v 1 "$TMP_DIR/cover.png"
  code="$(upload_cover "$USER_TOKEN" "$PLAYLIST_ID" "$TMP_DIR/cover.png")"
  assert_status "playlist cover upload" "200" "$code"
  assert_contains "coverUrl in upload response" "covers/playlists/$PLAYLIST_ID/" "$(cat "$BODY")"
  COVER_URL="$(jget "data.coverUrl")"
  if [ -z "$COVER_URL" ]; then fail "coverUrl empty"; else pass "coverUrl served"; fi
  cover_key="$(psql_q "SELECT COALESCE(cover_object_key,'') FROM playlists WHERE id='$PLAYLIST_ID'::uuid;" | tr -d '\r\n')"
  case "$cover_key" in
    covers/playlists/"$PLAYLIST_ID"/*.jpg) pass "cover key content-addressed" ;;
    *) fail "cover key unexpected ($cover_key)" ;;
  esac
  if [ -n "$COVER_URL" ]; then
    cover_code="$(curl -s -o "$TMP_DIR/cover.out.jpg" -w "%{http_code}" --max-time 20 "$(retarget_hls "$COVER_URL")" 2>/dev/null || echo "000")"
    if [ "$cover_code" = "200" ] && [ -s "$TMP_DIR/cover.out.jpg" ]; then
      pass "cover bytes fetchable (unsigned)"
      cover_magic="$(head -c 3 "$TMP_DIR/cover.out.jpg" | od -An -tx1 2>/dev/null | tr -d ' \n' || echo "")"
      if [ "$cover_magic" = "ffd8ff" ]; then pass "cover re-encoded to JPEG"; else fail "cover not JPEG (magic=$cover_magic)"; fi
    else
      fail "cover fetch failed (http=$cover_code)"
    fi
  fi
  code="$(upload_cover "$PA_TOKEN" "$PLAYLIST_ID" "$TMP_DIR/cover.png")"
  assert_status "non-owner cover upload -> 403" "403" "$code"
  code="$(upload_cover "" "$PLAYLIST_ID" "$TMP_DIR/cover.png")"
  assert_status "anonymous cover upload -> 401" "401" "$code"
  printf 'not-an-image' >"$TMP_DIR/notimg.txt"
  code="$(upload_cover "$USER_TOKEN" "$PLAYLIST_ID" "$TMP_DIR/notimg.txt")"
  assert_status "non-image cover upload -> 400" "400" "$code"
  code="$(api DELETE "/playlists/$PLAYLIST_ID/cover" "$USER_TOKEN" "")"
  assert_status "playlist cover remove" "200" "$code"
  assert_contains "cover removed flag" '"removed":true' "$(cat "$BODY" | tr -d ' ')"
  code="$(api GET "/playlists/$PLAYLIST_ID" "$USER_TOKEN" "")"
  assert_status "playlist get after cover remove" "200" "$code"
  case "$(cat "$BODY")" in
    *coverUrl*) fail "coverUrl still present after remove" ;;
    *) pass "coverUrl gone after remove" ;;
  esac
  code="$(api DELETE "/playlists/$PLAYLIST_ID" "$USER_TOKEN" "")"
  assert_status "playlist delete" "200" "$code"
  code="$(api GET "/playlists/$PLAYLIST_ID" "$USER_TOKEN" "")"
  assert_status "playlist get after delete -> 404" "404" "$code"
  # Stream: login required; free tier gets the 128k SQ variant.
  code="$(api GET "/tracks/$HAPPY_TRACK_ID/stream" "" "")"
  assert_status "anonymous stream -> 401" "401" "$code"
  code="$(api GET "/tracks/$HAPPY_TRACK_ID/stream" "$USER_TOKEN" "")"
  assert_status "stream grant" "200" "$code"
  STREAM_URL="$(jget "data.url")"
  STREAM_JTI="$(jget "data.jti")"
  assert_eq "free tier quality SQ" "SQ" "$(jget "data.quality")"
  if [[ "$STREAM_URL" == *"stream_0.m3u8"* && "$STREAM_URL" == *"sig="* && "$STREAM_URL" == *"exp="* ]]; then
    pass "stream URL signed (stream_0.m3u8 + exp/jti/sig)"
  else
    fail "stream URL not signed: $(printf '%s' "$STREAM_URL" | head -c 300)"
  fi
  if [ -n "$STREAM_URL" ]; then
    hls_code="$(curl -s -o "$TMP_DIR/variant.m3u8" -w "%{http_code}" --max-time 20 "$(retarget_hls "$STREAM_URL")" 2>/dev/null || echo "000")"
    if [ "$hls_code" = "200" ] && grep -q "#EXTM3U" "$TMP_DIR/variant.m3u8" 2>/dev/null; then
      pass "HLS stream_0.m3u8 fetchable (#EXTM3U)"
    else
      fail "HLS variant fetch failed (http=$hls_code)"
    fi
  fi
  # HQ gate: an ACTIVE pass upgrades the grant to the master playlist.
  E2E_PLAN_ID="$(psql_q "SELECT id::text FROM billing_plans WHERE code='LISTENER_PLUS_MONTHLY';" | tr -d ' \r\n')"
  psql_q "INSERT INTO billing_subscriptions (user_id,plan_id,status,current_period_start,current_period_end) VALUES ('$USER_ID'::uuid,'$E2E_PLAN_ID'::uuid,'ACTIVE',NOW(),NOW()+interval '30 days') ON CONFLICT (user_id) WHERE status='ACTIVE' DO UPDATE SET status='ACTIVE', current_period_end=NOW()+interval '30 days';" >/dev/null
  code="$(api GET "/tracks/$HAPPY_TRACK_ID/stream" "$USER_TOKEN" "")"
  assert_status "stream grant (pass)" "200" "$code"
  assert_eq "pass quality HQ" "HQ" "$(jget "data.quality")"
  assert_contains "pass gets master playlist" "master.m3u8" "$(cat "$BODY")"
  psql_q "DELETE FROM billing_subscriptions WHERE user_id='$USER_ID'::uuid;" >/dev/null
  # Heartbeat: small deltas accumulate; the delta crossing 30s counts once.
  for i in 1 2; do
    code="$(api POST "/playback/heartbeat" "$USER_TOKEN" "{\"trackId\":\"$HAPPY_TRACK_ID\",\"positionMs\":$((i * 12000)),\"playMs\":12000,\"jti\":\"$STREAM_JTI\"}")"
    assert_status "heartbeat 12s delta #$i" "200" "$code"
    assert_contains "delta #$i not yet counted" '"countedAsPlay":false' "$(cat "$BODY")"
  done
  code="$(api POST "/playback/heartbeat" "$USER_TOKEN" "{\"trackId\":\"$HAPPY_TRACK_ID\",\"positionMs\":36000,\"playMs\":12000,\"jti\":\"$STREAM_JTI\"}")"
  assert_status "heartbeat 12s delta #3 (crosses 30s)" "200" "$code"
  assert_contains "crossing delta counted" '"countedAsPlay":true' "$(cat "$BODY")"
  # B-06: an instant 35s claim clamps to elapsed+tolerance (~15s), so right
  # after the counted delta above it does NOT count again.
  code="$(api POST "/playback/heartbeat" "$USER_TOKEN" "{\"trackId\":\"$HAPPY_TRACK_ID\",\"positionMs\":31000,\"playMs\":35000,\"jti\":\"$STREAM_JTI\"}")"
  assert_status "heartbeat instant 35s clamped" "200" "$code"
  assert_contains "clamped delta not counted" '"countedAsPlay":false' "$(cat "$BODY")"
  clamped_ms="$(psql_q "SELECT play_ms FROM streaming_logs WHERE track_id='$HAPPY_TRACK_ID'::uuid ORDER BY played_at DESC LIMIT 1;" | tr -d ' \r\n')"
  if [ "$clamped_ms" -le 25000 ] 2>/dev/null; then pass "stored play_ms clamped ($clamped_ms)"; else fail "stored play_ms not clamped ($clamped_ms)"; fi
  # B-06 red drill: a 1-hour single claim earns only ~15s of credit. It counts
  # here because 15s (prior clamped row) + 15s crosses 30s honestly.
  code="$(api POST "/playback/heartbeat" "$USER_TOKEN" "{\"trackId\":\"$HAPPY_TRACK_ID\",\"positionMs\":31000,\"playMs\":3600000,\"jti\":\"$STREAM_JTI\"}")"
  assert_status "heartbeat 1h claim clamped" "200" "$code"
  assert_contains "clamped accumulation counts" '"countedAsPlay":true' "$(cat "$BODY")"
  hour_ms="$(psql_q "SELECT play_ms FROM streaming_logs WHERE track_id='$HAPPY_TRACK_ID'::uuid ORDER BY played_at DESC LIMIT 1;" | tr -d ' \r\n')"
  if [ "$hour_ms" -le 25000 ] 2>/dev/null; then pass "1h claim stored clamped ($hour_ms)"; else fail "1h claim stored unclamped ($hour_ms)"; fi
  # B-06: missing or forged jti is rejected; short play with a grant is kept.
  code="$(api POST "/playback/heartbeat" "$USER_TOKEN" "{\"trackId\":\"$HAPPY_TRACK_ID\",\"positionMs\":5000,\"playMs\":5000}")"
  assert_status "heartbeat missing jti -> 403" "403" "$code"
  code="$(api POST "/playback/heartbeat" "$USER_TOKEN" "{\"trackId\":\"$HAPPY_TRACK_ID\",\"positionMs\":5000,\"playMs\":5000,\"jti\":\"00000000-0000-0000-0000-000000000000\"}")"
  assert_status "heartbeat forged jti -> 403" "403" "$code"
  code="$(api POST "/playback/heartbeat" "$USER_TOKEN" "{\"trackId\":\"$HAPPY_TRACK_ID\",\"positionMs\":5000,\"playMs\":5000,\"jti\":\"$STREAM_JTI\"}")"
  assert_status "heartbeat 5s (short)" "200" "$code"
  assert_contains "short play not counted" '"countedAsPlay":false' "$(cat "$BODY")"
  code="$(api GET "/playback/state/$HAPPY_TRACK_ID" "$USER_TOKEN" "")"
  assert_status "playback get state" "200" "$code"
  plays_logged="$(psql_q "SELECT COUNT(*) FROM streaming_logs WHERE track_id='$HAPPY_TRACK_ID'::uuid AND counted_as_play=TRUE;" | tr -d ' \r\n')"
  if [ "$plays_logged" -ge 1 ] 2>/dev/null; then pass "streaming_logs counted>=1 ($plays_logged)"; else fail "streaming_logs counted=$plays_logged"; fi
fi

# Fallback seeder when ffmpeg is unavailable: insert READY rows directly.
seed_ready_track() {
  local partner_id="$1"; local title="$2"
  local tid
  sid="$(printf '%04x%04x' "$RANDOM" "$RANDOM")"
  slug="$(printf '%s' "$title" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | sed 's/^-//;s/-$//')"
  if [ -z "$slug" ]; then slug="track"; fi
  tid="$(psql_q "INSERT INTO tracks (partner_id,title,short_id,slug,original_object_key,ai_provider,ai_generated,status,play_count) VALUES ('$partner_id'::uuid,'$title','$sid','$slug','staging/$partner_id/e2e-fallback/dummy.wav','SUNO',TRUE,'READY',0) RETURNING id::text;" | tr -d ' \r\n')"
  psql_q "UPDATE tracks SET hls_prefix='hls/$tid' WHERE id='$tid'::uuid;" >/dev/null
  printf '%s' "$tid"
}

section "T08b download API: pass gate + quota + tagged master (P2-1 #22)"
# HAPPY_TRACK_ID resolves in both paths (ffmpeg upload or fallback seed).
if [ -z "${HAPPY_TRACK_ID:-}" ]; then
  HAPPY_TRACK_ID="$(seed_ready_track "$PA_PARTNER_ID" "E2E Happy")"
fi
# No pass: 403 (authz runs before any fetch).
code="$(api GET "/tracks/$HAPPY_TRACK_ID/download" "$USER_TOKEN" "")"
assert_status "download without pass -> 403" "403" "$code"
assert_contains "download requires pass code" "ERR_DOWNLOAD_REQUIRES_PASS" "$(cat "$BODY")"
E2E_PLAN_ID="$(psql_q "SELECT id::text FROM billing_plans WHERE code='LISTENER_PLUS_MONTHLY';" | tr -d ' \r\n')"
psql_q "INSERT INTO billing_subscriptions (user_id,plan_id,status,current_period_start,current_period_end) VALUES ('$USER_ID'::uuid,'$E2E_PLAN_ID'::uuid,'ACTIVE',NOW(),NOW()+interval '30 days') ON CONFLICT (user_id) WHERE status='ACTIVE' DO UPDATE SET status='ACTIVE', current_period_end=NOW()+interval '30 days';" >/dev/null
# Quota: 50 seeded rows exhaust the daily allowance.
psql_q "INSERT INTO download_logs (user_id,track_id,bytes) SELECT '$USER_ID'::uuid,'$HAPPY_TRACK_ID'::uuid,100 FROM generate_series(1,50);" >/dev/null
code="$(api GET "/tracks/$HAPPY_TRACK_ID/download" "$USER_TOKEN" "")"
assert_status "download over quota -> 429" "429" "$code"
assert_contains "download quota code" "ERR_DOWNLOAD_QUOTA" "$(cat "$BODY")"
psql_q "DELETE FROM download_logs WHERE user_id='$USER_ID'::uuid;" >/dev/null
# Empty lists serialize as [] (never null) — menu crash guard.
code="$(api GET "/users/blocks" "$USER_TOKEN" "")"
assert_status "blocks empty -> 200" "200" "$code"
assert_contains "blocks empty array" '"data":[]' "$(cat "$BODY")"
code="$(api GET "/tracks?q=zz-no-such-track-zz&limit=5" "" "")"
assert_status "empty search -> 200" "200" "$code"
assert_contains "search items empty array" '"items":[]' "$(cat "$BODY")"
if [ "$HAVE_FFMPEG" -eq 1 ]; then
  code="$(api GET "/tracks/$HAPPY_TRACK_ID/download" "$USER_TOKEN" "")"
  assert_status "download with pass -> 200" "200" "$code"
  if [ "$(head -c 4 "$BODY" 2>/dev/null)" = "RIFF" ]; then pass "download body is WAV"; else fail "download body not WAV"; fi
  if grep -aq "ICMT" "$BODY" 2>/dev/null && grep -aq "AI-generated music" "$BODY" 2>/dev/null; then pass "download carries AI disclosure chunk"; else fail "download missing AI disclosure"; fi
  dl_logged="$(psql_q "SELECT COUNT(*) FROM download_logs WHERE user_id='$USER_ID'::uuid AND track_id='$HAPPY_TRACK_ID'::uuid;" | tr -d ' \r\n')"
  assert_eq "download logged" "1" "$dl_logged"
else
  pass "download body asserts skipped (no ffmpeg master object)"
fi
psql_q "DELETE FROM billing_subscriptions WHERE user_id='$USER_ID'::uuid;" >/dev/null
psql_q "DELETE FROM download_logs WHERE user_id='$USER_ID'::uuid;" >/dev/null

section "T09 dispute TAKEDOWN_TEMP + skip + counter + restore/permanent"
# Resolve track ids for both ffmpeg and fallback paths.
if [ "$HAVE_FFMPEG" -eq 1 ] && [ -n "${HAPPY_TRACK_ID:-}" ]; then
  DISPUTE_TRACK_A="$HAPPY_TRACK_ID"
  code="$(api POST "/playlists" "$USER_TOKEN" '{"title":"E2E Dispute Mix","isPublic":false}')"
  assert_status "T09 dispute playlist create" "201" "$code"
  PLAYLIST_ID="$(jget "data.id")"
else
  DISPUTE_TRACK_A="$(seed_ready_track "$PA_PARTNER_ID" "E2E Dispute A")"
  HAPPY_TRACK_ID="$DISPUTE_TRACK_A"
  PLAYLIST_ID="$(psql_q "INSERT INTO playlists (owner_user_id,title,short_id,slug,is_public) VALUES ('$USER_ID'::uuid,'E2E Mix',substr(md5(random()::text),1,8),'e2e-mix',FALSE) RETURNING id::text;" | tr -d ' \r\n')"
  psql_q "INSERT INTO playlist_tracks (playlist_id,track_id,position) VALUES ('$PLAYLIST_ID'::uuid,'$DISPUTE_TRACK_A'::uuid,0) ON CONFLICT DO NOTHING;" >/dev/null
  pass "fallback seeded dispute track A $DISPUTE_TRACK_A"
fi
if [ "$HAVE_FFMPEG" -eq 1 ]; then
  PB_FIX="$FIX_DIR/pb.wav"
  make_fixture "$PB_FIX" "" 4
  PB_SHA="$(file_sha256 "$PB_FIX")"
  code="$(precheck_and_upload "$PB_TOKEN" "SUNO" "$PB_SHA" "pb.wav" "$GEN_OK" "$PB_SUB_ID" "true" "$PB_FIX")"
  assert_status "partnerB pre-check pass" "200" "$code"
  PB_KEY="$(cat "$TMP_DIR/precheck.key" 2>/dev/null || echo "")"
  code="$(finalize_track "$PB_TOKEN" "$PB_KEY" "E2E PartnerB Track" "SUNO" "$PB_SUB_ID" "$PB_SHA" "$GEN_OK")"
  assert_status "partnerB finalize" "201" "$code"
  DISPUTE_TRACK_B="$(jget "data.trackId")"
  if wait_psql_eq "SELECT status FROM tracks WHERE id='$DISPUTE_TRACK_B'::uuid;" "LICENSE_GATE_PENDING" 240; then
    pass "partnerB track LICENSE_GATE_PENDING $DISPUTE_TRACK_B"
  else fail "partnerB LICENSE_GATE_PENDING timeout"; fi
  code="$(api POST "/admin/review" "$ADMIN_TOKEN" "{\"trackId\":\"$DISPUTE_TRACK_B\",\"approve\":true}")"
  assert_status "admin approve partnerB track" "200" "$code"
else
  DISPUTE_TRACK_B="$(seed_ready_track "$PB_PARTNER_ID" "E2E Dispute B")"
  pass "fallback seeded dispute track B $DISPUTE_TRACK_B"
fi

# --- A: report -> TAKEDOWN_TEMP -> skip -> counter -> restore (dismiss) ---
code="$(api POST "/disputes/report" "$USER_TOKEN" "{\"trackId\":\"$DISPUTE_TRACK_A\",\"reason\":\"AI_POLICY_VIOLATION\",\"description\":\"e2e report A\"}")"
assert_status "report dispute A" "201" "$code"
DISPUTE_A_ID="$(jget "data.id")"
assert_contains "dispute A OPEN" "OPEN" "$(cat "$BODY")"
code="$(api POST "/admin/curation/takedown" "$ADMIN_TOKEN" "{\"trackId\":\"$DISPUTE_TRACK_A\",\"reason\":\"e2e temp takedown\"}")"
assert_status "admin takedown TEMP (A)" "200" "$code"
assert_contains "track A TAKEN_DOWN" "TAKEN_DOWN" "$(cat "$BODY")"
# skip: stream + heartbeat + playlist-add blocked, public list excludes.
code="$(api GET "/tracks/$DISPUTE_TRACK_A/stream" "$USER_TOKEN" "")"
assert_status "taken-down stream -> 403" "403" "$code"
assert_contains "stream blocked code" "ERR_NOT_STREAMABLE" "$(cat "$BODY")"
code="$(api POST "/playback/heartbeat" "$USER_TOKEN" "{\"trackId\":\"$DISPUTE_TRACK_A\",\"positionMs\":31000,\"playMs\":35000}")"
assert_status "taken-down heartbeat -> 403" "403" "$code"
code="$(api POST "/playlists/$PLAYLIST_ID/tracks" "$USER_TOKEN" "{\"trackId\":\"$DISPUTE_TRACK_A\"}")"
if [ "$code" = "403" ] || [ "$code" = "400" ]; then pass "taken-down playlist-add blocked ($code)"; else fail "playlist-add taken-down want 403/400 got $code"; fi
code="$(api GET "/tracks?limit=100" "" "")"
if [[ "$(cat "$BODY")" == *"$DISPUTE_TRACK_A"* ]]; then fail "taken-down still in public list"; else pass "taken-down excluded from public list"; fi
# counter by owner.
code="$(api POST "/disputes/$DISPUTE_A_ID/counter" "$PA_TOKEN" '{"note":"e2e counter: commercial Pro license attached"}')"
assert_status "partner counter A" "200" "$code"
assert_contains "counter -> UNDER_REVIEW" "UNDER_REVIEW" "$(cat "$BODY")"
desc_a="$(psql_q "SELECT description FROM copyright_disputes WHERE id='$DISPUTE_A_ID'::uuid;")"
assert_contains "counter note persisted" "[COUNTER]" "$desc_a"
# restore: dismiss, but the purged takedown stays dead (P1: approving a
# TAKEN_DOWN track to READY would publish bytes that no longer exist).
code="$(api POST "/admin/disputes/$DISPUTE_A_ID/resolve" "$ADMIN_TOKEN" '{"uphold":false}')"
assert_status "resolve dismiss A" "200" "$code"
assert_contains "dismiss status" "DISMISSED" "$(cat "$BODY")"
# D1: §103 timeline stamps are recorded (request/notice/resume-request/resume).
timeline="$(psql_q "SELECT COALESCE(takedown_requested_at::text,'NULL')||'|'||COALESCE(partner_notified_at::text,'NULL')||'|'||COALESCE(resume_requested_at::text,'NULL')||'|'||COALESCE(resumed_at::text,'NULL') FROM copyright_disputes WHERE id='$DISPUTE_A_ID'::uuid;" | tr -d ' \r\n')"
if [[ "$timeline" == *"NULL"* ]]; then fail "dispute A §103 timeline incomplete: $timeline"; else pass "dispute A §103 timeline stamped"; fi
code="$(api POST "/admin/review" "$ADMIN_TOKEN" "{\"trackId\":\"$DISPUTE_TRACK_A\",\"approve\":true}")"
assert_status "approve purged takedown stays 400" "400" "$code"
code="$(api GET "/tracks/$DISPUTE_TRACK_A/stream" "$USER_TOKEN" "")"
assert_status "purged track stream stays 403" "403" "$code"
# Downstream sections need a streamable track: track A is correctly dead,
# so re-point the happy-path id at a fresh READY track.
HAPPY_TRACK_ID="$(seed_ready_track "$PA_PARTNER_ID" "E2E Happy 2")"
if [ -z "$HAPPY_TRACK_ID" ]; then fail "happy track reseed empty"; else pass "happy track reseeded $HAPPY_TRACK_ID"; fi

# --- B: report -> permanent (uphold) ---
if [ "$HAVE_FFMPEG" -eq 1 ]; then
  code="$(api GET "/tracks/$DISPUTE_TRACK_B/stream" "$USER_TOKEN" "")"
  assert_status "track B stream grant pre-takedown" "200" "$code"
  B_STREAM_URL="$(jget "data.url")"
  pre_code="$(curl -s -o "$TMP_DIR/b-pre.m3u8" -w "%{http_code}" --max-time 20 "$(retarget_hls "$B_STREAM_URL")" 2>/dev/null || echo "000")"
  if [ "$pre_code" = "200" ] && grep -q "#EXTM3U" "$TMP_DIR/b-pre.m3u8" 2>/dev/null; then
    pass "track B HLS bytes exist pre-takedown"
  else
    fail "track B HLS missing pre-takedown (http=$pre_code)"
  fi
fi
code="$(api POST "/disputes/report" "$USER_TOKEN" "{\"trackId\":\"$DISPUTE_TRACK_B\",\"reason\":\"VOICE_CLONE\",\"description\":\"e2e report B permanent\"}")"
assert_status "report dispute B" "201" "$code"
DISPUTE_B_ID="$(jget "data.id")"
code="$(api POST "/admin/disputes/$DISPUTE_B_ID/resolve" "$ADMIN_TOKEN" '{"uphold":true}')"
assert_status "resolve uphold B (permanent)" "200" "$code"
assert_contains "upheld status" "UPHELD_TAKEDOWN" "$(cat "$BODY")"
b_status="$(psql_q "SELECT status FROM tracks WHERE id='$DISPUTE_TRACK_B'::uuid;" | tr -d ' \r\n')"
assert_eq "track B permanent TAKEN_DOWN" "TAKEN_DOWN" "$b_status"
code="$(api GET "/tracks/$DISPUTE_TRACK_B/stream" "$USER_TOKEN" "")"
assert_status "permanent stream still 403" "403" "$code"
if [ "$HAVE_FFMPEG" -eq 1 ] && [ -n "${B_STREAM_URL:-}" ]; then
  post_code="$(curl -s -o "$TMP_DIR/b-post.m3u8" -w "%{http_code}" --max-time 20 "$(retarget_hls "$B_STREAM_URL")" 2>/dev/null || echo "000")"
  if [ "$post_code" = "200" ] && grep -q "#EXTM3U" "$TMP_DIR/b-post.m3u8" 2>/dev/null; then
    fail "takedown left HLS bytes reachable"
  else
    pass "takedown purged HLS bytes (http=$post_code)"
  fi
else
  skip "takedown HLS purge check (no ffmpeg fixtures)"
fi
code="$(api GET "/admin/audit-events?action=DISPUTE_RESOLVE" "$ADMIN_TOKEN" "")"
assert_status "audit-events list" "200" "$code"
assert_contains "audit has DISPUTE_RESOLVE for B" "$DISPUTE_B_ID" "$(cat "$BODY")"
strike1="$(psql_q "SELECT COUNT(*) FROM user_blocks WHERE user_id='$PB_USER_ID'::uuid;" | tr -d ' \r\n')"
assert_eq "partnerB strikes after 1 uphold" "1" "$strike1"

section "T10 strike_count 3 suspension"
# PartnerB already has 1 upheld strike; add 2 more on the same track (Report allows any track state).
for i in 2 3; do
  code="$(api POST "/disputes/report" "$USER_TOKEN" "{\"trackId\":\"$DISPUTE_TRACK_B\",\"reason\":\"UNAUTHORIZED_SAMPLE\",\"description\":\"e2e strike $i\"}")"
  assert_status "report strike $i" "201" "$code"
  did="$(jget "data.id")"
  code="$(api POST "/admin/disputes/$did/resolve" "$ADMIN_TOKEN" '{"uphold":true}')"
  assert_status "resolve uphold strike $i" "200" "$code"
done
strikes="$(psql_q "SELECT COUNT(*) FROM user_blocks WHERE user_id='$PB_USER_ID'::uuid;" | tr -d ' \r\n')"
assert_eq "partnerB strike_count=3" "3" "$strikes"
max_strike="$(psql_q "SELECT MAX(strike_number) FROM user_blocks WHERE user_id='$PB_USER_ID'::uuid;" | tr -d ' \r\n')"
assert_eq "max strike_number=3" "3" "$max_strike"
exp3="$(psql_q "SELECT COALESCE((SELECT expires_at::text FROM user_blocks WHERE user_id='$PB_USER_ID'::uuid AND strike_number=3 ORDER BY created_at DESC LIMIT 1),'NULL');" | tr -d '\r\n')"
if [ "$exp3" = "NULL" ] || [ -z "$exp3" ]; then pass "strike 3 permanent (expires_at NULL)"; else fail "strike 3 expires_at should be NULL, got $exp3"; fi
pb_status="$(psql_q "SELECT status FROM partner_profiles WHERE id='$PB_PARTNER_ID'::uuid;" | tr -d ' \r\n')"
assert_eq "partnerB SUSPENDED after 3 strikes" "SUSPENDED" "$pb_status"
code="$(api GET "/disputes/blocks" "$PB_TOKEN" "")"
assert_status "partnerB my blocks" "200" "$code"
assert_contains "blocks list has strike 3" '"strikeNumber":3' "$(cat "$BODY")"

section "T11 settlement FORFEITED_VIOLATION + 3.3% check"
PERIOD_DATES="$(python3 -c "
import datetime
today=datetime.datetime.now(datetime.timezone.utc).date()
start=today.replace(day=1)
# next month first day
if start.month==12: end=start.replace(year=start.year+1,month=1,day=1)
else: end=start.replace(month=start.month+1,day=1)
print(start.isoformat()+' '+end.isoformat())
")"
PERIOD_START="$(printf '%s' "$PERIOD_DATES" | cut -d' ' -f1)"
PERIOD_END="$(printf '%s' "$PERIOD_DATES" | cut -d' ' -f2)"
info "settlement period $PERIOD_START .. $PERIOD_END"
# 70:30 canon (방향결정서 §5-1): the per-play rate is abolished.
code="$(api POST "/admin/settlements/calculate" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$PERIOD_START\",\"periodEnd\":\"$PERIOD_END\",\"ratePerPlayKrw\":100}")"
assert_status "legacy ratePerPlayKrw rejected" "400" "$code"
assert_contains "legacy rate abolished message" "abolished" "$(cat "$BODY")"
# General streaming plays alone create no money: 10 counted plays each, zero revenue inputs.
psql_q "DELETE FROM streaming_logs WHERE partner_id IN ('$PA_PARTNER_ID'::uuid,'$PB_PARTNER_ID'::uuid) AND played_at >= '$PERIOD_START'::date AND played_at < '$PERIOD_END'::date;" >/dev/null
psql_q "INSERT INTO streaming_logs (user_id,track_id,partner_id,played_at,play_ms,counted_as_play) SELECT '$USER_ID'::uuid,'$DISPUTE_TRACK_A'::uuid,'$PA_PARTNER_ID'::uuid,NOW(),35000,TRUE FROM generate_series(1,10);" >/dev/null
psql_q "INSERT INTO streaming_logs (user_id,track_id,partner_id,played_at,play_ms,counted_as_play) SELECT '$USER_ID'::uuid,'$DISPUTE_TRACK_B'::uuid,'$PB_PARTNER_ID'::uuid,NOW(),35000,TRUE FROM generate_series(1,10);" >/dev/null
pa_plays="$(psql_q "SELECT COUNT(*) FROM streaming_logs WHERE partner_id='$PA_PARTNER_ID'::uuid AND counted_as_play=TRUE AND played_at >= '$PERIOD_START'::date AND played_at < '$PERIOD_END'::date;" | tr -d ' \r\n')"
assert_eq "partnerA counted plays=10" "10" "$pa_plays"
code="$(api POST "/admin/settlements/calculate" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$PERIOD_START\",\"periodEnd\":\"$PERIOD_END\",\"storePoolKrw\":0,\"directKrw\":0}")"
assert_status "calculate settlement A zero revenue" "200" "$code"
assert_eq "plays alone pay zero gross" "0" "$(jget "data.grossAmountKrw")"
assert_eq "plays alone pay zero net" "0" "$(jget "data.netAmountKrw")"
assert_eq "zero revenue PENDING" "PENDING" "$(jget "data.status")"
# Store pool fixtures: one APPROVED business + ACTIVE device; PA 90s, PB 30s (all 30s+ counted).
E2E_BIZ="e2e00000-0000-4000-8000-000000000001"
E2E_DEV="e2e00000-0000-4000-8000-000000000002"
psql_q "DELETE FROM store_play_logs WHERE played_at >= '$PERIOD_START'::date AND played_at < '$PERIOD_END'::date;" >/dev/null
psql_q "DELETE FROM store_devices WHERE id='$E2E_DEV'::uuid;" >/dev/null
psql_q "DELETE FROM store_businesses WHERE id='$E2E_BIZ'::uuid;" >/dev/null
psql_q "INSERT INTO store_businesses (id,partner_id,owner_user_id,business_number,store_name,status) VALUES ('$E2E_BIZ'::uuid,'$PA_PARTNER_ID'::uuid,'$PA_USER_ID'::uuid,'E2E-SETTLE-001','E2E Settle Store','APPROVED');" >/dev/null
psql_q "INSERT INTO store_devices (id,business_id,device_name,status) VALUES ('$E2E_DEV'::uuid,'$E2E_BIZ'::uuid,'E2E Player','ACTIVE');" >/dev/null
psql_q "INSERT INTO store_play_logs (device_id,track_id,played_at,duration_played_secs,counted_as_play) SELECT '$E2E_DEV'::uuid,'$DISPUTE_TRACK_A'::uuid,NOW(),30,TRUE FROM generate_series(1,3);" >/dev/null
psql_q "INSERT INTO store_play_logs (device_id,track_id,played_at,duration_played_secs,counted_as_play) VALUES ('$E2E_DEV'::uuid,'$DISPUTE_TRACK_B'::uuid,NOW(),30,TRUE);" >/dev/null
# Clean partnerA: pool 100000 split 90/120 = 75000 + direct 10000 = 85000; gross 70% = 59500, with 3.3% = 1963, net 57537.
code="$(api POST "/admin/settlements/calculate" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$PERIOD_START\",\"periodEnd\":\"$PERIOD_END\",\"storePoolKrw\":100000,\"directKrw\":10000}")"
assert_status "calculate settlement A" "200" "$code"
assert_eq "settlement A gross 70%" "59500" "$(jget "data.grossAmountKrw")"
assert_eq "settlement A withholding 3.3%" "1963" "$(jget "data.withholdingKrw")"
assert_eq "settlement A net" "57537" "$(jget "data.netAmountKrw")"
assert_eq "settlement A PENDING" "PENDING" "$(jget "data.status")"
assert_eq "settlement A store secs" "90" "$(jget "data.storePlaySecs")"
assert_eq "settlement A total store secs" "120" "$(jget "data.totalStorePlaySecs")"
assert_eq "settlement A pool recorded" "100000" "$(jget "data.storePoolKrw")"
assert_eq "settlement A direct recorded" "10000" "$(jget "data.directKrw")"
# B9: occasional-income withholding 8.8% (recalculated while still PENDING).
code="$(api POST "/admin/settlements/calculate" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$PERIOD_START\",\"periodEnd\":\"$PERIOD_END\",\"storePoolKrw\":100000,\"directKrw\":10000,\"incomeType\":\"OTHER_88\"}")"
assert_status "calculate settlement A OTHER_88" "200" "$code"
assert_eq "settlement A withholding 8.8%" "5236" "$(jget "data.withholdingKrw")"
assert_eq "settlement A incomeType" "OTHER_88" "$(jget "data.incomeType")"
code="$(api POST "/admin/settlements/approve" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$PERIOD_START\",\"periodEnd\":\"$PERIOD_END\"}")"
assert_status "approve settlement A" "200" "$code"
assert_contains "settlement A APPROVED" "APPROVED" "$(cat "$BODY")"
# P0: a decided payout is never rewritten — recalculating APPROVED fails.
code="$(api POST "/admin/settlements/calculate" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$PERIOD_START\",\"periodEnd\":\"$PERIOD_END\",\"storePoolKrw\":100000,\"directKrw\":10000}")"
assert_status "recalculate APPROVED fails 400" "400" "$code"
# Violated partnerB (SUSPENDED + upheld): share 25000, gross 17500, FORFEITED + FORFEITED_VIOLATION + net 0.
code="$(api POST "/admin/settlements/calculate" "$ADMIN_TOKEN" "{\"partnerId\":\"$PB_PARTNER_ID\",\"periodStart\":\"$PERIOD_START\",\"periodEnd\":\"$PERIOD_END\",\"storePoolKrw\":100000,\"directKrw\":0}")"
assert_status "calculate settlement B" "200" "$code"
assert_eq "settlement B gross 70%" "17500" "$(jget "data.grossAmountKrw")"
assert_eq "settlement B withholding 3.3%" "577" "$(jget "data.withholdingKrw")"
assert_eq "settlement B net zero" "0" "$(jget "data.netAmountKrw")"
assert_eq "settlement B FORFEITED" "FORFEITED" "$(jget "data.status")"
assert_eq "settlement B reason" "FORFEITED_VIOLATION" "$(jget "data.forfeitureReason")"
code="$(api POST "/admin/settlements/approve" "$ADMIN_TOKEN" "{\"partnerId\":\"$PB_PARTNER_ID\",\"periodStart\":\"$PERIOD_START\",\"periodEnd\":\"$PERIOD_END\"}")"
assert_status "approve FORFEITED fails 400" "400" "$code"
code="$(api GET "/admin/settlements/$PA_PARTNER_ID" "$ADMIN_TOKEN" "")"
assert_status "list settlements A" "200" "$code"
# P2-2 (#12): hold needs PENDING; use a fresh period (the main row is APPROVED).
HOLD_START="2026-09-01"
HOLD_END="2026-10-01"
code="$(api POST "/admin/settlements/calculate" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$HOLD_START\",\"periodEnd\":\"$HOLD_END\",\"storePoolKrw\":100000,\"directKrw\":10000}")"
assert_status "calculate hold-fixture settlement" "200" "$code"
code="$(api POST "/admin/settlements/hold" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$HOLD_START\",\"periodEnd\":\"$HOLD_END\",\"reason\":\"E2E fraud hold\"}")"
assert_status "hold settlement A" "200" "$code"
assert_eq "settlement A HELD" "HELD" "$(jget "data.status")"
assert_eq "settlement A hold reason" "E2E fraud hold" "$(jget "data.holdReason")"
code="$(api POST "/admin/settlements/approve" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$HOLD_START\",\"periodEnd\":\"$HOLD_END\"}")"
assert_status "approve HELD fails 400" "400" "$code"
code="$(api POST "/admin/settlements/hold" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$HOLD_START\",\"periodEnd\":\"$HOLD_END\",\"reason\":\"E2E fraud hold again\"}")"
assert_status "double hold fails 400" "400" "$code"
code="$(api POST "/admin/settlements/release" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$HOLD_START\",\"periodEnd\":\"$HOLD_END\"}")"
assert_status "release settlement A" "200" "$code"
assert_eq "settlement A back to PENDING" "PENDING" "$(jget "data.status")"
# Settlement account AES-256-GCM: ciphertext at rest, masked preview over API.
E2E_ACCT="98765432109876"
code="$(api PUT "/partner/settlement" "$PA_TOKEN" "{\"bank\":\"E2E Bank\",\"accountNumber\":\"$E2E_ACCT\"}")"
assert_status "settlement account update -> 200" "200" "$code"
stored_acct="$(psql_q "SELECT settlement_account_encrypted FROM partner_profiles WHERE id='$PA_PARTNER_ID'::uuid;" | tr -d ' \r\n')"
if [ "$stored_acct" == "$E2E_ACCT" ] || [ -z "$stored_acct" ]; then fail "settlement account stored in plaintext"; else pass "settlement account ciphertext at rest"; fi
code="$(api GET "/admin/partners/$PA_PARTNER_ID/settlement" "$ADMIN_TOKEN" "")"
assert_status "settlement preview -> 200" "200" "$code"
assert_contains "settlement preview masked" "**********9876" "$(cat "$BODY")"
# Payout execution record: the main row is APPROVED already (idempotent
# re-approve), then mark-paid once.
code="$(api POST "/admin/settlements/approve" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$PERIOD_START\",\"periodEnd\":\"$PERIOD_END\"}")"
assert_status "re-approve settlement A" "200" "$code"
code="$(api POST "/admin/settlements/mark-paid" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$PERIOD_START\",\"periodEnd\":\"$PERIOD_END\",\"reference\":\"E2E-SLIP-001\"}")"
assert_status "mark-paid settlement A" "200" "$code"
assert_contains "settlement A PAID" '"status":"PAID"' "$(cat "$BODY")"
assert_contains "settlement A payout ref" "E2E-SLIP-001" "$(cat "$BODY")"
assert_contains "settlement A paidAt" '"paidAt"' "$(cat "$BODY")"
code="$(api POST "/admin/settlements/mark-paid" "$ADMIN_TOKEN" "{\"partnerId\":\"$PA_PARTNER_ID\",\"periodStart\":\"$PERIOD_START\",\"periodEnd\":\"$PERIOD_END\",\"reference\":\"E2E-SLIP-002\"}")"
assert_status "double mark-paid -> 400" "400" "$code"
code="$(api POST "/admin/settlements/mark-paid" "$ADMIN_TOKEN" "{\"partnerId\":\"$PB_PARTNER_ID\",\"periodStart\":\"$PERIOD_START\",\"periodEnd\":\"$PERIOD_END\",\"reference\":\"E2E-SLIP-003\"}")"
assert_status "mark-paid FORFEITED -> 400" "400" "$code"

section "T11b track certificate issue + public verify (P2-6 #24)"
CERT_TRACK="$(seed_ready_track "$PA_PARTNER_ID" "E2E Cert Track")"
code="$(api POST "/admin/tracks/$CERT_TRACK/certificate" "$ADMIN_TOKEN" "")"
assert_status "issue certificate -> 201" "201" "$code"
CERT_NUM="$(jget "data.certNumber")"
if [[ "$CERT_NUM" == AVB-* ]]; then pass "cert number format $CERT_NUM"; else fail "cert number format $CERT_NUM"; fi
code="$(api POST "/admin/tracks/$CERT_TRACK/certificate" "$ADMIN_TOKEN" "")"
assert_status "re-issue idempotent -> 201" "201" "$code"
assert_eq "re-issue same number" "$CERT_NUM" "$(jget "data.certNumber")"
code="$(api GET "/certificates/$CERT_NUM" "" "")"
assert_status "public verify by number -> 200" "200" "$code"
assert_eq "verify title" "E2E Cert Track" "$(jget "data.title")"
code="$(api GET "/tracks/$CERT_TRACK/certificate" "" "")"
assert_status "public verify by track -> 200" "200" "$code"
assert_eq "verify same number" "$CERT_NUM" "$(jget "data.certificate.certNumber")"
code="$(api GET "/certificates/AVB-AAAAAAAAAA" "" "")"
assert_status "unknown number -> 200 (R5 H-11 null)" "200" "$code"
assert_contains "unknown null body" '"data":null' "$(cat "$BODY")"
code="$(api GET "/certificates/not-a-number" "" "")"
assert_status "malformed number -> 200 (R5 H-11 null)" "200" "$code"
assert_contains "malformed null body" '"data":null' "$(cat "$BODY")"

section "T12 batch2: reset, oauth, billing, overview"
# Migration proof: batch2 tables exist.
for t in password_reset_tokens oauth_accounts billing_plans billing_orders billing_subscriptions billing_webhook_events; do
  present="$(psql_q "SELECT to_regclass('public.$t') IS NOT NULL;" | tr -d ' \r\n')"
  assert_eq "batch2 table $t present" "t" "$present"
done
# Password reset: unknown email still 202s and stores nothing (no enumeration).
code="$(api POST "/auth/password-reset/request" "" '{"email":"nobody-e2e@example.com"}')"
assert_status "reset request unknown -> 202" "202" "$code"
ghost_rows="$(psql_q "SELECT COUNT(*) FROM password_reset_tokens WHERE user_id NOT IN (SELECT id FROM users);" | tr -d ' \r\n')"
assert_eq "reset request unknown stores nothing" "0" "$ghost_rows"
# Password reset: known email 202s and stores a hashed token row.
code="$(api POST "/auth/password-reset/request" "" "{\"email\":\"$USER_EMAIL\"}")"
assert_status "reset request known -> 202" "202" "$code"
reset_rows="$(psql_q "SELECT COUNT(*) FROM password_reset_tokens WHERE user_id='$USER_ID'::uuid AND used_at IS NULL;" | tr -d ' \r\n')"
if [ "$reset_rows" -ge 1 ] 2>/dev/null; then pass "reset token row stored"; else fail "reset token row missing"; fi
# Password reset: garbage token 401s, short password 400s.
code="$(api POST "/auth/password-reset/confirm" "" '{"token":"e2e-garbage-token","newPassword":"E2eNewPass1!"}')"
assert_status "reset confirm garbage -> 401" "401" "$code"
code="$(api POST "/auth/password-reset/confirm" "" '{"token":"e2e-garbage-token","newPassword":"short"}')"
assert_status "reset confirm short pw -> 400" "400" "$code"
# Password reset: full cycle with a known token (simulates the emailed link).
E2E_RAW="e2e-reset-$STAMP"
E2E_HASH="$(python3 -c "import hashlib;print(hashlib.sha256('$E2E_RAW'.encode()).hexdigest())")"
psql_q "DELETE FROM password_reset_tokens WHERE user_id='$USER_ID'::uuid;" >/dev/null
psql_q "INSERT INTO password_reset_tokens (user_id, token_hash, expires_at) VALUES ('$USER_ID'::uuid, '$E2E_HASH', NOW() + interval '30 minutes');" >/dev/null
E2E_NEW_PW="E2eRotated1!"
code="$(api POST "/auth/password-reset/confirm" "" "{\"token\":\"$E2E_RAW\",\"newPassword\":\"$E2E_NEW_PW\"}")"
assert_status "reset confirm known -> 200" "200" "$code"
assert_contains "reset flag" '"reset":true' "$(cat "$BODY")"
code="$(api POST "/auth/login" "" "{\"email\":\"$USER_EMAIL\",\"password\":\"$E2E_NEW_PW\"}")"
assert_status "login with rotated password" "200" "$code"
# Password reset bumps token_version: the pre-reset USER_TOKEN is stale (401).
USER_TOKEN="$(jget "data.tokens.accessToken")"
code="$(api POST "/auth/login" "" "{\"email\":\"$USER_EMAIL\",\"password\":\"$PW\"}")"
assert_status "old password rejected" "401" "$code"
code="$(api POST "/auth/password-reset/confirm" "" "{\"token\":\"$E2E_RAW\",\"newPassword\":\"E2eAgain12!\"}")"
assert_status "reset token single-use replay -> 401" "401" "$code"
# OAuth: provider catalog + start guards (A1: 5 providers, exchange guards).
code="$(api GET "/auth/oauth/providers" "" "")"
assert_status "oauth providers -> 200" "200" "$code"
assert_contains "providers list google" '"provider":"GOOGLE"' "$(cat "$BODY")"
assert_contains "providers list kakao" '"provider":"KAKAO"' "$(cat "$BODY")"
assert_contains "providers list apple" '"provider":"APPLE"' "$(cat "$BODY")"
assert_contains "providers list naver" '"provider":"NAVER"' "$(cat "$BODY")"
assert_contains "providers list line" '"provider":"LINE"' "$(cat "$BODY")"
code="$(api GET "/auth/oauth/providers?locale=ko" "" "")"
assert_status "oauth providers locale -> 200" "200" "$code"
assert_contains "providers ko order" '"provider":"KAKAO"' "$(cat "$BODY")"
code="$(api GET "/auth/oauth/wechat/start" "" "")"
assert_status "oauth unknown provider -> 400" "400" "$code"
code="$(curl -s -o /dev/null -w "%{http_code}" --max-time 20 "$API/auth/oauth/google/start")"
if [ "$code" = "302" ]; then
  loc="$(curl -s -o /dev/null -w "%{redirect_url}" --max-time 20 "$API/auth/oauth/google/start")"
  case "$loc" in
    https://accounts.google.com/*) pass "oauth google start redirects to Google" ;;
    *) fail "oauth google redirect target: $loc" ;;
  esac
elif [ "$code" = "400" ]; then
  pass "oauth google start 400 without keys (fail-closed)"
else
  fail "oauth google start want 302/400 got $code"
fi
# A1: callback failures redirect with an error code and never leak tokens.
loc="$(curl -s -o /dev/null -w "%{redirect_url}" --max-time 20 "$API/auth/oauth/google/callback?code=x&state=y")"
case "$loc" in
  *oauthError=*) pass "oauth callback bogus -> oauthError redirect" ;;
  *) fail "oauth callback redirect: $loc" ;;
esac
case "$loc" in
  *accessToken=*|*refreshToken=*) fail "oauth callback leaks tokens: $loc" ;;
  *) pass "oauth callback redirect carries no tokens" ;;
esac
code="$(api POST "/auth/oauth/exchange" "" '{"code":"bogus"}')"
assert_status "oauth exchange bogus -> 401" "401" "$code"
code="$(api POST "/auth/oauth/complete-email" "" '{"token":"bogus","email":"a@example.com"}')"
assert_status "oauth complete-email bogus -> 401" "401" "$code"
code="$(api POST "/auth/oauth/complete-email" "" '{"token":"bogus","email":"not-an-email"}')"
assert_status "oauth complete-email bad email -> 400" "400" "$code"
code="$(api POST "/auth/oauth/link-token" "" "")"
assert_status "oauth link-token anonymous -> 401" "401" "$code"
code="$(api POST "/auth/oauth/link-token" "$USER_TOKEN" "")"
assert_status "oauth link-token authed -> 200" "200" "$code"
assert_contains "link-token shape" '"linkToken"' "$(cat "$BODY")"
code="$(api GET "/auth/oauth/connections" "$USER_TOKEN" "")"
assert_status "oauth connections -> 200" "200" "$code"
assert_contains "connections empty list" '"data":[]' "$(cat "$BODY")"
code="$(api DELETE "/auth/oauth/connections/GOOGLE" "$USER_TOKEN" "")"
assert_status "oauth unlink absent -> 404" "404" "$code"
chk="$(psql_q "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname='oauth_accounts_provider_check';" | tr -d ' \r\n')"
assert_contains "oauth check covers 5 providers" "LINE" "$chk"
# Billing: seeded catalog always lists; orders fail closed without TOSS keys.
code="$(api GET "/billing/plans" "" "")"
assert_status "billing plans -> 200" "200" "$code"
assert_contains "plan catalog seeded" "LISTENER_PLUS_MONTHLY" "$(cat "$BODY")"
code="$(api POST "/billing/orders" "$USER_TOKEN" "{\"planCode\":\"LISTENER_PLUS_MONTHLY\",\"refundConsentAt\":\"$GEN_NOW\"}")"
if [ "$code" = "503" ]; then
  assert_contains "orders fail closed without keys" "ERR_PAYMENT_UNAVAILABLE" "$(cat "$BODY")"
elif [ "$code" = "201" ]; then
  assert_contains "order merchant id" "AVIBE-" "$(cat "$BODY")"
  # RefundTermsVersion bumped by the 2026-11-12 refund-policy work (B-02/B-03).
  assert_contains "order consent version" "2026-11-12-v2" "$(cat "$BODY")"
else
  fail "billing orders want 503/201 got $code"
fi
code="$(api POST "/billing/webhooks/toss" "" "")"
if [ "$code" = "400" ]; then pass "webhook empty body -> 400"; else fail "webhook empty body want 400 got $code"; fi
# Age gate: social-style account (NULL age_confirmed_at) is fenced off commerce.
psql_q "UPDATE users SET age_confirmed_at=NULL WHERE id='$USER_ID'::uuid;" >/dev/null
code="$(api POST "/billing/orders" "$USER_TOKEN" "{\"planCode\":\"LISTENER_PLUS_MONTHLY\",\"refundConsentAt\":\"$GEN_NOW\"}")"
assert_status "orders without age confirm -> 403" "403" "$code"
assert_contains "age gate code" "ERR_AGE_CONFIRM_REQUIRED" "$(cat "$BODY")"
code="$(api GET "/tracks/$HAPPY_TRACK_ID/stream" "$USER_TOKEN" "")"
assert_status "stream without age confirm -> 403" "403" "$code"
code="$(api POST "/auth/age-confirm" "$USER_TOKEN" '{"ageConfirmed":false}')"
assert_status "age-confirm false -> 400" "400" "$code"
code="$(api POST "/auth/age-confirm" "$USER_TOKEN" '{"ageConfirmed":true,"birthYear":1995}')"
assert_status "age-confirm true -> 200" "200" "$code"
code="$(api GET "/tracks/$HAPPY_TRACK_ID/stream" "$USER_TOKEN" "")"
assert_status "stream after age confirm -> 200" "200" "$code"
# Re-consent: a new required version re-gates commerce until consented.
NEW_TERMS_ID="$(psql_q "INSERT INTO legal_terms (code,version,title_ko,body_md,is_required,effective_at) VALUES ('TOS','v9.9-e2e-$STAMP','TOS e2e','e2e bump',TRUE,NOW()) RETURNING id::text;" | tr -d ' \r\n')"
code="$(api GET "/tracks/$HAPPY_TRACK_ID/stream" "$USER_TOKEN" "")"
assert_status "stream gated on new terms -> 403" "403" "$code"
assert_contains "consent gate code" "ERR_CONSENT_REQUIRED" "$(cat "$BODY")"
code="$(api POST "/legal/consents" "$USER_TOKEN" "{\"termsId\":\"$NEW_TERMS_ID\"}")"
assert_status "re-consent new version" "201" "$code"
code="$(api GET "/tracks/$HAPPY_TRACK_ID/stream" "$USER_TOKEN" "")"
assert_status "stream after re-consent -> 200" "200" "$code"
# Withdraw: immediate deactivation + PII purge, email freed for re-use.
WD_EMAIL="e2e-wd-$STAMP@example.com"
code="$(api POST "/auth/register" "" "{\"email\":\"$WD_EMAIL\",\"password\":\"$PW\",\"displayName\":\"e2e-wd\",\"ageConfirmed\":true}")"
assert_status "register withdraw-candidate" "201" "$code"
WD_ID="$(jget "data.id")"
code="$(api POST "/auth/login" "" "{\"email\":\"$WD_EMAIL\",\"password\":\"$PW\"}")"
assert_status "login withdraw-candidate" "200" "$code"
WD_TOKEN="$(jget "data.tokens.accessToken")"
code="$(api POST "/auth/withdraw" "$WD_TOKEN" "")"
assert_status "withdraw -> 200" "200" "$code"
code="$(api POST "/auth/login" "" "{\"email\":\"$WD_EMAIL\",\"password\":\"$PW\"}")"
assert_status "login after withdraw -> 401" "401" "$code"
wd_row="$(psql_q "SELECT is_active::text||'|'||email||'|'||display_name||'|'||COALESCE(birth_year::text,'NULL') FROM users WHERE id='$WD_ID'::uuid;" | tr -d ' \r\n')"
assert_contains "withdraw deactivates" "false|" "$wd_row"
assert_contains "withdraw anonymizes email" "@deleted.avibe.local" "$wd_row"
assert_contains "withdraw purges display name" "탈퇴한사용자" "$(printf '%s' "$wd_row" | tr -d ' ')"
code="$(api POST "/auth/register" "" "{\"email\":\"$WD_EMAIL\",\"password\":\"$PW\",\"displayName\":\"e2e-wd2\",\"ageConfirmed\":true}")"
assert_status "email reusable after withdraw" "201" "$code"
WD2_ID="$(jget "data.id")"
# Withdraw tx completeness: every step of the single transaction landed.
wd_sub="$(psql_q "SELECT COUNT(*) FROM billing_subscriptions WHERE user_id='$WD_ID'::uuid AND status='ACTIVE';" | tr -d ' \r\n')"
assert_eq "withdraw cancels subscription" "0" "$wd_sub"
wd_left="$(psql_q "SELECT (SELECT COUNT(*) FROM password_reset_tokens WHERE user_id='$WD_ID'::uuid AND used_at IS NULL)+(SELECT COUNT(*) FROM email_verifications WHERE user_id='$WD_ID'::uuid AND used_at IS NULL)+(SELECT COUNT(*) FROM oauth_accounts WHERE user_id='$WD_ID'::uuid)+(SELECT COUNT(*) FROM notifications WHERE user_id='$WD_ID'::uuid);" | tr -d ' \r\n')"
assert_eq "withdraw clears reset/verify/oauth/notify" "0" "$wd_left"
wd_ver="$(psql_q "SELECT token_version FROM users WHERE id='$WD_ID'::uuid;" | tr -d ' \r\n')"
if [ "$wd_ver" -ge 1 ] 2>/dev/null; then pass "withdraw bumps token version ($wd_ver)"; else fail "withdraw token_version=$wd_ver"; fi
code="$(api GET "/auth/me" "$WD_TOKEN" "")"
assert_status "withdrawn access rejected" "403" "$code"
auth_cooldown
# B-09: refresh rotates single-use; replaying a consumed token revokes the family.
RF_EMAIL="e2e-rf-$STAMP@example.com"
code="$(api POST "/auth/register" "" "{\"email\":\"$RF_EMAIL\",\"password\":\"$PW\",\"displayName\":\"e2e-rf\",\"ageConfirmed\":true}")"
assert_status "register refresh-candidate" "201" "$code"
code="$(api POST "/auth/login" "" "{\"email\":\"$RF_EMAIL\",\"password\":\"$PW\"}")"
assert_status "login refresh-candidate" "200" "$code"
RF_OLD="$(jget "data.tokens.refreshToken")"
code="$(api POST "/auth/refresh" "" "{\"refreshToken\":\"$RF_OLD\"}")"
assert_status "refresh rotates" "200" "$code"
RF_NEW="$(jget "data.tokens.refreshToken")"
RF_ACCESS="$(jget "data.tokens.accessToken")"
code="$(api GET "/auth/me" "$RF_ACCESS" "")"
assert_status "rotated access works" "200" "$code"
code="$(api POST "/auth/refresh" "" "{\"refreshToken\":\"$RF_OLD\"}")"
assert_status "reused refresh rejected" "401" "$code"
code="$(api GET "/auth/me" "$RF_ACCESS" "")"
assert_status "rotated access revoked after reuse" "401" "$code"
code="$(api POST "/auth/refresh" "" "{\"refreshToken\":\"$RF_NEW\"}")"
assert_status "rotated refresh revoked after reuse" "401" "$code"
code="$(api POST "/auth/login" "" "{\"email\":\"$RF_EMAIL\",\"password\":\"$PW\"}")"
assert_status "fresh login recovers" "200" "$code"
auth_cooldown
# Export: bundle contains profile+playlists, never secrets.
code="$(api GET "/auth/export" "$USER_TOKEN" "")"
assert_status "export my data -> 200" "200" "$code"
assert_contains "export has profile" "$USER_EMAIL" "$(cat "$BODY")"
assert_contains "export has playlists" '"playlists"' "$(cat "$BODY")"
if grep -q "password_hash\|totp_secret\|settlement_account_encrypted" "$BODY" 2>/dev/null; then
  fail "export leaks secrets"
else
  pass "export leaks no secrets"
fi
# Admin user management: search, role cycle, lock/unlock, self-guard.
code="$(api GET "/admin/users?q=$(printf '%s' "$WD_EMAIL" | python3 -c "import sys,urllib.parse;print(urllib.parse.quote(sys.stdin.read()))")" "$ADMIN_TOKEN" "")"
assert_status "admin users search -> 200" "200" "$code"
assert_contains "search finds re-registered user" "$WD2_ID" "$(cat "$BODY")"
code="$(api POST "/admin/users/$USER_ID/role" "$ADMIN_TOKEN" '{"role":"PARTNER"}')"
assert_status "admin set role USER->PARTNER" "200" "$code"
code="$(api POST "/admin/users/$USER_ID/role" "$ADMIN_TOKEN" '{"role":"USER"}')"
assert_status "admin set role back to USER" "200" "$code"
code="$(api POST "/admin/users/$ADMIN_USER_ID/role" "$ADMIN_TOKEN" '{"role":"USER"}')"
assert_status "admin self-demote refused -> 400" "400" "$code"
code="$(api POST "/admin/users/$WD2_ID/active" "$ADMIN_TOKEN" '{"active":false}')"
assert_status "admin lock account" "200" "$code"
code="$(api POST "/auth/login" "" "{\"email\":\"$WD_EMAIL\",\"password\":\"$PW\"}")"
assert_status "locked login rejected" "403" "$code"
code="$(api POST "/admin/users/$WD2_ID/active" "$ADMIN_TOKEN" '{"active":true}')"
assert_status "admin unlock account" "200" "$code"
code="$(api GET "/admin/users/$USER_ID/blocks" "$ADMIN_TOKEN" "")"
assert_status "admin user blocks -> 200" "200" "$code"
code="$(api GET "/admin/users/$USER_ID/blocks" "$USER_TOKEN" "")"
assert_status "user blocks listener -> 403" "403" "$code"
auth_cooldown
code="$(api POST "/auth/login" "" "{\"email\":\"$WD_EMAIL\",\"password\":\"$PW\"}")"
assert_status "unlocked login works" "200" "$code"
code="$(api GET "/admin/audit-events?action=USER_SET_ROLE" "$ADMIN_TOKEN" "")"
assert_contains "audit has console role change" "$USER_ID" "$(cat "$BODY")"
code="$(api GET "/billing/subscriptions/me" "$USER_TOKEN" "")"
assert_status "my subscription -> 200" "200" "$code"
# Admin overview: shape for admins, 403 for listeners.
code="$(api GET "/admin/overview" "$ADMIN_TOKEN" "")"
assert_status "admin overview -> 200" "200" "$code"
for field in '"users"' '"tracks"' '"reviews"' '"disputesOpen"' '"plays"' '"queueDepth"' '"jobsFailed24h"' '"settlementsPending"'; do
  assert_contains "overview has $field" "$field" "$(cat "$BODY")"
done
code="$(api GET "/admin/overview" "$USER_TOKEN" "")"
assert_status "overview listener -> 403" "403" "$code"

section "T13 audit regressions (B-05/B-04/B-08/U-04/B-01)"
# T12's terms bump re-gates every fixture: re-consent partner + admin here
# (USER re-consented in T12).
consent_all_required "$PA_TOKEN" >/dev/null
consent_all_required "$ADMIN_TOKEN" >/dev/null
# B-05: public track responses carry no storage internals.
code="$(api GET "/tracks/$HAPPY_TRACK_ID" "" "")"
assert_status "T13 public track detail -> 200" "200" "$code"
if grep -q "originalObjectKey" "$BODY" 2>/dev/null; then
  fail "T13 public detail leaks originalObjectKey"
else
  pass "T13 public detail has no originalObjectKey"
fi
code="$(api GET "/tracks?limit=50" "" "")"
assert_status "T13 public track list -> 200" "200" "$code"
if grep -q "originalObjectKey" "$BODY" 2>/dev/null; then
  fail "T13 public list leaks originalObjectKey"
else
  pass "T13 public list has no originalObjectKey"
fi
# B-04 edge: a pass-less grant is SQ-only (Worker 403s SQ-on-master; unit-covered).
code="$(api GET "/tracks/$HAPPY_TRACK_ID/stream" "$USER_TOKEN" "")"
assert_status "T13 free stream grant -> 200" "200" "$code"
assert_eq "T13 free grant quality SQ" "SQ" "$(jget "data.quality")"
T13_SQ_URL="$(jget "data.url")"
if [[ "$T13_SQ_URL" == *"stream_0.m3u8"* && "$T13_SQ_URL" != *"master.m3u8"* ]]; then
  pass "T13 SQ grant points at 128k variant only"
else
  fail "T13 SQ grant wrong playlist: $(printf '%s' "$T13_SQ_URL" | head -c 200)"
fi
# B-08: buying while an ACTIVE pass exists -> 409 (503 when billing disabled).
T13_PLAN_ID="$(psql_q "SELECT id::text FROM billing_plans WHERE code='LISTENER_PLUS_MONTHLY';" | tr -d ' \r\n')"
psql_q "INSERT INTO billing_subscriptions (user_id,plan_id,status,current_period_start,current_period_end) VALUES ('$USER_ID'::uuid,'$T13_PLAN_ID'::uuid,'ACTIVE',NOW(),NOW()+interval '30 days') ON CONFLICT (user_id) WHERE status='ACTIVE' DO UPDATE SET status='ACTIVE', current_period_end=NOW()+interval '30 days';" >/dev/null
code="$(api POST "/billing/orders" "$USER_TOKEN" "{\"planCode\":\"LISTENER_PLUS_MONTHLY\",\"refundConsentAt\":\"$GEN_NOW\"}")"
if [ "$code" = "409" ]; then
  assert_contains "T13 repurchase blocked code" "ERR_ACTIVE_PASS_EXISTS" "$(cat "$BODY")"
elif [ "$code" = "503" ]; then
  assert_contains "T13 orders fail closed without keys" "ERR_PAYMENT_UNAVAILABLE" "$(cat "$BODY")"
else
  fail "T13 repurchase want 409/503 got $code"
fi
psql_q "DELETE FROM billing_subscriptions WHERE user_id='$USER_ID'::uuid;" >/dev/null
# U-04: cancel without mode -> 400 (validation precedes lookup).
code="$(api POST "/billing/subscriptions/cancel" "$USER_TOKEN" "{}")"
assert_status "T13 cancel missing mode -> 400" "400" "$code"
assert_contains "T13 cancel mode code" "ERR_INVALID_INPUT" "$(cat "$BODY")"
# B-01: one store play stays one row across cumulative heartbeats.
T13_BIZNO="$(python3 -c "import random; w=[1,3,7,1,3,7,1,3]; d=[1,2]+[random.randint(0,9) for _ in range(7)]; s=sum(d[i]*w[i] for i in range(8)); p=d[8]*5; s+=p//10+p%10; d.append((10-s%10)%10); print(''.join(map(str,d)))")"
code="$(api POST "/partner/stores" "$PA_TOKEN" "{\"businessNumber\":\"$T13_BIZNO\",\"storeName\":\"E2E T13 Store\"}")"
assert_status "T13 register store -> 201" "201" "$code"
T13_BIZ="$(jget "data.id")"
code="$(api POST "/admin/stores/$T13_BIZ/verify" "$ADMIN_TOKEN" '{"approve":true}')"
assert_status "T13 verify store -> 200" "200" "$code"
code="$(api POST "/partner/stores/$T13_BIZ/devices" "$PA_TOKEN" '{"deviceName":"e2e-player-13"}')"
assert_status "T13 create device -> 201" "201" "$code"
T13_DEVID="$(jget "data.id")"
T13_PAIR="$(jget "data.pairingCode")"
code="$(api POST "/store/device/claim" "" "{\"pairingCode\":\"$T13_PAIR\"}")"
assert_status "T13 claim device -> 200" "200" "$code"
T13_DTOK="$(jget "data.token")"
for dur in 3 8 13; do
  code="$(api POST "/store/device/heartbeat" "$T13_DTOK" "{\"trackId\":\"$HAPPY_TRACK_ID\",\"durationSecs\":$dur}")"
  assert_status "T13 store heartbeat ${dur}s -> 200" "200" "$code"
done
T13_ROWS="$(psql_q "SELECT COUNT(*) FROM store_play_logs WHERE device_id='$T13_DEVID'::uuid AND track_id='$HAPPY_TRACK_ID'::uuid;" | tr -d ' \r\n')"
assert_eq "T13 cumulative heartbeats stay 1 row" "1" "$T13_ROWS"

section "T14 site search v2 (R5 trgm + creator + tag display names)"
psql_q "UPDATE users SET display_name='E2E 별빛프로듀서' WHERE id=(SELECT user_id FROM partner_profiles WHERE id='$PA_PARTNER_ID'::uuid);" >/dev/null
# short_id is UNIQUE per b25: derive per-run ids from the STAMP random suffix
# so re-runs don't collide with earlier fixtures (slugs stay fixed; no unique
# constraint, and all asserts key on UUIDs).
T14_SFX="$(printf '%s' "$STAMP" | tr -d '-' | tail -c 6)"
T14_T1="$(psql_q "INSERT INTO tracks (partner_id,title,short_id,slug,genre,mood_tags,original_object_key,ai_provider,ai_generated,status,play_count) VALUES ('$PA_PARTNER_ID'::uuid,'E2E Neon Focus Run','T${T14_SFX}1','e2e-neon-focus-run','electronic','{focus}','staging/t14/1.wav','SUNO',TRUE,'READY',0) RETURNING id::text;" | tr -d ' \r\n')"
T14_T2="$(psql_q "INSERT INTO tracks (partner_id,title,short_id,slug,genre,mood_tags,original_object_key,ai_provider,ai_generated,status,play_count) VALUES ('$PA_PARTNER_ID'::uuid,'E2E 밤하늘 드라이브','T${T14_SFX}2','e2e-밤하늘-드라이브','pop','{drive}','staging/t14/2.wav','SUNO',TRUE,'READY',0) RETURNING id::text;" | tr -d ' \r\n')"
T14_T3="$(psql_q "INSERT INTO tracks (partner_id,title,short_id,slug,genre,mood_tags,original_object_key,ai_provider,ai_generated,status,play_count) VALUES ('$PA_PARTNER_ID'::uuid,'E2E 集中チル','T${T14_SFX}3','e2e-集中チル','ambient','{chill}','staging/t14/3.wav','SUNO',TRUE,'READY',0) RETURNING id::text;" | tr -d ' \r\n')"
T14_T4="$(psql_q "INSERT INTO tracks (partner_id,title,short_id,slug,genre,mood_tags,original_object_key,ai_provider,ai_generated,status,play_count) VALUES ('$PA_PARTNER_ID'::uuid,'E2E 专注摇滚','T${T14_SFX}4','e2e-专注摇滚','rock','{focus}','staging/t14/4.wav','SUNO',TRUE,'READY',0) RETURNING id::text;" | tr -d ' \r\n')"
T14_T5="$(psql_q "INSERT INTO tracks (partner_id,title,short_id,slug,genre,mood_tags,original_object_key,ai_provider,ai_generated,status,play_count) VALUES ('$PA_PARTNER_ID'::uuid,'E2E โฟกัส','T${T14_SFX}5','e2e-โฟกัส','electronic','{focus}','staging/t14/5.wav','SUNO',TRUE,'READY',0) RETURNING id::text;" | tr -d ' \r\n')"
code="$(api GET "/tracks?q=Neon&limit=50" "" "")"
assert_status "T14 en title search" "200" "$code"
assert_contains "T14 en match" "$T14_T1" "$(cat "$BODY")"
code="$(api GET "/tracks?q=밤하늘&limit=50" "" "")"
assert_status "T14 ko substring search" "200" "$code"
assert_contains "T14 ko match" "$T14_T2" "$(cat "$BODY")"
code="$(api GET "/tracks?q=集中&limit=50" "" "")"
assert_status "T14 ja partial search" "200" "$code"
assert_contains "T14 ja match" "$T14_T3" "$(cat "$BODY")"
code="$(api GET "/tracks?q=专注&limit=50" "" "")"
assert_status "T14 zh partial search" "200" "$code"
assert_contains "T14 zh match" "$T14_T4" "$(cat "$BODY")"
code="$(api GET "/tracks?q=โฟกัส&limit=50" "" "")"
assert_status "T14 th partial search" "200" "$code"
assert_contains "T14 th match" "$T14_T5" "$(cat "$BODY")"
code="$(api GET "/tracks?q=별빛&limit=50" "" "")"
assert_status "T14 creator search" "200" "$code"
assert_contains "T14 creator match" "$T14_T1" "$(cat "$BODY")"
code="$(api GET "/tracks?q=집중&limit=50" "" "")"
assert_status "T14 tag display-name search" "200" "$code"
assert_contains "T14 tag expansion match" "$T14_T1" "$(cat "$BODY")"
code="$(api GET "/tracks?q=Chill&sort=relevant&limit=50" "" "")"
assert_status "T14 relevant sort" "200" "$code"
assert_contains "T14 relevant match" "$T14_T3" "$(cat "$BODY")"
code="$(api GET "/tracks?sort=relevant&limit=5" "" "")"
assert_status "T14 relevant without q falls back" "200" "$code"
code="$(api GET "/tracks?sort=bogus&limit=5" "" "")"
assert_status "T14 bogus sort -> 400" "400" "$code"
code="$(api GET "/tracks?mood=focus&limit=50" "" "")"
assert_status "T14 mood filter" "200" "$code"
assert_contains "T14 mood match" "$T14_T1" "$(cat "$BODY")"
code="$(api GET "/tracks?limit=5" "" "")"
assert_contains "T14 creatorName in list" '"creatorName"' "$(cat "$BODY")"
T14_CERT="AVB-T14$(printf '%s' "$T14_T1" | tr -d '-' | cut -c1-7)"
psql_q "INSERT INTO track_certificates (track_id,cert_number) VALUES ('$T14_T1'::uuid,'$T14_CERT') ON CONFLICT DO NOTHING;" >/dev/null
code="$(api GET "/tracks?certified=true&limit=50" "" "")"
assert_status "T14 certified filter" "200" "$code"
assert_contains "T14 certified match" "$T14_T1" "$(cat "$BODY")"
if [[ "$(cat "$BODY")" == *"$T14_T2"* ]]; then fail "T14 uncertified excluded"; else pass "T14 uncertified excluded"; fi

section "T15 discovery APIs (R5 H-11 null + charts + recent + public playlists)"
code="$(api GET "/tracks/$T14_T2/certificate" "" "")"
assert_status "T15 unissued cert -> 200" "200" "$code"
assert_contains "T15 unissued null body" '"data":null' "$(cat "$BODY")"
code="$(api GET "/certificates/AVB-ZZZZZZZZZZ" "" "")"
assert_status "T15 unknown cert number -> 200" "200" "$code"
assert_contains "T15 unknown null body" '"data":null' "$(cat "$BODY")"
code="$(api GET "/certificates/AVB-0000" "" "")"
assert_status "T15 malformed cert number -> 200" "200" "$code"
assert_contains "T15 malformed null body" '"data":null' "$(cat "$BODY")"
code="$(api GET "/tracks/$T14_T1/certificate" "" "")"
assert_status "T15 issued cert -> 200" "200" "$code"
assert_contains "T15 issued number" "$T14_CERT" "$(cat "$BODY")"
psql_q "INSERT INTO streaming_logs (user_id,track_id,partner_id,played_at,play_ms,counted_as_play) SELECT '$USER_ID'::uuid,'$T14_T1'::uuid,'$PA_PARTNER_ID'::uuid,NOW(),60000,TRUE FROM generate_series(1,10);" >/dev/null
psql_q "INSERT INTO streaming_logs (user_id,track_id,partner_id,played_at,play_ms,counted_as_play) VALUES ('$USER_ID'::uuid,'$T14_T1'::uuid,'$PA_PARTNER_ID'::uuid,NOW()-interval '40 days',60000,TRUE);" >/dev/null
psql_q "INSERT INTO streaming_logs (user_id,track_id,partner_id,played_at,play_ms,counted_as_play) VALUES ('$USER_ID'::uuid,'$T14_T2'::uuid,'$PA_PARTNER_ID'::uuid,NOW(),5000,FALSE);" >/dev/null
code="$(api GET "/charts?window=week&limit=50" "" "")"
assert_status "T15 weekly charts" "200" "$code"
assert_contains "T15 weekly match" "$T14_T1" "$(cat "$BODY")"
code="$(api GET "/charts?window=month&limit=50" "" "")"
assert_status "T15 monthly charts" "200" "$code"
assert_contains "T15 monthly match" "$T14_T1" "$(cat "$BODY")"
code="$(api GET "/charts?window=all&limit=20" "" "")"
assert_status "T15 all-time charts" "200" "$code"
code="$(api GET "/charts?window=fortnight&limit=20" "" "")"
assert_status "T15 bogus window -> 400" "400" "$code"
code="$(api PUT "/playback/state/$T14_T2" "$USER_TOKEN" '{"positionMs":61000}')"
assert_status "T15 save resume position" "200" "$code"
code="$(api GET "/playback/recent?limit=10" "$USER_TOKEN" "")"
assert_status "T15 recent plays" "200" "$code"
assert_contains "T15 recent match" "$T14_T2" "$(cat "$BODY")"
code="$(api POST "/playlists" "$USER_TOKEN" '{"title":"E2E Public Mix","isPublic":true}')"
assert_status "T15 public playlist create" "201" "$code"
T15_PL="$(jget "data.id")"
code="$(api POST "/playlists/$T15_PL/tracks" "$USER_TOKEN" "{\"trackId\":\"$T14_T1\"}")"
assert_status "T15 add track" "201" "$code"
code="$(api GET "/playlists/public?limit=20" "" "")"
assert_status "T15 public list (guest)" "200" "$code"
assert_contains "T15 public match" "$T15_PL" "$(cat "$BODY")"
code="$(api GET "/tracks/$T14_T1/playlists" "" "")"
assert_status "T15 track playlists" "200" "$code"
assert_contains "T15 containing match" "$T15_PL" "$(cat "$BODY")"
code="$(api GET "/playlists/$T15_PL/tracks" "" "")"
assert_status "T15 public tracks guest" "200" "$code"
assert_contains "T15 public tracks match" "$T14_T1" "$(cat "$BODY")"
code="$(api GET "/playlists/$PLAYLIST_ID/tracks" "" "")"
assert_status "T15 private tracks guest -> 403" "403" "$code"

section "T16 engagement (R6 likes/saves/follows + N-01 guest detail)"
code="$(api POST "/auth/login" "" "{\"email\":\"$PARTNER_A_EMAIL\",\"password\":\"$PW\"}")"
assert_status "T16 partner relogin" "200" "$code"
PA_TOKEN="$(jget "data.tokens.accessToken")"
if [ -z "$PA_TOKEN" ]; then fail "T16 relogin token empty"; else pass "T16 relogin token issued"; fi
code="$(api POST "/likes/tracks/$T14_T1" "$USER_TOKEN" "")"
assert_status "T16 like track" "200" "$code"
assert_contains "T16 like added" '"added":true' "$(cat "$BODY")"
code="$(api POST "/likes/tracks/$T14_T1" "$USER_TOKEN" "")"
assert_status "T16 re-like idempotent" "200" "$code"
assert_contains "T16 re-like added false" '"added":false' "$(cat "$BODY")"
code="$(api GET "/likes/tracks/$T14_T1" "$USER_TOKEN" "")"
assert_status "T16 like state" "200" "$code"
assert_contains "T16 liked true" '"liked":true' "$(cat "$BODY")"
code="$(api GET "/likes/tracks?limit=20" "$USER_TOKEN" "")"
assert_status "T16 liked list" "200" "$code"
assert_contains "T16 liked match" "$T14_T1" "$(cat "$BODY")"
code="$(api DELETE "/likes/tracks/$T14_T1" "$USER_TOKEN" "")"
assert_status "T16 unlike" "200" "$code"
assert_contains "T16 unliked removed" '"removed":true' "$(cat "$BODY")"
code="$(api DELETE "/likes/tracks/$T14_T1" "$USER_TOKEN" "")"
assert_status "T16 re-unlike idempotent" "200" "$code"
code="$(api POST "/likes/tracks/not-a-uuid" "$USER_TOKEN" "")"
assert_status "T16 like malformed id -> 400" "400" "$code"
code="$(api POST "/likes/tracks/00000000-0000-0000-0000-000000000000" "$USER_TOKEN" "")"
assert_status "T16 like missing track -> 404" "404" "$code"
code="$(api POST "/playlists/$T15_PL/save" "$USER_TOKEN" "")"
assert_status "T16 save playlist" "200" "$code"
code="$(api GET "/playlists/$T15_PL/save" "$USER_TOKEN" "")"
assert_status "T16 save state" "200" "$code"
assert_contains "T16 saved true" '"saved":true' "$(cat "$BODY")"
code="$(api GET "/saves/playlists?limit=20" "$USER_TOKEN" "")"
assert_status "T16 saved list" "200" "$code"
assert_contains "T16 saved match" "$T15_PL" "$(cat "$BODY")"
code="$(api POST "/playlists" "$PA_TOKEN" '{"title":"E2E PA Private","isPublic":false}')"
T16_PA_PRIV="$(jget "data.id")"
code="$(api POST "/playlists/$T16_PA_PRIV/save" "$USER_TOKEN" "")"
assert_status "T16 save private foreign -> 403" "403" "$code"
code="$(api POST "/follows" "$USER_TOKEN" "{\"targetType\":\"creator\",\"targetId\":\"$PA_PARTNER_ID\"}")"
assert_status "T16 follow creator" "200" "$code"
code="$(api POST "/follows" "$USER_TOKEN" "{\"targetType\":\"playlist\",\"targetId\":\"$T15_PL\"}")"
assert_status "T16 follow playlist" "200" "$code"
code="$(api GET "/follows?limit=20" "$USER_TOKEN" "")"
assert_status "T16 follow list" "200" "$code"
assert_contains "T16 follow creator match" "$PA_PARTNER_ID" "$(cat "$BODY")"
code="$(api GET "/follows?type=playlist&limit=20" "$USER_TOKEN" "")"
assert_status "T16 follow list filtered" "200" "$code"
assert_contains "T16 follow playlist match" "$T15_PL" "$(cat "$BODY")"
code="$(api POST "/follows" "$USER_TOKEN" "{\"targetType\":\"planet\",\"targetId\":\"$T15_PL\"}")"
assert_status "T16 follow bad type -> 400" "400" "$code"
code="$(api DELETE "/follows/creator/$PA_PARTNER_ID" "$USER_TOKEN" "")"
assert_status "T16 unfollow" "200" "$code"
assert_contains "T16 unfollow removed" '"removed":true' "$(cat "$BODY")"
code="$(api GET "/playlists/$T15_PL" "" "")"
assert_status "T16 N-01 public detail guest" "200" "$code"
assert_contains "T16 guest owner name" '"ownerName"' "$(cat "$BODY")"
code="$(api GET "/playlists/$PLAYLIST_ID" "" "")"
assert_status "T16 N-01 private detail guest -> 403" "403" "$code"

section "T17 business inquiries + waitlist (R7)"
code="$(api POST "/auth/login" "" "{\"email\":\"$ADMIN_EMAIL\",\"password\":\"$PW\"}")"
ADMIN_TOKEN="$(jget "data.tokens.accessToken")"
T17_MAIL="owner-e2e-$STAMP@example.com"
code="$(api POST "/business/inquiries" "" "{\"company\":\"E2E Cafe $STAMP\",\"country\":\"KR\",\"storeCount\":3,\"useCase\":\"cafe\",\"contactName\":\"E2E Owner\",\"contactEmail\":\"$T17_MAIL\",\"contactPhone\":\"010-0000-0000\",\"message\":\"E2E inquiry body\"}")"
assert_status "T17 inquiry submit" "201" "$code"
T17_QID="$(jget "data.id")"
if [ -z "$T17_QID" ]; then fail "T17 inquiry id empty"; else pass "T17 inquiry id $T17_QID"; fi
T17_ROWS="$(psql_q "SELECT COUNT(*) FROM business_inquiries WHERE contact_email='$T17_MAIL';" | tr -d ' \r\n')"
assert_eq "T17 inquiry row stored" "1" "$T17_ROWS"
code="$(api POST "/business/inquiries" "" "{\"company\":\"Spam Bot\",\"contactEmail\":\"spam-$STAMP@example.com\",\"message\":\"spam\",\"website\":\"http://spam.example\"}")"
assert_status "T17 honeypot fake success" "200" "$code"
T17_SPAM="$(psql_q "SELECT COUNT(*) FROM business_inquiries WHERE contact_email='spam-$STAMP@example.com';" | tr -d ' \r\n')"
assert_eq "T17 honeypot not stored" "0" "$T17_SPAM"
code="$(api POST "/business/inquiries" "" '{"company":"","contactEmail":"bad","message":"x"}')"
assert_status "T17 invalid inquiry -> 400" "400" "$code"
code="$(api GET "/admin/inquiries?limit=50" "$ADMIN_TOKEN" "")"
assert_status "T17 admin list" "200" "$code"
assert_contains "T17 admin match" "$T17_QID" "$(cat "$BODY")"
code="$(api GET "/admin/inquiries?limit=50" "" "")"
assert_status "T17 admin list guest -> 401" "401" "$code"
code="$(api PUT "/admin/inquiries/$T17_QID" "$ADMIN_TOKEN" '{"status":"CONTACTED"}')"
assert_status "T17 admin status change" "200" "$code"
assert_contains "T17 status CONTACTED" '"status":"CONTACTED"' "$(cat "$BODY")"
code="$(api PUT "/admin/inquiries/$T17_QID" "$ADMIN_TOKEN" '{"status":"BOGUS"}')"
assert_status "T17 bad status -> 400" "400" "$code"
T17_WMAIL="wait-e2e-$STAMP@example.com"
code="$(api POST "/waitlist" "" "{\"email\":\"$T17_WMAIL\",\"interest\":\"creator\",\"locale\":\"ko\"}")"
assert_status "T17 waitlist join" "200" "$code"
assert_contains "T17 waitlist registered" '"registered":true' "$(cat "$BODY")"
code="$(api POST "/waitlist" "" "{\"email\":\"$T17_WMAIL\",\"interest\":\"creator\",\"locale\":\"ko\"}")"
assert_status "T17 waitlist rejoin idempotent" "200" "$code"
assert_contains "T17 waitlist existed" '"registered":false' "$(cat "$BODY")"
code="$(api POST "/waitlist" "" '{"email":"not-an-email"}')"
assert_status "T17 waitlist bad email -> 400" "400" "$code"

section "T18 profile nickname (R8)"
code="$(api PUT "/auth/profile" "$USER_TOKEN" "{\"displayName\":\"E2E Renamed $STAMP\"}")"
assert_status "T18 rename displayName" "200" "$code"
assert_contains "T18 renamed match" "E2E Renamed $STAMP" "$(cat "$BODY")"
code="$(api PUT "/auth/profile" "$USER_TOKEN" '{"displayName":""}')"
assert_status "T18 empty nickname -> 400" "400" "$code"
code="$(api PUT "/auth/profile" "" '{"displayName":"E2E Ghost"}')"
assert_status "T18 rename guest -> 401" "401" "$code"

section "T19 email verification + locale (A2)"
V_EMAIL="e2e-verify-$STAMP@example.com"
code="$(api POST "/auth/register" "" "{\"email\":\"$V_EMAIL\",\"password\":\"$PW\",\"displayName\":\"e2e-verify\",\"ageConfirmed\":true}")"
assert_status "T19 register verify-candidate" "201" "$code"
V_ID="$(jget "data.id")"
code="$(api POST "/auth/login" "" "{\"email\":\"$V_EMAIL\",\"password\":\"$PW\"}")"
assert_status "T19 login unverified works" "200" "$code"
V_TOKEN="$(jget "data.tokens.accessToken")"
code="$(api GET "/auth/me" "$V_TOKEN" "")"
assert_status "T19 me unverified" "200" "$code"
assert_contains "T19 me emailVerified false" '"emailVerified":false' "$(cat "$BODY" | tr -d ' ')"
assert_contains "T19 me locale default ko" '"locale":"ko"' "$(cat "$BODY" | tr -d ' ')"
code="$(api PATCH "/auth/me/locale" "$V_TOKEN" '{"locale":"ja"}')"
assert_status "T19 locale switch ja" "200" "$code"
assert_contains "T19 locale ja echoed" '"locale":"ja"' "$(cat "$BODY")"
code="$(api GET "/auth/me" "$V_TOKEN" "")"
assert_contains "T19 me locale ja" '"locale":"ja"' "$(cat "$BODY" | tr -d ' ')"
code="$(api PATCH "/auth/me/locale" "$V_TOKEN" '{"locale":"xx"}')"
assert_status "T19 locale bogus -> 400" "400" "$code"
code="$(api PATCH "/auth/me/locale" "" '{"locale":"en"}')"
assert_status "T19 locale guest -> 401" "401" "$code"
# Consent the candidate so only the email gate can fire below.
consent_all_required "$V_TOKEN" >/dev/null
code="$(api POST "/billing/orders" "$V_TOKEN" "{\"planCode\":\"LISTENER_PLUS_MONTHLY\",\"refundConsentAt\":\"$GEN_NOW\"}")"
assert_status "T19 orders unverified -> 403" "403" "$code"
assert_contains "T19 orders gate code" "EMAIL_NOT_VERIFIED" "$(cat "$BODY")"
code="$(api GET "/tracks/$HAPPY_TRACK_ID/stream" "$V_TOKEN" "")"
assert_status "T19 stream unverified -> 200" "200" "$code"
VP_EMAIL="e2e-vp-$STAMP@example.com"
code="$(register_partner "$VP_EMAIL" "E2EVP-Music")"
assert_status "T19 register verify-partner" "201" "$code"
code="$(api POST "/auth/login" "" "{\"email\":\"$VP_EMAIL\",\"password\":\"$PW\"}")"
assert_status "T19 login verify-partner" "200" "$code"
VP_TOKEN="$(jget "data.tokens.accessToken")"
consent_all_required "$VP_TOKEN" >/dev/null
code="$(api POST "/partner/pre-check" "$VP_TOKEN" '{}')"
assert_status "T19 pre-check unverified -> 403" "403" "$code"
assert_contains "T19 pre-check gate code" "EMAIL_NOT_VERIFIED" "$(cat "$BODY")"
code="$(api POST "/partner/stores" "$VP_TOKEN" '{}')"
assert_status "T19 stores unverified -> 403" "403" "$code"
assert_contains "T19 stores gate code" "EMAIL_NOT_VERIFIED" "$(cat "$BODY")"
code="$(api POST "/partner/generations" "$VP_TOKEN" '{}')"
assert_status "T19 generations unverified -> 403" "403" "$code"
assert_contains "T19 generations gate code" "EMAIL_NOT_VERIFIED" "$(cat "$BODY")"
code="$(api POST "/auth/email/verify/request" "" "")"
assert_status "T19 verify request guest -> 401" "401" "$code"
code="$(api POST "/auth/email/verify/request" "$V_TOKEN" "")"
assert_status "T19 verify request -> 202" "202" "$code"
assert_contains "T19 verify requested" '"requested":true' "$(cat "$BODY")"
V_ROWS="$(psql_q "SELECT COUNT(*) FROM email_verifications WHERE user_id='$V_ID'::uuid AND used_at IS NULL;" | tr -d ' \r\n')"
assert_eq "T19 verify row stored" "1" "$V_ROWS"
code="$(api POST "/auth/email/verify/confirm" "" '{"token":"bogus-token"}')"
assert_status "T19 verify confirm bogus -> 401" "401" "$code"
# Raw tokens never leave the mailer: seed a known link and confirm it.
V_RAW="e2e-verify-token-$STAMP"
V_HASH="$(V_RAW="$V_RAW" python3 -c "import hashlib,os; print(hashlib.sha256(os.environ['V_RAW'].encode()).hexdigest())")"
psql_q "DELETE FROM email_verifications WHERE user_id='$V_ID'::uuid;" >/dev/null
V_VID="$(psql_q "INSERT INTO email_verifications (user_id,email,purpose,token_hash,expires_at) VALUES ('$V_ID'::uuid,'$V_EMAIL','VERIFY','$V_HASH',NOW()+interval '24 hours') RETURNING id::text;" | tr -d ' \r\n')"
if [ -z "$V_VID" ]; then fail "T19 verify seed id empty"; else pass "T19 verify seed id $V_VID"; fi
code="$(api POST "/auth/email/verify/confirm" "" "{\"token\":\"$V_RAW\"}")"
assert_status "T19 verify confirm -> 200" "200" "$code"
assert_contains "T19 verify tokens issued" '"accessToken"' "$(cat "$BODY")"
V_TOKEN2="$(jget "data.tokens.accessToken")"
code="$(api POST "/auth/email/verify/confirm" "" "{\"token\":\"$V_RAW\"}")"
assert_status "T19 verify replay -> 401" "401" "$code"
code="$(api GET "/auth/me" "$V_TOKEN2" "")"
assert_status "T19 me after verify" "200" "$code"
assert_contains "T19 me emailVerified true" '"emailVerified":true' "$(cat "$BODY" | tr -d ' ')"
V_USED="$(psql_q "SELECT COUNT(*) FROM email_verifications WHERE id='$V_VID'::uuid AND used_at IS NOT NULL;" | tr -d ' \r\n')"
assert_eq "T19 verify row consumed" "1" "$V_USED"
code="$(api POST "/billing/orders" "$V_TOKEN2" "{\"planCode\":\"LISTENER_PLUS_MONTHLY\",\"refundConsentAt\":\"$GEN_NOW\"}")"
if [ "$code" = "503" ]; then
  assert_contains "T19 orders fail closed without keys" "ERR_PAYMENT_UNAVAILABLE" "$(cat "$BODY")"
elif [ "$code" = "201" ]; then
  assert_contains "T19 order merchant id" "AVIBE-" "$(cat "$BODY")"
else
  fail "T19 verified orders want 503/201 got $code"
fi
chk="$(psql_q "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname='users_locale_check';" | tr -d ' \r\n')"
assert_contains "T19 users locale check covers 5" "zh-cn" "$chk"

section "T20 search exposure slugs/sitemap/creators/oembed/events (S1~S5)"
S20_TRACK="$(seed_ready_track "$PA_PARTNER_ID" "E2E Sitemap Song")"
if [ -z "$S20_TRACK" ]; then fail "T20 seed track id empty"; else pass "T20 seed track $S20_TRACK"; fi
code="$(api GET "/tracks/$S20_TRACK" "" "")"
assert_status "T20 track uuid resolves" "200" "$code"
S20_SHORT="$(jget "data.shortId")"
S20_SLUG="$(jget "data.slug")"
S20_CANON="/tracks/$S20_SLUG-$S20_SHORT"
if [ -z "$S20_SHORT" ] || [ -z "$S20_SLUG" ]; then fail "T20 short/slug empty"; else pass "T20 short/slug $S20_SLUG-$S20_SHORT"; fi
code="$(api GET "/tracks/$S20_SLUG-$S20_SHORT" "" "")"
assert_status "T20 track slug-short resolves" "200" "$code"
code="$(api GET "/tracks/$S20_SHORT" "" "")"
assert_status "T20 track bare short resolves" "200" "$code"
code="$(api GET "/seo/resolve?path=/tracks/$S20_TRACK" "" "")"
assert_status "T20 resolve legacy uuid" "200" "$code"
assert_eq "T20 resolve canonical" "$S20_CANON" "$(jget "data.canonical")"
assert_contains "T20 resolve redirect flag" '"redirect":true' "$(cat "$BODY" | tr -d ' ')"
code="$(api GET "/seo/resolve?path=$S20_CANON" "" "")"
assert_status "T20 resolve canonical stable" "200" "$code"
assert_contains "T20 resolve no redirect" '"redirect":false' "$(cat "$BODY" | tr -d ' ')"
code="$(api GET "/seo/resolve?path=/tracks/does-not-exist" "" "")"
assert_status "T20 resolve unknown -> 404" "404" "$code"
code="$(api GET "/seo/resolve?path=/my-library" "" "")"
assert_status "T20 resolve legacy library" "200" "$code"
assert_eq "T20 resolve library target" "/library" "$(jget "data.canonical")"
code="$(api GET "/seo/resolve?path=tracks/x" "" "")"
assert_status "T20 resolve relative -> 400" "400" "$code"
code="$(api POST "/playlists" "$USER_TOKEN" '{"title":"E2E Sitemap Mix","isPublic":true}')"
assert_status "T20 playlist create" "201" "$code"
S20_PL="$(jget "data.id")"
S20_PSHORT="$(jget "data.shortId")"
S20_PSLUG="$(jget "data.slug")"
code="$(api GET "/playlists/$S20_PSLUG-$S20_PSHORT" "" "")"
assert_status "T20 playlist slug-short resolves" "200" "$code"
code="$(api GET "/seo/resolve?path=/playlists/$S20_PL" "" "")"
assert_status "T20 resolve playlist uuid" "200" "$code"
assert_eq "T20 resolve playlist canonical" "/playlists/$S20_PSLUG-$S20_PSHORT" "$(jget "data.canonical")"
uniq="$(psql_q "SELECT COUNT(*) FROM pg_constraint WHERE conname IN ('tracks_short_id_unique','playlists_short_id_unique');" | tr -d ' \r\n')"
assert_eq "T20 short unique constraints" "2" "$uniq"
phandle="$(psql_q "SELECT handle FROM users WHERE id='$PA_USER_ID'::uuid;" | tr -d ' \r\n')"
if [[ "$phandle" == creator_* ]]; then pass "T20 partner handle auto-assigned $phandle"; else fail "T20 partner handle auto-assign got '$phandle'"; fi
S20_HANDLE="e2e_creator_$STAMP"
S20_HANDLE="$(printf '%s' "$S20_HANDLE" | tr -cs 'a-z0-9_' '_' | cut -c1-30)"
code="$(api POST "/users/handle" "$PA_TOKEN" "{\"handle\":\"$S20_HANDLE\"}")"
assert_status "T20 claim handle" "200" "$code"
code="$(api POST "/users/handle" "$PB_TOKEN" "{\"handle\":\"$S20_HANDLE\"}")"
assert_status "T20 claim taken handle -> 409" "409" "$code"
assert_contains "T20 handle taken code" "ERR_HANDLE_TAKEN" "$(cat "$BODY")"
code="$(api POST "/users/handle" "$PB_TOKEN" '{"handle":"ad"}')"
assert_status "T20 claim short handle -> 400" "400" "$code"
code="$(api POST "/users/handle" "$PB_TOKEN" '{"handle":"admin"}')"
assert_status "T20 claim reserved handle -> 400" "400" "$code"
code="$(api POST "/users/handle" "" "{\"handle\":\"e2e_guest_handle\"}")"
assert_status "T20 claim handle guest -> 401" "401" "$code"
code="$(api GET "/seo/sitemap/tracks?limit=1" "" "")"
assert_status "T20 sitemap tracks" "200" "$code"
assert_contains "T20 sitemap track loc" "/tracks/" "$(cat "$BODY")"
code="$(api GET "/seo/sitemap/bogus" "" "")"
assert_status "T20 sitemap bogus type -> 400" "400" "$code"
code="$(api GET "/seo/sitemap/guides" "" "")"
assert_status "T20 sitemap guides" "200" "$code"
assert_contains "T20 sitemap guide slug" "store-music-license" "$(cat "$BODY")"
code="$(api GET "/seo/sitemap/static" "" "")"
assert_status "T20 sitemap static" "200" "$code"
code="$(api GET "/seo/landing?mood=cafe" "" "")"
assert_status "T20 landing mood" "200" "$code"
assert_contains "T20 landing count field" '"count"' "$(cat "$BODY")"
code="$(api GET "/seo/landing" "" "")"
assert_status "T20 landing empty -> 400" "400" "$code"
code="$(api GET "/seo/landing?mood=cafe&genre=jazz" "" "")"
assert_status "T20 landing two facets -> 400" "400" "$code"
code="$(api GET "/seo/landing?mood=nope" "" "")"
assert_status "T20 landing bogus key -> 400" "400" "$code"
code="$(api GET "/creators/$S20_HANDLE" "" "")"
assert_status "T20 creator profile" "200" "$code"
assert_contains "T20 creator partner id" "$PA_PARTNER_ID" "$(cat "$BODY")"
code="$(api GET "/creators/no-such-handle" "" "")"
assert_status "T20 creator unknown -> 404" "404" "$code"
code="$(api GET "/oembed?url=/tracks/$S20_SLUG-$S20_SHORT" "" "")"
assert_status "T20 oembed track path" "200" "$code"
assert_contains "T20 oembed iframe" "/embed/track/$S20_SHORT" "$(cat "$BODY")"
code="$(api GET "/oembed?url=/playlists/$S20_PSLUG-$S20_PSHORT" "" "")"
assert_status "T20 oembed playlist versioned alias" "200" "$code"
code="$(curl -s -o "$BODY" -w "%{http_code}" --max-time 20 "$BASE_URL/oembed?url=/tracks/$S20_SLUG-$S20_SHORT" 2>"$TMP_DIR/curl.err" || echo "000")"
assert_status "T20 oembed site-root route" "200" "$code"
code="$(api GET "/oembed?url=https://evil.example.com/tracks/x" "" "")"
assert_status "T20 oembed foreign host -> 400" "400" "$code"
code="$(api POST "/playlists" "$USER_TOKEN" '{"title":"E2E Private Mix","isPublic":false}')"
S20_PRIV="$(jget "data.id")"
S20_PRIV_S="$(jget "data.shortId")"
S20_PRIV_SL="$(jget "data.slug")"
code="$(api GET "/oembed?url=/playlists/$S20_PRIV_SL-$S20_PRIV_S" "" "")"
assert_status "T20 oembed private -> 404" "404" "$code"
code="$(api POST "/events" "" '{"events":[{"name":"play_started","locale":"ko","path":"/","props":{"channel":"x"}},{"name":"share_clicked","props":{}}]}')"
assert_status "T20 events batch -> 202" "202" "$code"
assert_contains "T20 events accepted 2" '"accepted":2' "$(cat "$BODY" | tr -d ' ')"
evrows="$(psql_q "SELECT COUNT(*) FROM analytics_events WHERE name IN ('play_started','share_clicked');" | tr -d ' \r\n')"
if [ "$evrows" -ge 2 ] 2>/dev/null; then pass "T20 events stored $evrows"; else fail "T20 events stored got '$evrows'"; fi
code="$(api POST "/events" "" '{"events":[{"name":"keystroke"}]}')"
assert_status "T20 events unknown -> 400" "400" "$code"
code="$(api POST "/events" "" '{"events":[]}')"
assert_status "T20 events empty -> 400" "400" "$code"
code="$(api POST "/events" "" '{"events":[{"name":"play_started","props":{"email":"a@b.c","channel":"copy"}}]}')"
assert_status "T20 events pii batch -> 202" "202" "$code"
evprops="$(psql_q "SELECT props::text FROM analytics_events WHERE name='play_started' AND props::text LIKE '%copy%' ORDER BY created_at DESC LIMIT 1;" | tr -d '\r\n')"
assert_contains "T20 events keeps channel" "copy" "$evprops"
if [[ "$evprops" == *"a@b.c"* ]]; then fail "T20 events email leaked"; else pass "T20 events email stripped"; fi
code="$(api GET "/admin/seo/status" "$ADMIN_TOKEN" "")"
assert_status "T20 admin seo status" "200" "$code"
assert_contains "T20 indexnow disabled without key" '"indexNowEnabled":false' "$(cat "$BODY" | tr -d ' ')"
code="$(api POST "/admin/seo/indexnow" "$ADMIN_TOKEN" '{"paths":["/guides"]}')"
assert_status "T20 indexnow no-key submit" "200" "$code"
assert_contains "T20 indexnow queued false" '"queued":false' "$(cat "$BODY" | tr -d ' ')"
inxrows="$(psql_q "SELECT COUNT(*) FROM indexnow_log WHERE status='skipped_no_key';" | tr -d ' \r\n')"
if [ "$inxrows" -ge 5 ] 2>/dev/null; then pass "T20 indexnow 5-locale log $inxrows"; else fail "T20 indexnow log got '$inxrows'"; fi
code="$(api POST "/admin/seo/purge" "$ADMIN_TOKEN" '{"urls":["https://avibemusic.com/guides"]}')"
assert_status "T20 purge no-token" "200" "$code"
assert_contains "T20 purge false" '"purged":false' "$(cat "$BODY" | tr -d ' ')"
code="$(api GET "/admin/overview" "$ADMIN_TOKEN" "")"
assert_status "T20 admin overview" "200" "$code"
assert_contains "T20 overview signupsByLocale" '"signupsByLocale"' "$(cat "$BODY")"
assert_contains "T20 overview inquiries" '"inquiries"' "$(cat "$BODY")"

section "T21 business roles + console (R10/R11)"
chk="$(psql_q "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname='users_role_check';" | tr -d ' \r\n')"
assert_contains "T21 users role check covers BUSINESS" "BUSINESS" "$chk"
nullable="$(psql_q "SELECT is_nullable FROM information_schema.columns WHERE table_schema='public' AND table_name='store_businesses' AND column_name='partner_id';" | tr -d ' \r\n')"
assert_eq "T21 store partner_id nullable" "YES" "$nullable"
# R10 store ownership: T13 store (created at runtime via /partner/stores)
# carries its owner's user id. The one-time G-ROLE backfill ('migration'
# source) only covers pre-migration stores, so E2E proves the runtime path:
# a store-owning partner keeps both consoles reachable via admin grant.
t13_owner="$(psql_q "SELECT owner_user_id::text FROM store_businesses WHERE id='$T13_BIZ'::uuid;" | tr -d ' \r\n')"
assert_eq "T21 T13 store owner set" "$PA_USER_ID" "$t13_owner"
T21P_EMAIL="e2e-t21p-$STAMP@example.com"
code="$(register_partner "$T21P_EMAIL" "E2E-T21P")"
assert_status "T21 register store-owner partner" "201" "$code"
T21P_UID="$(jget "data.user.id")"
code="$(api POST "/auth/login" "" "{\"email\":\"$T21P_EMAIL\",\"password\":\"$PW\"}")"
assert_status "T21 store-owner login" "200" "$code"
T21P_TOKEN="$(jget "data.tokens.accessToken")"
consent_all_required "$T21P_TOKEN" >/dev/null
psql_q "UPDATE users SET email_verified_at=NOW() WHERE id='$T21P_UID'::uuid;" >/dev/null
T21P_BIZNO="$(python3 -c "import random; w=[1,3,7,1,3,7,1,3]; d=[5,6]+[random.randint(0,9) for _ in range(7)]; s=sum(d[i]*w[i] for i in range(8)); p=d[8]*5; s+=p//10+p%10; d.append((10-s%10)%10); print(''.join(map(str,d)))")"
code="$(api POST "/partner/stores" "$T21P_TOKEN" "{\"businessNumber\":\"$T21P_BIZNO\",\"storeName\":\"E2E T21P Store\"}")"
assert_status "T21 store-owner register store" "201" "$code"
code="$(api POST "/admin/users/$T21P_UID/role" "$ADMIN_TOKEN" '{"role":"BUSINESS"}')"
assert_status "T21 grant store-owner BUSINESS" "200" "$code"
code="$(api GET "/auth/me" "$T21P_TOKEN" "")"
assert_status "T21 store-owner me" "200" "$code"
assert_contains "T21 me roles carry BUSINESS" "BUSINESS" "$(cat "$BODY")"
assert_contains "T21 me roles keep PARTNER" "PARTNER" "$(cat "$BODY")"
code="$(api GET "/business/stores" "$T21P_TOKEN" "")"
assert_status "T21 store-owner console reachable" "200" "$code"
code="$(api GET "/partner/tracks" "$T21P_TOKEN" "")"
assert_status "T21 store-owner studio reachable" "200" "$code"
# Business signup KR: checksum-valid number approves immediately.
T21_BIZNO="$(python3 -c "import random; w=[1,3,7,1,3,7,1,3]; d=[1,2]+[random.randint(0,9) for _ in range(7)]; s=sum(d[i]*w[i] for i in range(8)); p=d[8]*5; s+=p//10+p%10; d.append((10-s%10)%10); print(''.join(map(str,d)))")"
T21_EMAIL="e2e-biz-$STAMP@example.com"
code="$(api POST "/auth/register/business" "" "{\"email\":\"$T21_EMAIL\",\"password\":\"$PW\",\"displayName\":\"E2E Biz\",\"company\":\"E2E Biz Co\",\"bizNo\":\"$T21_BIZNO\",\"country\":\"KR\",\"industry\":\"cafe\",\"ageConfirmed\":true}")"
assert_status "T21 register business KR" "201" "$code"
T21_BIZ_ID="$(jget "data.user.id")"
assert_eq "T21 KR profile APPROVED" "APPROVED" "$(jget "data.business.status")"
assert_eq "T21 KR role BUSINESS" "BUSINESS" "$(jget "data.user.role")"
t21_grant="$(psql_q "SELECT source FROM user_roles WHERE user_id='$T21_BIZ_ID'::uuid AND role='BUSINESS';" | tr -d ' \r\n')"
assert_eq "T21 register grant recorded" "register" "$t21_grant"
code="$(api POST "/auth/register/business" "" "{\"email\":\"e2e-bad-biz-$STAMP@example.com\",\"password\":\"$PW\",\"company\":\"Bad Co\",\"bizNo\":\"1234567890\",\"ageConfirmed\":true}")"
assert_status "T21 KR bad checksum -> 400" "400" "$code"
code="$(api POST "/auth/register/business" "" "{\"email\":\"e2e-no-co-$STAMP@example.com\",\"password\":\"$PW\",\"company\":\"\",\"bizNo\":\"$T21_BIZNO\",\"ageConfirmed\":true}")"
assert_status "T21 empty company -> 400" "400" "$code"
code="$(api POST "/auth/register/business" "" "{\"email\":\"$T21_EMAIL\",\"password\":\"$PW\",\"company\":\"Dup Co\",\"bizNo\":\"$T21_BIZNO\",\"ageConfirmed\":true}")"
assert_status "T21 duplicate business email -> 409" "409" "$code"
# Foreign signup stays PENDING for manual approval.
T21_FOREIGN_EMAIL="e2e-biz-foreign-$STAMP@example.com"
code="$(api POST "/auth/register/business" "" "{\"email\":\"$T21_FOREIGN_EMAIL\",\"password\":\"$PW\",\"company\":\"E2E Foreign\",\"country\":\"US\",\"industry\":\"retail\",\"ageConfirmed\":true}")"
assert_status "T21 register business foreign" "201" "$code"
T21_FOREIGN_ID="$(jget "data.user.id")"
assert_eq "T21 foreign profile PENDING" "PENDING" "$(jget "data.business.status")"
code="$(api GET "/admin/businesses?status=PENDING" "$ADMIN_TOKEN" "")"
assert_status "T21 admin pending businesses" "200" "$code"
assert_contains "T21 pending lists foreign" "$T21_FOREIGN_ID" "$(cat "$BODY")"
code="$(api POST "/admin/businesses/$T21_FOREIGN_ID/review" "$ADMIN_TOKEN" '{"approve":true}')"
assert_status "T21 admin approve foreign" "200" "$code"
assert_contains "T21 foreign APPROVED" '"status":"APPROVED"' "$(cat "$BODY")"
code="$(api GET "/admin/businesses?status=BOGUS" "$ADMIN_TOKEN" "")"
assert_status "T21 admin businesses bogus -> 400" "400" "$code"
code="$(api POST "/admin/businesses/00000000-0000-0000-0000-000000000000/review" "$ADMIN_TOKEN" '{"approve":true}')"
assert_status "T21 admin review unknown -> 404" "404" "$code"
# Console auth: login + gates, then profile + store CRUD.
code="$(api POST "/auth/login" "" "{\"email\":\"$T21_EMAIL\",\"password\":\"$PW\"}")"
assert_status "T21 business login" "200" "$code"
T21_TOKEN="$(jget "data.tokens.accessToken")"
consent_all_required "$T21_TOKEN" >/dev/null
code="$(api GET "/business/profile" "$T21_TOKEN" "")"
assert_status "T21 console profile" "200" "$code"
assert_contains "T21 profile company" "E2E Biz Co" "$(cat "$BODY")"
T21_STORE_BIZNO="$(python3 -c "import random; w=[1,3,7,1,3,7,1,3]; d=[3,4]+[random.randint(0,9) for _ in range(7)]; s=sum(d[i]*w[i] for i in range(8)); p=d[8]*5; s+=p//10+p%10; d.append((10-s%10)%10); print(''.join(map(str,d)))")"
code="$(api POST "/business/stores" "$T21_TOKEN" "{\"businessNumber\":\"$T21_STORE_BIZNO\",\"storeName\":\"E2E Biz Store\",\"licenseCount\":2}")"
assert_status "T21 console register store unverified -> 403" "403" "$code"
assert_contains "T21 store email gate code" "EMAIL_NOT_VERIFIED" "$(cat "$BODY")"
psql_q "UPDATE users SET email_verified_at=NOW() WHERE id='$T21_BIZ_ID'::uuid;" >/dev/null
code="$(api POST "/business/stores" "$T21_TOKEN" "{\"businessNumber\":\"$T21_STORE_BIZNO\",\"storeName\":\"E2E Biz Store\",\"licenseCount\":2}")"
assert_status "T21 console register store" "201" "$code"
T21_STORE="$(jget "data.id")"
assert_eq "T21 store owner is business" "$T21_BIZ_ID" "$(jget "data.ownerUserId")"
t21_plink="$(psql_q "SELECT COALESCE(partner_id::text,'NULL') FROM store_businesses WHERE id='$T21_STORE'::uuid;" | tr -d ' \r\n')"
assert_eq "T21 business store partner link null" "NULL" "$t21_plink"
code="$(api GET "/business/stores" "$T21_TOKEN" "")"
assert_status "T21 console list stores" "200" "$code"
assert_contains "T21 list has store" "$T21_STORE" "$(cat "$BODY")"
code="$(api POST "/business/stores/$T21_STORE/devices" "$T21_TOKEN" '{"deviceName":"e2e-console-player"}')"
assert_status "T21 console create device" "201" "$code"
T21_DEV="$(jget "data.id")"
assert_contains "T21 pairing code issued" '"pairingCode"' "$(cat "$BODY")"
code="$(api GET "/business/stores/$T21_STORE/devices" "$T21_TOKEN" "")"
assert_status "T21 console list devices" "200" "$code"
assert_contains "T21 device listed" "$T21_DEV" "$(cat "$BODY")"
code="$(api PUT "/business/stores/$T21_STORE/devices/$T21_DEV" "$T21_TOKEN" '{"deviceName":"e2e-console-player","volume":42}')"
assert_status "T21 console update device" "200" "$code"
code="$(api POST "/business/stores/$T21_STORE/schedules" "$T21_TOKEN" '{"weekday":2,"openTime":"09:00","closeTime":"22:00"}')"
assert_status "T21 console upsert schedule" "200" "$code"
code="$(api GET "/business/stores/$T21_STORE/schedules" "$T21_TOKEN" "")"
assert_status "T21 console list schedules" "200" "$code"
code="$(api GET "/business/stores/$T21_STORE/devices/$T21_DEV/logs?limit=10" "$T21_TOKEN" "")"
assert_status "T21 console device logs" "200" "$code"
code="$(api POST "/business/stores/$T21_STORE/devices/$T21_DEV/revoke" "$T21_TOKEN" "")"
assert_status "T21 console revoke device" "200" "$code"
# Cross-owner isolation + role guards.
code="$(api POST "/auth/login" "" "{\"email\":\"$T21_FOREIGN_EMAIL\",\"password\":\"$PW\"}")"
T21_FOREIGN_TOKEN="$(jget "data.tokens.accessToken")"
consent_all_required "$T21_FOREIGN_TOKEN" >/dev/null
psql_q "UPDATE users SET email_verified_at=NOW() WHERE id='$T21_FOREIGN_ID'::uuid;" >/dev/null
code="$(api GET "/business/stores/$T21_STORE/devices" "$T21_FOREIGN_TOKEN" "")"
assert_status "T21 cross-owner devices -> 403" "403" "$code"
# USER_ID carries a lingering PARTNER grant from the T02 admin role-switch
# test (grants stay by design), so the listener denial needs a fresh account.
T21L_EMAIL="e2e-t21l-$STAMP@example.com"
code="$(api POST "/auth/register" "" "{\"email\":\"$T21L_EMAIL\",\"password\":\"$PW\",\"displayName\":\"e2e-t21-listener\",\"ageConfirmed\":true}")"
assert_status "T21 register fresh listener" "201" "$code"
code="$(api POST "/auth/login" "" "{\"email\":\"$T21L_EMAIL\",\"password\":\"$PW\"}")"
assert_status "T21 fresh listener login" "200" "$code"
T21L_TOKEN="$(jget "data.tokens.accessToken")"
consent_all_required "$T21L_TOKEN" >/dev/null
code="$(api GET "/business/stores" "$T21L_TOKEN" "")"
assert_status "T21 listener console -> 403" "403" "$code"
code="$(api GET "/business/stores" "" "")"
assert_status "T21 guest console -> 401" "401" "$code"
code="$(api GET "/partner/tracks" "$T21_TOKEN" "")"
assert_status "T21 business studio tracks -> 403" "403" "$code"
code="$(api GET "/partner/tracks" "$PA_TOKEN" "")"
assert_status "T21 partner tracks still 200" "200" "$code"
# Admin role management + R11 overviews.
code="$(api POST "/admin/users/$USER_ID/role" "$ADMIN_TOKEN" '{"role":"BUSINESS"}')"
assert_status "T21 set role BUSINESS" "200" "$code"
u_grant="$(psql_q "SELECT COUNT(*) FROM user_roles WHERE user_id='$USER_ID'::uuid AND role='BUSINESS';" | tr -d ' \r\n')"
assert_eq "T21 admin grant recorded" "1" "$u_grant"
code="$(api GET "/admin/role-grants?limit=50" "$ADMIN_TOKEN" "")"
assert_status "T21 admin role grants" "200" "$code"
assert_contains "T21 grants list" '"grantedAt"' "$(cat "$BODY")"
code="$(api GET "/admin/oauth/stats" "$ADMIN_TOKEN" "")"
assert_status "T21 admin oauth stats" "200" "$code"
assert_contains "T21 oauth byProvider" '"byProvider"' "$(cat "$BODY")"

# ============ T22 Track G server ============
section "T22 generation AI prep (000027 schema, guard, pins, AVIBE gate)"
for obj in \
  "SELECT to_regclass('public.generation_models') IS NOT NULL" \
  "SELECT to_regclass('public.training_consents') IS NOT NULL" \
  "SELECT to_regclass('public.data_provenance_ledger') IS NOT NULL" \
  "SELECT to_regclass('public.dataset_manifests') IS NOT NULL" \
  "SELECT to_regclass('public.credit_ledger') IS NOT NULL" \
  "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='generation_jobs' AND column_name='watermark_id'" \
  "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='generation_jobs' AND column_name='safety_result'" \
  "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='generation_jobs' AND column_name='seed'" \
  "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='generation_jobs' AND column_name='model_version'" \
  "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='generation_jobs' AND column_name='user_id'" \
  "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='tracks' AND column_name='origin'" \
  "SELECT COUNT(*) FROM pg_trigger WHERE tgname='trg_credit_no_update'" \
  "SELECT COUNT(*) FROM pg_trigger WHERE tgname='trg_provenance_no_update'" \
  "SELECT COUNT(*) FROM pg_trigger WHERE tgname='trg_manifests_no_update'" ; do
  case "$obj" in
    SELECT\ to_regclass*) want="t" ;;
    *) want="1" ;;
  esac
  got="$(psql_q "$obj;" | tr -d ' \r\n')"
  assert_eq "T22 schema: $obj" "$want" "$got"
done
avibe_pol="$(psql_q "SELECT allows_standalone_streaming FROM ai_provider_policies WHERE provider='AVIBE';" | tr -d ' \r\n')"
assert_eq "T22 AVIBE policy seeded" "t" "$avibe_pol"
# Fresh partners keep guard strikes isolated (3rd strike suspends 24h).
T22_EMAIL="e2e-t22-$STAMP@example.com"
code="$(register_partner "$T22_EMAIL" "E2E-T22")"
assert_status "T22 register guard partner" "201" "$code"
T22_PID="$(jget "data.partner.id")"
code="$(api POST "/auth/login" "" "{\"email\":\"$T22_EMAIL\",\"password\":\"$PW\"}")"
assert_status "T22 login guard partner" "200" "$code"
T22_TOKEN="$(jget "data.tokens.accessToken")"
psql_q "UPDATE users SET email_verified_at=NOW() WHERE email='$T22_EMAIL';" >/dev/null
consent_all_required "$T22_TOKEN" >/dev/null
code="$(api POST "/partner/generations" "$T22_TOKEN" '{"prompt":"BTS 스타일로 불러줘"}')"
assert_status "T22 ko style imitation -> 400" "400" "$code"
code="$(api POST "/partner/generations" "$T22_TOKEN" '{"prompt":"a ballad in the style of Blackpink"}')"
assert_status "T22 en style imitation -> 400" "400" "$code"
t22_strikes="$(psql_q "SELECT COUNT(*) FROM generation_violations WHERE partner_id='$T22_PID'::uuid;" | tr -d ' \r\n')"
assert_eq "T22 strike rows recorded" "2" "$t22_strikes"
T22B_EMAIL="e2e-t22b-$STAMP@example.com"
code="$(register_partner "$T22B_EMAIL" "E2E-T22B")"
assert_status "T22 register guard partner B" "201" "$code"
code="$(api POST "/auth/login" "" "{\"email\":\"$T22B_EMAIL\",\"password\":\"$PW\"}")"
assert_status "T22 login guard partner B" "200" "$code"
T22B_TOKEN="$(jget "data.tokens.accessToken")"
psql_q "UPDATE users SET email_verified_at=NOW() WHERE email='$T22B_EMAIL';" >/dev/null
consent_all_required "$T22B_TOKEN" >/dev/null
code="$(api POST "/partner/generations" "$T22B_TOKEN" '{"prompt":"あの歌手っぽく歌って"}')"
assert_status "T22 ja style imitation -> 400" "400" "$code"
code="$(api POST "/partner/generations" "$T22B_TOKEN" '{"prompt":"เพลงเลียนแบบเสียงนักร้อง"}')"
assert_status "T22 th voice mimicry -> 400" "400" "$code"
# Seed/modelVersion pins persist and read back.
code="$(api POST "/partner/generations" "$T22_TOKEN" '{"prompt":"calm guitar loop","params":{"seed":42,"modelVersion":"ace-step-v1.2"}}')"
assert_status "T22 submit with pins -> 201" "201" "$code"
T22_JOB="$(jget "data.id")"
code="$(api GET "/partner/generations/$T22_JOB" "$T22_TOKEN" "")"
assert_status "T22 get pinned job -> 200" "200" "$code"
assert_contains "T22 seed persisted" '"seed":42' "$(cat "$BODY")"
assert_contains "T22 modelVersion persisted" '"modelVersion":"ace-step-v1.2' "$(cat "$BODY")"
code="$(api POST "/partner/generations" "$T22_TOKEN" '{"prompt":"calm guitar loop","params":{"seed":-1}}')"
assert_status "T22 negative seed -> 400" "400" "$code"
# AVIBE self-declaration without provenance is refused at pre-check.
SHA_AVIBE="$(rand_hex 32)"
code="$(api POST "/partner/pre-check" "$PA_TOKEN" "{\"provider\":\"AVIBE\",\"audioSha256\":\"$SHA_AVIBE\",\"fileName\":\"avibe-demo.wav\",\"generatedAt\":\"$GEN_OK\",\"requiresActiveSub\":true}")"
assert_status "T22 AVIBE self-declared pre-check -> 403" "403" "$code"
assert_contains "T22 AVIBE gate message" "similarity and watermark" "$(cat "$BODY")"
origin_def="$(psql_q "SELECT column_default FROM information_schema.columns WHERE table_schema='public' AND table_name='tracks' AND column_name='origin';" | tr -d ' \r\n')"
assert_contains "T22 tracks.origin default" "EXTERNAL_AI" "$origin_def"

section "T23 studio track edit + withdraw (PATCH/DELETE /partner/tracks/:id)"
# Fresh partner C: PB is SUSPENDED by T10, PA owns shared fixtures.
T23C_EMAIL="e2e-t23c-$STAMP@example.com"
code="$(register_partner "$T23C_EMAIL" "E2E-T23C-Music")"
assert_status "T23 register partnerC" "201" "$code"
T23C_USER_ID="$(jget "data.user.id")"
T23C_PARTNER_ID="$(jget "data.partner.id")"
auth_cooldown
code="$(api POST "/auth/login" "" "{\"email\":\"$T23C_EMAIL\",\"password\":\"$PW\"}")"
assert_status "T23 login partnerC" "200" "$code"
T23C_TOKEN="$(jget "data.tokens.accessToken")"
consented="$(consent_all_required "$T23C_TOKEN")"
if [ "$consented" -ge 1 ] 2>/dev/null; then pass "T23 consented $consented required terms"; else fail "T23 consent bootstrap consented=$consented"; fi
T23_SFX="$(printf '%s' "$STAMP" | tr -d '-' | tail -c 6)"
T23_TID="$(psql_q "INSERT INTO tracks (partner_id,title,short_id,slug,genre,mood_tags,original_object_key,ai_provider,ai_generated,status,play_count) VALUES ('$T23C_PARTNER_ID'::uuid,'E2E T23 Edit Me','W${T23_SFX}1','e2e-t23-edit-me','electronic','{focus}','staging/t23/1.wav','SUNO',TRUE,'READY',0) RETURNING id::text;" | tr -d ' \r\n')"
# PATCH happy path + normalization (trim, case-insensitive dedupe).
code="$(api PATCH "/partner/tracks/$T23_TID" "$T23C_TOKEN" '{"genre":"ambient","moodTags":["chill"," night ","CHILL"],"lyrics":"la la","isPromptPublic":true}')"
assert_status "T23 patch own -> 200" "200" "$code"
assert_contains "T23 genre updated" '"genre":"ambient"' "$(cat "$BODY")"
assert_contains "T23 moods normalized" '"moodTags":["chill","night"]' "$(cat "$BODY")"
assert_contains "T23 prompt flag" '"isPromptPublic":true' "$(cat "$BODY")"
# PATCH validation bounds (genre 40 / mood 32 / moods 8 / lyrics 10000).
G41="$(python3 -c "print('g'*41)")"
code="$(api PATCH "/partner/tracks/$T23_TID" "$T23C_TOKEN" "{\"genre\":\"$G41\"}")"
assert_status "T23 patch genre 41 -> 400" "400" "$code"
M33="$(python3 -c "print('m'*33)")"
code="$(api PATCH "/partner/tracks/$T23_TID" "$T23C_TOKEN" "{\"moodTags\":[\"$M33\"]}")"
assert_status "T23 patch mood 33 -> 400" "400" "$code"
code="$(api PATCH "/partner/tracks/$T23_TID" "$T23C_TOKEN" '{"moodTags":["a","b","c","d","e","f","g","h","i"]}')"
assert_status "T23 patch 9 moods -> 400" "400" "$code"
L10001="$(python3 -c "print('l'*10001)")"
code="$(api PATCH "/partner/tracks/$T23_TID" "$T23C_TOKEN" "{\"lyrics\":\"$L10001\"}")"
assert_status "T23 patch lyrics 10001 -> 400" "400" "$code"
# PATCH guards: foreign 403, missing 404, malformed 400, guest 401.
code="$(api PATCH "/partner/tracks/$T14_T1" "$T23C_TOKEN" '{"genre":"x"}')"
assert_status "T23 patch foreign -> 403" "403" "$code"
code="$(api PATCH "/partner/tracks/00000000-0000-0000-0000-000000000000" "$T23C_TOKEN" '{"genre":"x"}')"
assert_status "T23 patch missing -> 404" "404" "$code"
code="$(api PATCH "/partner/tracks/not-a-uuid" "$T23C_TOKEN" '{"genre":"x"}')"
assert_status "T23 patch malformed -> 400" "400" "$code"
code="$(api PATCH "/partner/tracks/$T23_TID" "" '{"genre":"x"}')"
assert_status "T23 patch guest -> 401" "401" "$code"
# DELETE guards before the destructive step.
code="$(api DELETE "/partner/tracks/$T14_T1" "$T23C_TOKEN" "")"
assert_status "T23 delete foreign -> 403" "403" "$code"
code="$(api DELETE "/partner/tracks/00000000-0000-0000-0000-000000000000" "$T23C_TOKEN" "")"
assert_status "T23 delete missing -> 404" "404" "$code"
code="$(api DELETE "/partner/tracks/$T23_TID" "" "")"
assert_status "T23 delete guest -> 401" "401" "$code"
# DELETE happy path + idempotency + post-withdraw edit block.
code="$(api DELETE "/partner/tracks/$T23_TID" "$T23C_TOKEN" "")"
assert_status "T23 delete own -> 200" "200" "$code"
assert_contains "T23 delete flag" '"deleted":true' "$(cat "$BODY")"
T23_STATUS="$(psql_q "SELECT status FROM tracks WHERE id='$T23_TID'::uuid;" | tr -d ' \r\n')"
assert_contains "T23 status TAKEN_DOWN" "TAKEN_DOWN" "$T23_STATUS"
code="$(api DELETE "/partner/tracks/$T23_TID" "$T23C_TOKEN" "")"
assert_status "T23 delete again -> 200 idempotent" "200" "$code"
code="$(api PATCH "/partner/tracks/$T23_TID" "$T23C_TOKEN" '{"genre":"x"}')"
assert_status "T23 patch withdrawn -> 403" "403" "$code"
assert_contains "T23 withdrawn code" "ERR_NOT_STREAMABLE" "$(cat "$BODY")"

section "Summary"
qdepth_final="$(redis_q LLEN transcode:queue 2>/dev/null | tr -d '\r\n')"
info "final redis transcode:queue depth=$qdepth_final"
printf '\nE2E result: %sPASS=%d%s %sFAIL=%d%s SKIP=%d\n' "$c_green" "$PASS_COUNT" "$c_reset" "$c_red" "$FAIL_COUNT" "$c_reset" "$SKIP_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
  printf 'E2E FAILED\n' >&2
  exit 1
fi
printf 'E2E PASSED\n'






