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
  '{teamName:$team,city:"CI",contactName:"CI Organizer",contactEmail:$email,contactPhone:"9000000000",players:([{fullName:$p1,jerseyNumber:71,battingStyle:"RIGHT_HAND",bowlingStyle:"FAST"},{fullName:$p2,jerseyNumber:72,battingStyle:"LEFT_HAND",bowlingStyle:"OFF_SPIN"}] + [range(3;13) as $i | {fullName:("Registered Player "+($i|tostring)+" "+$team),jerseyNumber:(70+$i),battingStyle:"RIGHT_HAND",bowlingStyle:"MEDIUM"}])}')"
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
    curl -sS -o "$TMP_DIR/review-$attempt.json" -w '%{http_code}' \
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
[[ "$(jq 'length' <<<"$SQUAD")" == "12" ]] || fail "match squad should contain exactly 12 registered players"
PLAYER_ONE_ID="$(jq -r '.[] | select(.fullName | startswith("Registered Player One")) | .playerId' <<<"$SQUAD")"
PLAYER_TWO_ID="$(jq -r '.[] | select(.fullName | startswith("Registered Player Two")) | .playerId' <<<"$SQUAD")"
[[ -n "$PLAYER_ONE_ID" && "$PLAYER_ONE_ID" != "null" && -n "$PLAYER_TWO_ID" && "$PLAYER_TWO_ID" != "null" ]] || fail "registered players missing from match squad"

# Fill two Playing XI places first, then race the remaining ten eligible players
# for the final nine places. The match-row lock must cap the result at exactly 11.
for player_id in "$PLAYER_ONE_ID" "$PLAYER_TWO_ID"; do
  api -X POST "$BASE_URL/matches/$MATCH_ID/playing-xi" \
    --data "$(jq -nc --arg team "$TEAM_ID" --arg player "$player_id" '{teamId:$team,playerId:$player,captain:false,viceCaptain:false,wicketKeeper:false}')" >/dev/null
done
mapfile -t REMAINING_PLAYER_IDS < <(jq -r '.[] | select(.playerId != "'"$PLAYER_ONE_ID"'" and .playerId != "'"$PLAYER_TWO_ID"'") | .playerId' <<<"$SQUAD")
for index in "${!REMAINING_PLAYER_IDS[@]}"; do
  (
    curl -sS -o "$TMP_DIR/xi-$index.json" -w '%{http_code}' \
      -X POST "$BASE_URL/matches/$MATCH_ID/playing-xi" "${AUTH[@]}" -H 'Content-Type: application/json' \
      --data "$(jq -nc --arg team "$TEAM_ID" --arg player "${REMAINING_PLAYER_IDS[$index]}" '{teamId:$team,playerId:$player,captain:false,viceCaptain:false,wicketKeeper:false}')" \
      > "$TMP_DIR/xi-$index.status"
  ) &
done
wait
SUCCESSFUL_ADDITIONS=0
REJECTED_ADDITIONS=0
for index in "${!REMAINING_PLAYER_IDS[@]}"; do
  code="$(cat "$TMP_DIR/xi-$index.status")"
  if [[ "$code" =~ ^2 ]]; then
    SUCCESSFUL_ADDITIONS=$((SUCCESSFUL_ADDITIONS + 1))
  else
    REJECTED_ADDITIONS=$((REJECTED_ADDITIONS + 1))
  fi
done
[[ "$SUCCESSFUL_ADDITIONS" == "9" && "$REJECTED_ADDITIONS" == "1" ]] || fail "concurrent Playing XI additions must yield 9 successes and 1 rejection (got $SUCCESSFUL_ADDITIONS/$REJECTED_ADDITIONS)"
XI="$(api "$BASE_URL/matches/$MATCH_ID/playing-xi")"
[[ "$(jq --arg team "$TEAM_ID" '[.[] | select(.teamId==$team)] | length' <<<"$XI")" == "11" ]] || fail "Playing XI must persist exactly 11 players after concurrent selection"

# Race two different players for each designated role. Match-row locking and
# the partial unique indexes must leave exactly one captain, vice-captain and keeper.
assert_single_role() {
  local role="$1" column="$2"
  local captain=false vice=false keeper=false
  case "$role" in
    captain) captain=true ;;
    viceCaptain) vice=true ;;
    wicketKeeper) keeper=true ;;
    *) fail "unsupported Playing XI role: $role" ;;
  esac
  for attempt in A B; do
    local player_id
    if [[ "$attempt" == "A" ]]; then player_id="$PLAYER_ONE_ID"; else player_id="$PLAYER_TWO_ID"; fi
    (
      curl -sS -o "$TMP_DIR/role-$role-$attempt.json" -w '%{http_code}' \
        -X POST "$BASE_URL/matches/$MATCH_ID/playing-xi" "${AUTH[@]}" -H 'Content-Type: application/json' \
        --data "$(jq -nc --arg team "$TEAM_ID" --arg player "$player_id" --argjson captain "$captain" --argjson vice "$vice" --argjson keeper "$keeper" \
          '{teamId:$team,playerId:$player,captain:$captain,viceCaptain:$vice,wicketKeeper:$keeper}')" \
        > "$TMP_DIR/role-$role-$attempt.status"
    ) &
  done
  wait
  for attempt in A B; do
    local code
    code="$(cat "$TMP_DIR/role-$role-$attempt.status")"
    [[ "$code" =~ ^2 ]] || { cat "$TMP_DIR/role-$role-$attempt.json" >&2; fail "concurrent $role assignment failed with HTTP $code"; }
  done
  local count
  count="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM match_players WHERE match_id='$MATCH_ID' AND team_id='$TEAM_ID' AND is_playing_xi=TRUE AND $column=TRUE")"
  [[ "$count" == "1" ]] || fail "expected exactly one $role in Playing XI, found $count"
}
assert_single_role captain is_captain
assert_single_role viceCaptain is_vice_captain
assert_single_role wicketKeeper is_wicket_keeper

# Removing and reselecting a player must safely release the XI slot and restore it.
api -X DELETE "$BASE_URL/matches/$MATCH_ID/playing-xi/$TEAM_ID/$PLAYER_ONE_ID" >/dev/null
XI_AFTER_REMOVE="$(api "$BASE_URL/matches/$MATCH_ID/playing-xi")"
[[ "$(jq --arg team "$TEAM_ID" '[.[] | select(.teamId==$team)] | length' <<<"$XI_AFTER_REMOVE")" == "10" ]] || fail "removing one player must reduce the Playing XI to 10"
api -X POST "$BASE_URL/matches/$MATCH_ID/playing-xi" \
  --data "$(jq -nc --arg team "$TEAM_ID" --arg player "$PLAYER_ONE_ID" '{teamId:$team,playerId:$player,captain:false,viceCaptain:false,wicketKeeper:false}')" >/dev/null
XI_AFTER_RESELECT="$(api "$BASE_URL/matches/$MATCH_ID/playing-xi")"
[[ "$(jq --arg team "$TEAM_ID" '[.[] | select(.teamId==$team)] | length' <<<"$XI_AFTER_RESELECT")" == "11" ]] || fail "reselecting a removed player must restore the Playing XI to 11"
RESELECTED_ROLE_COUNT="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM match_players WHERE match_id='$MATCH_ID' AND team_id='$TEAM_ID' AND player_id='$PLAYER_ONE_ID' AND (is_captain OR is_vice_captain OR is_wicket_keeper)")"
[[ "$RESELECTED_ROLE_COUNT" == "0" ]] || fail "reselected player should not retain designated roles"

# Restore a complete designated-role baseline after the intentional remove/reselect
# lifecycle above. The next LIVE/COMPLETED assertions must prove these existing
# assignments remain unchanged when both mutation endpoints are rejected.
api -X POST "$BASE_URL/matches/$MATCH_ID/playing-xi" \\
  --data "$(jq -nc --arg team "$TEAM_ID" --arg player "$PLAYER_TWO_ID" '{teamId:$team,playerId:$player,captain:true,viceCaptain:true,wicketKeeper:true}')" >/dev/null
BASELINE_ROLE_COUNTS="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FILTER (WHERE is_captain), count(*) FILTER (WHERE is_vice_captain), count(*) FILTER (WHERE is_wicket_keeper) FROM match_players WHERE match_id='$MATCH_ID' AND team_id='$TEAM_ID' AND is_playing_xi=TRUE")"
[[ "$BASELINE_ROLE_COUNTS" == "1|1|1" ]] || fail "pre-lock Playing XI must have exactly one captain, vice-captain and wicket-keeper (got $BASELINE_ROLE_COUNTS)"

# Simulate the scoring lifecycle transition in the disposable CI database.
# Once a match is LIVE or COMPLETED, neither selecting nor removing XI members is allowed.
assert_playing_xi_locked_for_status() {
  local match_status="$1"
  psql -X -v ON_ERROR_STOP=1 -c "UPDATE matches SET status='$match_status' WHERE id='$MATCH_ID'" >/dev/null

  local add_status remove_status
  add_status="$(curl -sS -o "$TMP_DIR/locked-add-$match_status.json" -w '%{http_code}' \
    -X POST "$BASE_URL/matches/$MATCH_ID/playing-xi" "${AUTH[@]}" -H 'Content-Type: application/json' \
    --data "$(jq -nc --arg team "$TEAM_ID" --arg player "$PLAYER_THREE_ID" '{teamId:$team,playerId:$player,captain:true,viceCaptain:false,wicketKeeper:false}')")"
  [[ ! "$add_status" =~ ^2 ]] || fail "Playing XI selection must be rejected when match status is $match_status"

  remove_status="$(curl -sS -o "$TMP_DIR/locked-remove-$match_status.json" -w '%{http_code}' \
    -X DELETE "$BASE_URL/matches/$MATCH_ID/playing-xi/$TEAM_ID/$PLAYER_ONE_ID" "${AUTH[@]}")"
  [[ ! "$remove_status" =~ ^2 ]] || fail "Playing XI removal must be rejected when match status is $match_status"

  local xi_count captain_count vice_count keeper_count player_one_count
  xi_count="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM match_players WHERE match_id='$MATCH_ID' AND team_id='$TEAM_ID' AND is_playing_xi=TRUE")"
  captain_count="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM match_players WHERE match_id='$MATCH_ID' AND team_id='$TEAM_ID' AND is_captain=TRUE")"
  vice_count="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM match_players WHERE match_id='$MATCH_ID' AND team_id='$TEAM_ID' AND is_vice_captain=TRUE")"
  keeper_count="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM match_players WHERE match_id='$MATCH_ID' AND team_id='$TEAM_ID' AND is_wicket_keeper=TRUE")"
  player_one_count="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM match_players WHERE match_id='$MATCH_ID' AND team_id='$TEAM_ID' AND player_id='$PLAYER_ONE_ID' AND is_playing_xi=TRUE")"
  [[ "$xi_count" == "11" && "$captain_count" == "1" && "$vice_count" == "1" && "$keeper_count" == "1" && "$player_one_count" == "1" ]] || \
    fail "Playing XI or designated roles changed after match entered $match_status"
  echo "PASS: Playing XI is immutable while match status is $match_status"
}
PLAYER_THREE_ID="$(jq -r --arg one "$PLAYER_ONE_ID" --arg two "$PLAYER_TWO_ID" '.[] | select(.playerId != $one and .playerId != $two) | .playerId' <<<"$SQUAD" | head -n 1)"
[[ -n "$PLAYER_THREE_ID" && "$PLAYER_THREE_ID" != "null" ]] || fail "third squad player missing for lifecycle lock test"
assert_playing_xi_locked_for_status LIVE
assert_playing_xi_locked_for_status COMPLETED

DB_ROSTER="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM team_members tm JOIN players p ON p.id=tm.player_id JOIN users u ON u.id=p.user_id WHERE tm.team_id='$TEAM_ID' AND ((u.full_name='Registered Player One $SUFFIX' AND p.jersey_number=71 AND p.batting_style='RIGHT_HAND' AND p.bowling_style='FAST') OR (u.full_name='Registered Player Two $SUFFIX' AND p.jersey_number=72 AND p.batting_style='LEFT_HAND' AND p.bowling_style='OFF_SPIN'))")"
[[ "$DB_ROSTER" == "2" ]] || fail "database roster did not preserve jersey/batting/bowling data (found $DB_ROSTER)"

# Force a failure on the second roster membership insert to prove the complete
# approval transaction rolls back team, tournament link, first player and status.
psql -X -v ON_ERROR_STOP=1 <<'SQL'
CREATE OR REPLACE FUNCTION ci_fail_registration_roster_member() RETURNS trigger
LANGUAGE plpgsql AS $ci_fail_registration$
DECLARE player_name text;
BEGIN
  SELECT u.full_name INTO player_name
  FROM players p JOIN users u ON u.id = p.user_id
  WHERE p.id = NEW.player_id;
  IF player_name LIKE 'Rollback Failure Player %' THEN
    RAISE EXCEPTION 'intentional CI roster failure';
  END IF;
  RETURN NEW;
END;
$ci_fail_registration$;
CREATE TRIGGER ci_fail_registration_roster_member
BEFORE INSERT ON team_members
FOR EACH ROW EXECUTE FUNCTION ci_fail_registration_roster_member();
SQL

ROLLBACK_TEAM_NAME="Rollback Team $SUFFIX"
ROLLBACK_REGISTRATION_PAYLOAD="$(jq -nc --arg team "$ROLLBACK_TEAM_NAME" --arg email "$EMAIL" --arg suffix "$SUFFIX" \
  '{teamName:$team,city:"CI",contactName:"CI Organizer",contactEmail:$email,contactPhone:"9000000000",players:[{fullName:("Rollback First Player "+$suffix),jerseyNumber:31,battingStyle:"RIGHT_HAND",bowlingStyle:"FAST"},{fullName:("Rollback Failure Player "+$suffix),jerseyNumber:32,battingStyle:"LEFT_HAND",bowlingStyle:"OFF_SPIN"}]}')"
ROLLBACK_REGISTRATION="$(status_request 201 -X POST "$BASE_URL/public/tournaments/$TOURNAMENT_ID/registrations" \
  -H 'Content-Type: application/json' --data "$ROLLBACK_REGISTRATION_PAYLOAD")"
ROLLBACK_REGISTRATION_ID="$(jq -r '.id // empty' <<<"$ROLLBACK_REGISTRATION")"
[[ -n "$ROLLBACK_REGISTRATION_ID" ]] || fail "rollback registration returned no id"

ROLLBACK_STATUS="$(curl -sS -o "$TMP_DIR/rollback-approval.json" -w '%{http_code}' \
  -X PATCH "$BASE_URL/tournaments/$TOURNAMENT_ID/registrations/$ROLLBACK_REGISTRATION_ID" \
  "${AUTH[@]}" -H 'Content-Type: application/json' --data '{"status":"APPROVED","note":"CI forced rollback"}')"
psql -X -v ON_ERROR_STOP=1 -c "DROP TRIGGER ci_fail_registration_roster_member ON team_members; DROP FUNCTION ci_fail_registration_roster_member();"

[[ "$ROLLBACK_STATUS" == "500" ]] || fail "forced roster failure should return HTTP 500, got $ROLLBACK_STATUS"
ROLLBACK_STATE="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT status FROM tournament_team_registrations WHERE id='$ROLLBACK_REGISTRATION_ID'")"
ROLLBACK_TEAM_COUNT="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM teams WHERE name='$ROLLBACK_TEAM_NAME'")"
ROLLBACK_LINK_COUNT="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM tournament_teams tt JOIN teams t ON t.id=tt.team_id WHERE t.name='$ROLLBACK_TEAM_NAME'")"
ROLLBACK_PLAYER_COUNT="$(psql -X -A -t -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM users WHERE full_name IN ('Rollback First Player $SUFFIX','Rollback Failure Player $SUFFIX')")"
[[ "$ROLLBACK_STATE" == "PENDING" ]] || fail "failed approval must leave registration PENDING (got $ROLLBACK_STATE)"
[[ "$ROLLBACK_TEAM_COUNT" == "0" && "$ROLLBACK_LINK_COUNT" == "0" && "$ROLLBACK_PLAYER_COUNT" == "0" ]] || \
  fail "failed approval left partial records (teams=$ROLLBACK_TEAM_COUNT links=$ROLLBACK_LINK_COUNT users=$ROLLBACK_PLAYER_COUNT)"

echo "PASS: public registration -> approval -> team roster -> match squad -> Playing XI"
echo "PASS: duplicate approval rejected with HTTP 409"
echo "PASS: jersey numbers and batting/bowling styles persisted"
echo "PASS: concurrent Playing XI selection is capped at exactly 11 players"
echo "PASS: failed roster approval rolls back team, tournament link, players and registration status"
