#!/usr/bin/env bash
set -euo pipefail

# End-to-end certification: public tournament registration -> organizer approval
# -> team roster -> match squad -> Playing XI. Runs only against disposable CI DB.
BASE_URL="${BASE_URL:-http://localhost:8080/api}"
EMAIL="${EMAIL:?EMAIL is required}"
PASSWORD="${PASSWORD:?PASSWORD is required}"
EXISTING_TEAM_ID="${EXISTING_TEAM_ID:?EXISTING_TEAM_ID is required}"
PGHOST="${PGHOST:-localhost}"
PGPORT="${PGPORT:-5432}"
PGUSER="${PGUSER:-cricket_app}"
PGPASSWORD="${PGPASSWORD:?PGPASSWORD is required}"
PGDATABASE="${PGDATABASE:-cricket}"
RUN_KEY="${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}"

COOKIE_JAR="$(mktemp)"
TMP_DIR="$(mktemp -d)"
trap 'rm -f "$COOKIE_JAR"; rm -rf "$TMP_DIR"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
status_request() {
  local expected="$1"; shift
  local response="$TMP_DIR/response.json"
  local status
  status="$(curl -sS -b "$COOKIE_JAR" -c "$COOKIE_JAR" -o "$response" -w '%{http_code}' "$@")"
  if [[ "$status" != "$expected" ]]; then
    echo "Expected HTTP $expected, got $status: $*" >&2
    cat "$response" >&2
    return 1
  fi
  cat "$response"
}
csrf() {
  curl -fsS -b "$COOKIE_JAR" -c "$COOKIE_JAR" "$BASE_URL/auth/csrf" >/dev/null
  CSRF_TOKEN="$(awk '$6 == "XSRF-TOKEN" { value=$7 } END { print value }' "$COOKIE_JAR")"
  [[ -n "$CSRF_TOKEN" ]] || fail "CSRF token missing"
}

csrf
LOGIN_STATUS="$(curl -sS -b "$COOKIE_JAR" -c "$COOKIE_JAR" -o "$TMP_DIR/login.json" -w '%{http_code}' \
  -X POST "$BASE_URL/auth/login" -H 'Content-Type: application/json' -H "X-XSRF-TOKEN: $CSRF_TOKEN" \
  --data "$(jq -nc --arg email "$EMAIL" --arg password "$PASSWORD" '{email:$email,password:$password}')")"
[[ "$LOGIN_STATUS" == "200" ]] || { cat "$TMP_DIR/login.json" >&2; fail "organizer login failed: HTTP $LOGIN_STATUS"; }
TOKEN="$(awk '$6 == "CRICPULSE_ACCESS" { value=$7 } END { print value }' "$COOKIE_JAR")"
[[ -n "$TOKEN" ]] || fail "access cookie missing"
AUTH=(-H "Authorization: Bearer $TOKEN")
api() { curl -sS --fail-with-body "${AUTH[@]}" -H 'Content-Type: application/json' "$@"; }

SUFFIX="$(date +%s)-$RANDOM"
TOURNAMENT="$(api -X POST "$BASE_URL/tournaments" --data "$(jq -nc --arg n "Registration Squad E2E $SUFFIX" '{name:$n,format:"T20",overs:20,location:"CI",startDate:null}')")"
TOURNAMENT_ID="$(jq -r '.id // empty' <<<"$TOURNAMENT")"
[[ -n "$TOURNAMENT_ID" ]] || fail "tournament creation returned no id"

api -X PATCH "$BASE_URL/tournaments/$TOURNAMENT_ID/registration" --data '{"open":true,"deadline":null}' >/dev/null

REGISTRATION_PAYLOAD="$(jq -nc --arg team "Registration XI $SUFFIX" --arg email "$EMAIL" \
  --arg p1 "Registered Player One $SUFFIX" --arg p2 "Registered Player Two $SUFFIX" \
  '{teamName:$team,city:"CI",contactName:"CI Organizer",contactEmail:$email,contactPhone:"9000000000",players:[{fullName:$p1,jerseyNumber:71,battingStyle:"RIGHT_HAND",bowlingStyle:"FAST"},{fullName:$p2,jerseyNumber:72,battingStyle:"LEFT_HAND",bowlingStyle:"OFF_SPIN"}]}')"
REGISTRATION="$(status_request 201 -X POST "$BASE_URL/public/tournaments/$TOURNAMENT_ID/registrations" -H 'Content-Type: application/json' --data "$REGISTRATION_PAYLOAD")"
REGISTRATION_ID="$(jq -r '.id // empty' <<<"$REGISTRATION")"
[[ -n "$REGISTRATION_ID" ]] || fail "public registration returned no id"

csrf
# Re-login after CSRF refresh because login rotates the session's CSRF token.
LOGIN_STATUS="$(curl -sS -b "$COOKIE_JAR" -c "$COOKIE_JAR" -o "$TMP_DIR/login.json" -w '%{http_code}' \
  -X POST "$BASE_URL/auth/login" -H 'Content-Type: application/json' -H "X-XSRF-TOKEN: $CSRF_TOKEN" \
  --data "$(jq -nc --arg email "$EMAIL" --arg password "$PASSWORD" '{email:$email,password:$password}')")"
[[ "$LOGIN_STATUS" == "200" ]] || fail "organizer re-login failed"
TOKEN="$(awk '$6 == "CRICPULSE_ACCESS" { value=$7 } END { print value }' "$COOKIE_JAR")"
AUTH=(-H "Authorization: Bearer $TOKEN")

# Race two organizer approvals against the same pending registration.
# The registration row lock must serialize them: exactly one 200 and one 409.
for attempt in A B; do
  (
    curl -sS -b "$COOKIE_JAR" -c "$COOKIE_JAR" -o "$TMP_DIR/review-$attempt.json" -w '%{http_code}' \
      -X PATCH "$BASE_URL/tournaments/$TOURNAMENT_ID/registrations/$REGISTRATION_ID" \
      "${AUTH[@]}" -H 'Content-Type: application/json' --data '{"status":"APPROVED","note":"CI concurrent approval"}' \
      > "$TMP_DIR/review-$attempt.status"
  ) &
  eval "REVIEW_PID_$attempt=$!"
done
wait "$REVIEW_PID_A"
wait "$REVIEW_PID_B"
STATUS_A="$(cat "$TMP_DIR/review-A.status")"
STATUS_B="$(cat "$TMP_DIR/review-B.status")"
if [[ "$STATUS_A" == "200" && "$STATUS_B" == "409" ]]; then
  APPROVED="$(cat "$TMP_DIR/review-A.json")"
elif [[ "$STATUS_B" == "200" && "$STATUS_A" == "409" ]]; then
  APPROVED="$(cat "$TMP_DIR/review-B.json")"
else
  fail "concurrent approvals must produce exactly one 200 and one 409 (got $STATUS_A and $STATUS_B)"
fi
TEAM_ID="$(jq -r '.teamId // empty' <<<"$APPROVED")"
[[ -n "$TEAM_ID" ]] || fail "approval did not return created team id"
[[ "$(jq -r '.status' <<<"$APPROVED")" == "APPROVED" ]] || fail "registration status is not APPROVED"

MATCH="$(api -X POST "$BASE_URL/matches" --data "$(jq -nc --arg n "Registration Squad Match $SUFFIX" --arg a "$EXISTING_TEAM_ID" --arg b "$TEAM_ID" '{name:$n,teamAId:$a,teamBId:$b,format:"T20",totalOvers:20}')")"
MATCH_ID="$(jq -r '.id // empty' <<<"$MATCH")"
[[ -n "$MATCH_ID" ]] || fail "match creation returned no id"

SQUAD="$(api "$BASE_URL/matches/$MATCH_ID/teams/$TEAM_ID/members")"
[[ "$(jq 'length' <<<"$SQUAD")" == "2" ]] || fail "match squad should contain exactly 2 registered players"
PLAYER_ONE_ID="$(jq -r '.[] | select(.fullName | startswith("Registered Player One")) | .playerId' <<<"$SQUAD")"
PLAYER_TWO_ID="$(jq -r '.[] | select(.fullName | startswith("Registered Player Two")) | .playerId' <<<"$SQUAD")"
[[ -n "$PLAYER_ONE_ID" && "$PLAYER_ONE_ID" != "null" && -n "$PLAYER_TWO_ID" && "$PLAYER_TWO_ID" != "null" ]] || fail "registered players missing from match squad"

for player_id in "$PLAYER_ONE_ID" "$PLAYER_TWO_ID"; do
  api -X POST "$BASE_URL/matches/$MATCH_ID/playing-xi" \
    --data "$(jq -nc --arg team "$TEAM_ID" --arg player "$player_id" '{teamId:$team,playerId:$player,captain:false,viceCaptain:false,wicketKeeper:false}')" >/dev/null
done
XI="$(api "$BASE_URL/matches/$MATCH_ID/playing-xi")"
[[ "$(jq --arg team "$TEAM_ID" '[.[] | select(.teamId==$team)] | length' <<<"$XI")" == "2" ]] || fail "both registered players were not persisted in Playing XI"

DB_ROSTER="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM team_members tm JOIN players p ON p.id=tm.player_id JOIN users u ON u.id=p.user_id WHERE tm.team_id='$TEAM_ID' AND ((u.full_name='Registered Player One $SUFFIX' AND p.jersey_number=71 AND p.batting_style='RIGHT_HAND' AND p.bowling_style='FAST') OR (u.full_name='Registered Player Two $SUFFIX' AND p.jersey_number=72 AND p.batting_style='LEFT_HAND' AND p.bowling_style='OFF_SPIN'))")"
[[ "$DB_ROSTER" == "2" ]] || fail "database roster did not preserve jersey/batting/bowling data (found $DB_ROSTER)"

echo "PASS: public registration -> approval -> team roster -> match squad -> Playing XI"
echo "PASS: duplicate approval rejected with HTTP 409"
echo "PASS: jersey numbers and batting/bowling styles persisted"
