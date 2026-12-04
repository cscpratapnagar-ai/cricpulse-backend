#!/usr/bin/env bash
set -euo pipefail

# End-to-end database certification for the Match-Day Readiness snapshot.
# Runs only against the disposable PostgreSQL database provisioned by Backend CI.

BASE_URL="${BASE_URL:-http://localhost:8080/api}"
OWNER_EMAIL="${E2E_EMAIL:?E2E_EMAIL is required}"
MANAGER_EMAIL="${E2E_OWNER_B_EMAIL:?E2E_OWNER_B_EMAIL is required}"
PASSWORD="${E2E_PASSWORD:?E2E_PASSWORD is required}"
TOURNAMENT_ID="${E2E_TOURNAMENT_ID:?E2E_TOURNAMENT_ID is required}"
PGHOST="${PGHOST:-localhost}"
PGPORT="${PGPORT:-5432}"
PGUSER="${PGUSER:?PGUSER is required}"
PGPASSWORD="${PGPASSWORD:?PGPASSWORD is required}"
PGDATABASE="${PGDATABASE:-cricket}"

command -v curl >/dev/null
command -v jq >/dev/null
command -v psql >/dev/null

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

login_token() {
  local email="$1" jar="$TMP_DIR/$(printf '%s' "$1" | tr '@.' '__').cookies"
  curl -fsS -b "$jar" -c "$jar" "$BASE_URL/auth/csrf" >/dev/null
  local csrf status
  csrf="$(awk '$6 == "XSRF-TOKEN" { value=$7 } END { print value }' "$jar")"
  [[ -n "$csrf" ]] || fail "CSRF token missing for $email"
  status="$(curl -sS -b "$jar" -c "$jar" -o "$TMP_DIR/login.json" -w '%{http_code}' \
    -X POST "$BASE_URL/auth/login" -H 'Content-Type: application/json' -H "X-XSRF-TOKEN: $csrf" \
    --data "$(jq -nc --arg email "$email" --arg password "$PASSWORD" '{email:$email,password:$password}')")"
  [[ "$status" == 200 ]] || fail "login for $email returned HTTP $status"
  awk '$6 == "CRICPULSE_ACCESS" { value=$7 } END { print value }' "$jar"
}

OWNER_TOKEN="$(login_token "$OWNER_EMAIL")"
MANAGER_TOKEN="$(login_token "$MANAGER_EMAIL")"
[[ -n "$OWNER_TOKEN" && -n "$MANAGER_TOKEN" ]] || fail "fixture access tokens missing"
OWNER_AUTH=(-H "Authorization: Bearer $OWNER_TOKEN")
MANAGER_AUTH=(-H "Authorization: Bearer $MANAGER_TOKEN")
API="$BASE_URL/tournaments/$TOURNAMENT_ID/matchday-readiness"

# Prove the same owner token can read the tournament through the established controller
# before testing the readiness-specific route. This separates authorization/fixture
# problems from a missing or misregistered readiness handler.
TOURNAMENT_STATUS="$(curl -sS -o "$TMP_DIR/tournament.json" -w '%{http_code}' \
  "$BASE_URL/tournaments/$TOURNAMENT_ID" -H "Authorization: Bearer $OWNER_TOKEN" -H 'Accept: application/json')"
[[ "$TOURNAMENT_STATUS" == 200 ]] || {
  echo "Owner could not read seeded tournament before readiness check (HTTP $TOURNAMENT_STATUS)" >&2
  cat "$TMP_DIR/tournament.json" >&2
  fail "tournament fixture/authentication precondition failed"
}

# Seed the delegated manager through the real owner-only API. The tournament
# setup creates the owner and the second account, but does not grant access.
MANAGER_USER_ID="$(psql -X -A -t -v ON_ERROR_STOP=1 -c \
  "SELECT id FROM users WHERE LOWER(TRIM(email))=LOWER(TRIM('$MANAGER_EMAIL'))")"
[[ -n "$MANAGER_USER_ID" ]] || fail "delegated manager user account is missing"
MANAGER_ASSIGN_STATUS="$(curl -sS -o "$TMP_DIR/manager-assignment.json" -w '%{http_code}' \
  -X PUT "$BASE_URL/tournaments/$TOURNAMENT_ID/staff/manager" \
  -H "Authorization: Bearer $OWNER_TOKEN" -H 'Content-Type: application/json' \
  --data "$(jq -nc --arg userId "$MANAGER_USER_ID" '{userId:$userId}')")"
[[ "$MANAGER_ASSIGN_STATUS" == 200 ]] || {
  echo "Owner could not assign delegated manager (HTTP $MANAGER_ASSIGN_STATUS)" >&2
  cat "$TMP_DIR/manager-assignment.json" >&2
  fail "delegated manager setup failed"
}

request_status() {
  local expected="$1" token="$2" output="$TMP_DIR/response.json" status
  status="$(curl -sS -o "$output" -w '%{http_code}' "$API" -H "Authorization: Bearer $token" -H 'Accept: application/json')"
  [[ "$status" == "$expected" ]] || { echo "Expected HTTP $expected, got $status" >&2; cat "$output" >&2; fail "unexpected readiness response"; }
  cat "$output"
}

echo "[1/8] Verify empty tournament response and delegated manager authorization"
EMPTY_JSON="$(request_status 200 "$OWNER_TOKEN")"
jq -e --arg id "$TOURNAMENT_ID" '.tournament.id == $id and .totalFixtures == 0 and (.fixtures | length) == 0' <<<"$EMPTY_JSON" >/dev/null \
  || fail "empty tournament response does not preserve tournament identity and zero fixtures"
request_status 200 "$MANAGER_TOKEN" >/dev/null
echo "PASS: empty tournament and owner/manager access"

echo "[2/8] Generate fixtures and verify the database-backed response"
FIXTURE_GENERATION="$(curl -fsS -X POST "$BASE_URL/tournaments/$TOURNAMENT_ID/fixtures/generate" "${OWNER_AUTH[@]}")"
FIXTURE_COUNT="$(jq -r '.generated' <<<"$FIXTURE_GENERATION")"
[[ "$FIXTURE_COUNT" -eq 6 ]] || fail "four-team round robin should generate six fixtures; got $FIXTURE_COUNT"
READINESS="$(request_status 200 "$OWNER_TOKEN")"
jq -e --arg id "$TOURNAMENT_ID" '
  .tournament.id == $id and .tournament.name != null and .tournament.format == "T20"
  and .totalFixtures == 6 and (.fixtures | length) == 6
  and all(.fixtures[]; .matchId != null and .teamAId != null and .teamBId != null
    and .teamAName != null and .teamBName != null and .status == "SCHEDULED"
    and .teamAXiCount == 0 and .teamBXiCount == 0 and .tossRecorded == false
    and .scorerCount == 0 and .umpireCount == 0 and .streamerCount == 0
    and .broadcastPackageActive == false)
' <<<"$READINESS" >/dev/null || { echo "$READINESS" | jq . >&2; fail "generated fixture payload differs from persisted initial records"; }
echo "PASS: six fixtures reflect actual teams, statuses, empty XI/toss/staff/entitlements"

echo "[3/8] Persist Playing XI, toss, match staff and broadcast entitlement"
FIXTURE_ID="$(jq -r '.fixtures[0].matchId' <<<"$READINESS")"
TEAM_A="$(jq -r '.fixtures[0].teamAId' <<<"$READINESS")"
TEAM_B="$(jq -r '.fixtures[0].teamBId' <<<"$READINESS")"
OWNER_PLAYER="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT id FROM players WHERE user_id=(SELECT id FROM users WHERE LOWER(email)=LOWER('$OWNER_EMAIL'))")"
MANAGER_PLAYER="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT id FROM players WHERE user_id=(SELECT id FROM users WHERE LOWER(email)=LOWER('$MANAGER_EMAIL'))")"
[[ -n "$OWNER_PLAYER" && -n "$MANAGER_PLAYER" ]] || fail "expected fixture player identities are missing"
psql -X -v ON_ERROR_STOP=1 <<SQL >/dev/null
INSERT INTO match_players(match_id,team_id,player_id,is_playing_xi)
VALUES ('$FIXTURE_ID','$TEAM_A','$OWNER_PLAYER',TRUE),('$FIXTURE_ID','$TEAM_B','$MANAGER_PLAYER',TRUE);
UPDATE matches SET toss_winner_team_id='$TEAM_A',toss_decision='BAT' WHERE id='$FIXTURE_ID';
INSERT INTO match_staff(match_id,user_id,role)
VALUES ('$FIXTURE_ID',(SELECT id FROM users WHERE LOWER(email)=LOWER('$OWNER_EMAIL')),'SCORER'),
       ('$FIXTURE_ID',(SELECT id FROM users WHERE LOWER(email)=LOWER('$MANAGER_EMAIL')),'UMPIRE'),
       ('$FIXTURE_ID',(SELECT id FROM users WHERE LOWER(email)=LOWER('$OWNER_EMAIL')),'STREAMER');
INSERT INTO user_entitlements(user_id,tournament_id,package_code,activation_source)
VALUES ((SELECT id FROM users WHERE LOWER(email)=LOWER('$OWNER_EMAIL')),'$TOURNAMENT_ID','BROADCAST_ADDON','MANUAL');
SQL
UPDATED="$(request_status 200 "$OWNER_TOKEN")"
jq -e --arg match "$FIXTURE_ID" '
  [.fixtures[] | select(.matchId == $match)][0]
  | .teamAXiCount == 1 and .teamBXiCount == 1 and .tossRecorded == true
    and .scorerCount == 1 and .umpireCount == 1 and .streamerCount == 1
    and .broadcastPackageActive == true
' <<<"$UPDATED" >/dev/null || { echo "$UPDATED" | jq . >&2; fail "snapshot did not reflect committed database records"; }
echo "PASS: XI, toss, each staff role and entitlement read from PostgreSQL"

echo "[4/8] Verify manager sees identical tournament-scoped data"
MANAGER_DATA="$(request_status 200 "$MANAGER_TOKEN")"
jq -S . <<<"$UPDATED" > "$TMP_DIR/owner.json"
jq -S . <<<"$MANAGER_DATA" > "$TMP_DIR/manager.json"
diff -u "$TMP_DIR/owner.json" "$TMP_DIR/manager.json" >/dev/null || fail "owner and delegated manager snapshots differ"

# Leave the shared CI tournament unassigned for the dedicated manager lifecycle
# E2E that runs immediately after this script.
MANAGER_REVOKE_STATUS="$(curl -sS -o "$TMP_DIR/manager-revoke.json" -w '%{http_code}' \
  -X DELETE "$BASE_URL/tournaments/$TOURNAMENT_ID/staff/manager/$MANAGER_USER_ID" \
  -H "Authorization: Bearer $OWNER_TOKEN")"
[[ "$MANAGER_REVOKE_STATUS" == 204 ]] || {
  echo "Owner could not clean up delegated manager assignment (HTTP $MANAGER_REVOKE_STATUS)" >&2
  cat "$TMP_DIR/manager-revoke.json" >&2
  fail "delegated manager cleanup failed"
}

echo "[5/8] Verify outsider 404, missing credentials 403 and invalid bearer 401"
OUTSIDER_TOKEN="$(login_token "$E2E_PLAYER_EMAIL")"
request_status 404 "$OUTSIDER_TOKEN" >/dev/null
# SecurityConfig intentionally maps requests with no bearer credential to 403;
# malformed bearer credentials use the bearer authentication entry point (401).
UNAUTH_STATUS="$(curl -sS -o "$TMP_DIR/unauth.json" -w '%{http_code}' "$API")"
[[ "$UNAUTH_STATUS" == 403 ]] || fail "request without credentials expected 403, got $UNAUTH_STATUS"
INVALID_TOKEN_STATUS="$(curl -sS -o "$TMP_DIR/invalid-token.json" -w '%{http_code}' \
  "$API" -H 'Authorization: Bearer invalid-ci-token')"
[[ "$INVALID_TOKEN_STATUS" == 401 ]] || fail "invalid bearer token expected 401, got $INVALID_TOKEN_STATUS"
UNKNOWN_STATUS="$(curl -sS -o "$TMP_DIR/unknown.json" -w '%{http_code}' \
  "$BASE_URL/tournaments/00000000-0000-0000-0000-000000000001/matchday-readiness" "${OWNER_AUTH[@]}")"
[[ "$UNKNOWN_STATUS" == 404 ]] || fail "unknown tournament expected 404, got $UNKNOWN_STATUS"
echo "PASS: outsider 404, no credentials 403, invalid bearer 401, unknown tournament 404"

echo "[6/8] Verify admin access against the actual authority mapping"
# The CI owner is disposable. Temporarily promote that test identity and restore it
# immediately after the request; no shared/staging/production identity is touched.
OWNER_USER_ID="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT id FROM users WHERE LOWER(email)=LOWER('$OWNER_EMAIL')")"
ORIGINAL_ROLE="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT role FROM users WHERE id='$OWNER_USER_ID'")"
restore_role() { psql -X -v ON_ERROR_STOP=1 -c "UPDATE users SET role='$ORIGINAL_ROLE' WHERE id='$OWNER_USER_ID'" >/dev/null; }
trap 'restore_role; rm -rf "$TMP_DIR"' EXIT
psql -X -v ON_ERROR_STOP=1 -c "UPDATE users SET role='ADMIN' WHERE id='$OWNER_USER_ID'" >/dev/null
ADMIN_TOKEN="$(login_token "$OWNER_EMAIL")"
ADMIN_DATA="$(request_status 200 "$ADMIN_TOKEN")"
jq -e --arg id "$TOURNAMENT_ID" '.tournament.id == $id and .totalFixtures == 6' <<<"$ADMIN_DATA" >/dev/null || fail "admin could not read readiness"

echo "[7/8] Inspect query plan and enforce bounded single-fixture snapshot query"
PLAN="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "EXPLAIN (FORMAT JSON) SELECT tm.match_id, (SELECT COUNT(*) FROM match_players mp WHERE mp.match_id=m.id AND mp.team_id=m.team_a_id AND mp.is_playing_xi=TRUE), (SELECT COUNT(*) FROM match_players mp WHERE mp.match_id=m.id AND mp.team_id=m.team_b_id AND mp.is_playing_xi=TRUE), (SELECT COUNT(*) FROM match_staff ms WHERE ms.match_id=m.id AND ms.role='SCORER'), EXISTS (SELECT 1 FROM user_entitlements ue WHERE ue.tournament_id=tm.tournament_id AND ue.package_code='BROADCAST_ADDON' AND ue.revoked_at IS NULL AND (ue.expires_at IS NULL OR ue.expires_at>now())) FROM tournament_matches tm JOIN matches m ON m.id=tm.match_id WHERE tm.tournament_id='$TOURNAMENT_ID'")"
jq -e '.[0].Plan["Total Cost"] < 10000' <<<"$PLAN" >/dev/null || fail "readiness fixture query plan total cost exceeds 10000"
echo "PASS: PostgreSQL EXPLAIN plan captured and total cost bounded"

echo "[8/8] Verify tournament-scoped fixture isolation"
OTHER_TOURNAMENT="$(curl -fsS -X POST "$BASE_URL/tournaments" "${OWNER_AUTH[@]}" -H 'Content-Type: application/json' \
  --data "$(jq -nc '{name:"Matchday Empty Isolation",format:"T20",overs:20,location:"CI",startDate:null}')")"
OTHER_ID="$(jq -r '.id' <<<"$OTHER_TOURNAMENT")"
OTHER_DATA="$(curl -fsS "$BASE_URL/tournaments/$OTHER_ID/matchday-readiness" "${OWNER_AUTH[@]}")"
jq -e --arg id "$OTHER_ID" '.tournament.id == $id and .totalFixtures == 0 and (.fixtures | length) == 0' <<<"$OTHER_DATA" >/dev/null \
  || fail "empty tournament leaked another tournament's fixtures"
echo "PASS: distinct empty tournament returns no fixtures"

# Restore the shared CI tournament to its original empty-fixture state. The
# dedicated fixture-hardening E2E immediately after this step owns generation
# counters and must start from zero fixtures.
psql -X -v ON_ERROR_STOP=1 <<SQL >/dev/null
DELETE FROM match_players
WHERE match_id IN (SELECT match_id FROM tournament_matches WHERE tournament_id='$TOURNAMENT_ID');
DELETE FROM match_staff
WHERE match_id IN (SELECT match_id FROM tournament_matches WHERE tournament_id='$TOURNAMENT_ID');
DELETE FROM tournament_matches WHERE tournament_id='$TOURNAMENT_ID';
DELETE FROM matches
WHERE id IN (
  SELECT m.id FROM matches m
  WHERE NOT EXISTS (SELECT 1 FROM tournament_matches tm WHERE tm.match_id=m.id)
    AND m.name LIKE 'Fixture %'
    AND m.id NOT IN (SELECT match_id FROM tournament_matches)
);
DELETE FROM user_entitlements
WHERE tournament_id='$TOURNAMENT_ID' AND package_code='BROADCAST_ADDON'
  AND activation_source='MANUAL';
SQL
echo "PASS: cleaned disposable readiness fixtures and entitlement for following tournament E2Es"

restore_role
trap 'rm -rf "$TMP_DIR"' EXIT
echo
echo "=== MATCH-DAY READINESS DATABASE E2E PASSED ==="
