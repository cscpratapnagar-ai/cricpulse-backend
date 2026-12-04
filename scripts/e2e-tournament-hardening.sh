#!/usr/bin/env bash
set -euo pipefail

# Tournament fixture-generation regression.
# Uses an existing DRAFT tournament owned by the supplied user. The first
# generation call must create the complete graph; the second must be idempotent.
# Unsafe lifecycle/scheduling requests are rejected without mutation.

BASE_URL="${BASE_URL:-http://localhost:8080/api}"
SECONDARY_BASE_URL="${SECONDARY_BASE_URL:-$BASE_URL}"
EMAIL="${EMAIL:-}"
PASSWORD="${PASSWORD:-}"
TOURNAMENT_ID="${TOURNAMENT_ID:-}"

command -v curl >/dev/null || { echo "ERROR: curl is required" >&2; exit 1; }
command -v jq >/dev/null || { echo "ERROR: jq is required" >&2; exit 1; }

if [[ -z "$EMAIL" || -z "$PASSWORD" || -z "$TOURNAMENT_ID" ]]; then
  echo "Usage: BASE_URL=... EMAIL=... PASSWORD=... TOURNAMENT_ID=... $0" >&2
  exit 2
fi

login_payload="$(jq -cn --arg email "$EMAIL" --arg password "$PASSWORD" '{email:$email,password:$password}')"
COOKIE_JAR="$(mktemp)"
curl -fsS -b "$COOKIE_JAR" -c "$COOKIE_JAR" "$BASE_URL/auth/csrf" >/dev/null
CSRF_TOKEN="$(awk '$6 == "XSRF-TOKEN" { value=$7 } END { print value }' "$COOKIE_JAR")"
[[ -n "$CSRF_TOKEN" ]] || { echo "ERROR: CSRF cookie missing" >&2; exit 1; }
LOGIN_STATUS="$(curl -sS -b "$COOKIE_JAR" -c "$COOKIE_JAR" -o /tmp/cricpulse-tournament-hardening-login.json -w '%{http_code}' -X POST "$BASE_URL/auth/login" -H 'Content-Type: application/json' -H "X-XSRF-TOKEN: $CSRF_TOKEN" --data "$login_payload")"
[[ "$LOGIN_STATUS" == "200" ]] || { echo "ERROR: login HTTP $LOGIN_STATUS" >&2; cat /tmp/cricpulse-tournament-hardening-login.json >&2; exit 1; }
TOKEN="$(awk '$6 == "CRICPULSE_ACCESS" { value=$7 } END { print value }' "$COOKIE_JAR")"
[[ -n "$TOKEN" ]] || { echo "ERROR: HttpOnly access cookie missing" >&2; exit 1; }

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"; rm -f "$COOKIE_JAR"' EXIT

expect_status() {
  local expected="$1" method="$2" url="$3" body="${4:-}" output="$TMP_DIR/response.json" status
  if [[ -n "$body" ]]; then
    status="$(curl -sS -o "$output" -w '%{http_code}' -X "$method" "$url" \
      -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' --data "$body")"
  else
    status="$(curl -sS -o "$output" -w '%{http_code}' -X "$method" "$url" \
      -H "Authorization: Bearer $TOKEN" -H 'Accept: application/json')"
  fi
  if [[ "$status" != "$expected" ]]; then
    echo "ERROR: expected HTTP $expected, got $status for $method $url" >&2
    cat "$output" >&2
    exit 1
  fi
  echo "    HTTP $status as expected"
}

echo "[1/7] Verify tournament ownership and current state"
tournament="$(curl -fsS "$BASE_URL/tournaments/$TOURNAMENT_ID" -H "Authorization: Bearer $TOKEN")"
status="$(jq -r '.status // empty' <<<"$tournament")"
[[ "$status" == "DRAFT" ]] || { echo "ERROR: fixture generation regression requires DRAFT status, got $status" >&2; exit 1; }
echo "    status=$status"

echo "[2/7] Verify registered teams and current fixtures"
teams="$(curl -fsS "$BASE_URL/tournaments/$TOURNAMENT_ID/teams" -H "Authorization: Bearer $TOKEN")"
team_count="$(jq 'length' <<<"$teams")"
fixtures_before="$(curl -fsS "$BASE_URL/tournaments/$TOURNAMENT_ID/fixtures" -H "Authorization: Bearer $TOKEN")"
fixture_count_before="$(jq 'length' <<<"$fixtures_before")"
(( team_count >= 2 )) || { echo "ERROR: tournament needs at least 2 registered teams" >&2; exit 1; }
[[ "$fixture_count_before" -eq 0 ]] || { echo "ERROR: fixture generation regression requires an empty fixture set, got $fixture_count_before" >&2; exit 1; }
echo "    teams=$team_count fixtures_before=$fixture_count_before"

echo "[3/7] Generate fixtures once"
# Fire two independent requests concurrently. The tournament row lock must
# serialize them so the combined generated count is exactly the round-robin total.
curl -fsS -X POST "$BASE_URL/tournaments/$TOURNAMENT_ID/fixtures/generate" \
  -H "Authorization: Bearer $TOKEN" -H 'Accept: application/json' > "$TMP_DIR/generate-a.json" &
pid_a=$!
curl -fsS -X POST "$SECONDARY_BASE_URL/tournaments/$TOURNAMENT_ID/fixtures/generate" \
  -H "Authorization: Bearer $TOKEN" -H 'Accept: application/json' > "$TMP_DIR/generate-b.json" &
pid_b=$!
wait "$pid_a"
wait "$pid_b"
generate_a="$(cat "$TMP_DIR/generate-a.json")"
generate_b="$(cat "$TMP_DIR/generate-b.json")"
generated_a="$(jq -r '.generated // -1' <<<"$generate_a")"
generated_b="$(jq -r '.generated // -1' <<<"$generate_b")"
skipped_a="$(jq -r '.skipped // -1' <<<"$generate_a")"
skipped_b="$(jq -r '.skipped // -1' <<<"$generate_b")"
total_a="$(jq -r '.total // .totalPairs // -1' <<<"$generate_a")"
total_b="$(jq -r '.total // .totalPairs // -1' <<<"$generate_b")"
expected_total=$((team_count * (team_count - 1) / 2))
[[ "$generated_a" =~ ^[0-9]+$ && "$generated_b" =~ ^[0-9]+$ ]] || { echo "ERROR: concurrent generation response missing counters" >&2; exit 1; }
[[ $((generated_a + generated_b)) -eq "$expected_total" ]] || {
  echo "ERROR: concurrent requests generated $((generated_a + generated_b)) fixtures; expected exactly $expected_total" >&2
  exit 1
}
[[ $((skipped_a + skipped_b)) -eq "$expected_total" ]] || { echo "ERROR: concurrent skip counters do not account for all pairs" >&2; exit 1; }
[[ "$total_a" -eq "$expected_total" && "$total_b" -eq "$expected_total" ]] || { echo "ERROR: concurrent response totals do not match expected $expected_total" >&2; exit 1; }
# Keep the response containing the created fixture IDs for the downstream checks.
if (( generated_a > 0 )); then generate1="$generate_a"; generated1="$generated_a"; skipped1="$skipped_a"; total1="$total_a"
else generate1="$generate_b"; generated1="$generated_b"; skipped1="$skipped_b"; total1="$total_b"; fi
fixture_count_after_first="$(jq 'length' <<<"$(curl -fsS "$BASE_URL/tournaments/$TOURNAMENT_ID/fixtures" -H "Authorization: Bearer $TOKEN")")"
[[ "$fixture_count_after_first" -eq "$expected_total" ]] || { echo "ERROR: expected $expected_total unique fixtures after concurrent generation, got $fixture_count_after_first" >&2; exit 1; }
FIXTURE_ID="$(jq -r '.fixtures[0].matchId // empty' <<<"$generate1")"
FIXTURE_B_ID="$(jq -r '.fixtures[1].matchId // empty' <<<"$generate1")"
[[ -n "$FIXTURE_ID" && -n "$FIXTURE_B_ID" ]] || { echo "ERROR: generated response did not include fixture identifiers" >&2; exit 1; }
if [[ -n "${GITHUB_ENV:-}" ]]; then
  printf 'E2E_FIXTURE_A_ID=%s\nE2E_FIXTURE_B_ID=%s\n' "$FIXTURE_ID" "$FIXTURE_B_ID" >> "$GITHUB_ENV"
fi
echo "    concurrent_generated=$((generated_a + generated_b)) concurrent_skipped=$((skipped_a + skipped_b)) total=$total1 fixtures=$fixture_count_after_first"


echo "[4/8] Reject reverse-order duplicate team pair"
FIRST_FIXTURE="$(jq -c '.fixtures[0]' <<<"$generate1")"
TEAM_A="$(jq -r '.teamAId' <<<"$FIRST_FIXTURE")"
TEAM_B="$(jq -r '.teamBId' <<<"$FIRST_FIXTURE")"
REVERSE_MATCH="$(curl -fsS -X POST "$BASE_URL/matches" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  --data "$(jq -cn --arg a "$TEAM_B" --arg b "$TEAM_A" '{name:"CI reverse duplicate fixture",teamAId:$a,teamBId:$b,format:"T20",totalOvers:20,scheduledAt:null}')")"
REVERSE_MATCH_ID="$(jq -r '.id // empty' <<<"$REVERSE_MATCH")"
[[ -n "$REVERSE_MATCH_ID" ]] || { echo "ERROR: could not create reverse-order match for duplicate test" >&2; exit 1; }
expect_status 409 POST "$BASE_URL/tournaments/$TOURNAMENT_ID/matches/$REVERSE_MATCH_ID?stage=LEAGUE"
fixture_count_after_reverse="$(jq 'length' <<<"$(curl -fsS "$BASE_URL/tournaments/$TOURNAMENT_ID/fixtures" -H "Authorization: Bearer $TOKEN")")"
[[ "$fixture_count_after_reverse" -eq "$expected_total" ]] || { echo "ERROR: reverse duplicate changed fixture count to $fixture_count_after_reverse" >&2; exit 1; }

echo "[5/8] Generate fixtures a second time and require idempotency"
generate2="$(curl -fsS -X POST "$BASE_URL/tournaments/$TOURNAMENT_ID/fixtures/generate" -H "Authorization: Bearer $TOKEN" -H 'Accept: application/json')"
generated2="$(jq -r '.generated // -1' <<<"$generate2")"
skipped2="$(jq -r '.skipped // -1' <<<"$generate2")"
total2="$(jq -r '.total // .totalPairs // -1' <<<"$generate2")"
fixture_count_after_second="$(jq 'length' <<<"$(curl -fsS "$BASE_URL/tournaments/$TOURNAMENT_ID/fixtures" -H "Authorization: Bearer $TOKEN")")"
[[ "$generated2" == "0" ]] || { echo "ERROR: second generation created $generated2 new fixtures" >&2; exit 1; }
[[ "$skipped2" -eq "$expected_total" ]] || { echo "ERROR: second generation skipped $skipped2 pairs; expected $expected_total" >&2; exit 1; }
[[ "$total2" -eq "$expected_total" ]] || { echo "ERROR: second generation total $total2; expected $expected_total" >&2; exit 1; }
[[ "$fixture_count_after_second" -eq "$fixture_count_after_first" ]] || { echo "ERROR: fixture count changed from $fixture_count_after_first to $fixture_count_after_second" >&2; exit 1; }
echo "    generated=$generated2 skipped=$skipped2 total=$total2 fixtures=$fixture_count_after_second"

echo "[6/8] Reject unsupported fixture stage"
TEAM_ID="$(jq -r '.[0].id // empty' <<<"$teams")"
[[ -n "$TEAM_ID" ]] || { echo "ERROR: team identifier missing" >&2; exit 1; }
expect_status 400 POST "$BASE_URL/tournaments/$TOURNAMENT_ID/matches/$FIXTURE_ID?stage=INVALID_STAGE"

echo "[7/8] Reject duplicate team registration and past scheduling"
expect_status 409 POST "$BASE_URL/tournaments/$TOURNAMENT_ID/teams/$TEAM_ID"
PAST_TIME="$(date -u -d '10 minutes ago' '+%Y-%m-%dT%H:%M:%SZ')"
expect_status 400 POST "$BASE_URL/tournaments/$TOURNAMENT_ID/fixtures/$FIXTURE_ID/schedule" "$(jq -cn --arg t "$PAST_TIME" '{scheduledAt:$t}')"

echo "[8/8] Verify points table and qualification response contracts"
points="$(curl -fsS "$BASE_URL/tournaments/$TOURNAMENT_ID/points-table" -H "Authorization: Bearer $TOKEN")"
point_rows="$(jq 'length' <<<"$points")"
(( point_rows >= 1 )) || { echo "ERROR: points table returned no teams" >&2; exit 1; }
jq -e 'all(.[]; (.noResults | type) == "number")' <<<"$points" >/dev/null || {
  echo "ERROR: standings rows must expose a numeric noResults count" >&2; exit 1;
}
qualification="$(curl -fsS "$BASE_URL/tournaments/$TOURNAMENT_ID/qualification" -H "Authorization: Bearer $TOKEN")"
if (( team_count < 4 )); then
  jq -e '.eligible == false and (.qualifiers | length) == 0' <<<"$qualification" >/dev/null || {
    echo "ERROR: qualification should be unavailable with fewer than four teams" >&2; exit 1;
  }
else
  jq -e '.eligible == true and (.qualifiers | length) == 2' <<<"$qualification" >/dev/null || {
    echo "ERROR: top-four qualification preview must expose two playoff pairings" >&2; exit 1;
  }
fi
echo "    point_rows=$point_rows qualification_eligible=$(jq -r '.eligible' <<<"$qualification")"

echo
echo "=== TOURNAMENT FIXTURE IDEMPOTENCY E2E PASSED ==="
echo "Fixture generation is idempotent for all registered unordered team pairs."
