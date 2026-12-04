#!/usr/bin/env bash
set -euo pipefail

BASE_URL="${BASE_URL:-http://localhost:8080/api}"
EMAIL="${EMAIL:?EMAIL is required}"
PLAYER_EMAIL="${PLAYER_EMAIL:?PLAYER_EMAIL is required}"
PASSWORD="${PASSWORD:?PASSWORD is required}"
MATCH_ID="${MATCH_ID:?MATCH_ID is required}"
TEAM_A_ID="${TEAM_A_ID:?TEAM_A_ID is required}"
TEAM_B_ID="${TEAM_B_ID:?TEAM_B_ID is required}"

for value in "$MATCH_ID" "$TEAM_A_ID" "$TEAM_B_ID"; do
  [[ "$value" =~ ^[0-9a-fA-F-]{36}$ ]] || { echo "Invalid UUID supplied to correction E2E" >&2; exit 2; }
done
command -v curl >/dev/null || { echo "curl is required" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }
command -v psql >/dev/null || { echo "psql is required" >&2; exit 1; }

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
RESPONSE="$TMP_DIR/response.json"

login_token() {
  local email="$1"
  local jar="$TMP_DIR/$(printf '%s' "$email" | tr '@.' '__').cookies"
  curl -fsS -b "$jar" -c "$jar" "$BASE_URL/auth/csrf" >/dev/null
  local csrf
  csrf="$(awk '$6 == "XSRF-TOKEN" { value=$7 } END { print value }' "$jar")"
  [[ -n "$csrf" ]] || { echo "CSRF token missing for $email" >&2; return 1; }
  local status
  status="$(curl -sS -b "$jar" -c "$jar" -o "$RESPONSE" -w '%{http_code}' \
    -X POST "$BASE_URL/auth/login" -H 'Content-Type: application/json' \
    -H "X-XSRF-TOKEN: $csrf" \
    --data "$(jq -nc --arg email "$email" --arg password "$PASSWORD" '{email:$email,password:$password}')")"
  [[ "$status" == "200" ]] || { echo "Login failed for $email: HTTP $status" >&2; cat "$RESPONSE" >&2; return 1; }
  local token
  token="$(awk '$6 == "CRICPULSE_ACCESS" { value=$7 } END { print value }' "$jar")"
  [[ -n "$token" ]] || { echo "Access cookie missing for $email" >&2; return 1; }
  printf '%s' "$token"
}

expect_status() {
  local expected="$1" token="$2" method="$3" path="$4" body="${5:-}" status
  local -a args=(-sS -o "$RESPONSE" -w '%{http_code}' -X "$method" "$BASE_URL$path"
    -H "Authorization: Bearer $token" -H 'Accept: application/json')
  if [[ -n "$body" ]]; then
    args+=(-H 'Content-Type: application/json' --data "$body")
  fi
  status="$(curl "${args[@]}")"
  if [[ "$status" != "$expected" ]]; then
    echo "FAIL: $method $path expected HTTP $expected, received $status" >&2
    cat "$RESPONSE" >&2
    exit 1
  fi
  printf '%s' "$RESPONSE"
}

assert_json() {
  local file="$1"
  shift
  local message="${!#}"
  set -- "${@:1:$#-1}"
  jq -e "$@" "$file" >/dev/null || { echo "FAIL: $message" >&2; cat "$file" >&2; exit 1; }
}

echo "[1/9] Authenticate match owner and a non-manager team player"
OWNER_TOKEN="$(login_token "$EMAIL")"
PLAYER_TOKEN="$(login_token "$PLAYER_EMAIL")"

echo "[2/9] Confirm completed match and empty correction history"
RESULT="$(expect_status 200 "$OWNER_TOKEN" GET "/matches/$MATCH_ID/result")"
assert_json "$RESULT" --arg a "$TEAM_A_ID" --arg b "$TEAM_B_ID" \
  '(.status == "COMPLETED") and ([.firstInnings.teamId,.secondInnings.teamId] | all(. == $a or . == $b))' \
  "match result is not completed or innings teams do not match the fixture"
HISTORY="$(expect_status 200 "$OWNER_TOKEN" GET "/matches/$MATCH_ID/result/history")"
assert_json "$HISTORY" 'length == 0' "fresh CI fixture unexpectedly has correction history"

echo "[3/9] Link the completed match to a disposable league tournament"
RECON_TOURNAMENT="$(curl -fsS -X POST "$BASE_URL/tournaments" \
  -H "Authorization: Bearer $OWNER_TOKEN" -H 'Content-Type: application/json' \
  --data "$(jq -nc --arg name "Result reconciliation E2E $(date -u +%Y%m%d-%H%M%S)" \
    '{name:$name,format:"T20",overs:20,location:"CI",startDate:null}')")"
RECON_TOURNAMENT_ID="$(jq -r '.id // empty' <<<"$RECON_TOURNAMENT")"
[[ -n "$RECON_TOURNAMENT_ID" ]] || { echo "FAIL: could not create reconciliation tournament" >&2; exit 1; }
for team_id in "$TEAM_A_ID" "$TEAM_B_ID"; do
  curl -fsS -X POST "$BASE_URL/tournaments/$RECON_TOURNAMENT_ID/teams/$team_id" \
    -H "Authorization: Bearer $OWNER_TOKEN" >/dev/null
done
curl -fsS -X POST "$BASE_URL/tournaments/$RECON_TOURNAMENT_ID/matches/$MATCH_ID?stage=LEAGUE" \
  -H "Authorization: Bearer $OWNER_TOKEN" -H 'Accept: application/json' >/dev/null

BASELINE_POINTS="$(curl -fsS "$BASE_URL/tournaments/$RECON_TOURNAMENT_ID/points-table" \
  -H "Authorization: Bearer $OWNER_TOKEN")"
BASELINE_NRR_A="$(jq -r --arg id "$TEAM_A_ID" '.[] | select(.teamId == $id) | .nrr' <<<"$BASELINE_POINTS")"
BASELINE_NRR_B="$(jq -r --arg id "$TEAM_B_ID" '.[] | select(.teamId == $id) | .nrr' <<<"$BASELINE_POINTS")"
[[ -n "$BASELINE_NRR_A" && -n "$BASELINE_NRR_B" ]] || { echo "FAIL: initial points table is missing tournament teams" >&2; exit 1; }

assert_reconciliation() {
  local label="$1" a_wins="$2" a_losses="$3" a_ties="$4" a_points="$5"
  local b_wins="$6" b_losses="$7" b_ties="$8" b_points="$9"
  local points qualification
  points="$(curl -fsS "$BASE_URL/tournaments/$RECON_TOURNAMENT_ID/points-table" \
    -H "Authorization: Bearer $OWNER_TOKEN")"
  jq -e --arg a "$TEAM_A_ID" --arg b "$TEAM_B_ID" \
    --arg nrrA "$BASELINE_NRR_A" --arg nrrB "$BASELINE_NRR_B" \
    --argjson aw "$a_wins" --argjson al "$a_losses" --argjson at "$a_ties" --argjson ap "$a_points" \
    --argjson bw "$b_wins" --argjson bl "$b_losses" --argjson bt "$b_ties" --argjson bp "$b_points" '
      ([.[] | select(.teamId == $a)][0] |
        .played == 1 and .wins == $aw and .losses == $al and .ties == $at and .points == $ap
        and (.nrr | tostring) == $nrrA)
      and
      ([.[] | select(.teamId == $b)][0] |
        .played == 1 and .wins == $bw and .losses == $bl and .ties == $bt and .points == $bp
        and (.nrr | tostring) == $nrrB)
    ' <<<"$points" >/dev/null || {
      echo "FAIL: $label did not reconcile points table" >&2
      jq . <<<"$points" >&2
      exit 1
    }
  qualification="$(curl -fsS "$BASE_URL/tournaments/$RECON_TOURNAMENT_ID/qualification" \
    -H "Authorization: Bearer $OWNER_TOKEN")"
  jq -e --arg a "$TEAM_A_ID" --arg b "$TEAM_B_ID" \
    --argjson ap "$a_points" --argjson bp "$b_points" '
      .eligible == false and (.qualifiers | length) == 0
      and ([.table[] | select(.teamId == $a)][0].points == $ap)
      and ([.table[] | select(.teamId == $b)][0].points == $bp)
    ' <<<"$qualification" >/dev/null || {
      echo "FAIL: $label did not reconcile qualification preview" >&2
      jq . <<<"$qualification" >&2
      exit 1
    }
  echo "    PASS: $label -> points table and qualification agree"
}

echo "    tournament=$RECON_TOURNAMENT_ID match=$MATCH_ID"
echo "[4/9] Reject invalid payloads without creating audit rows"
INVALID_REASON="$(jq -nc --arg winner "$TEAM_A_ID" '{expectedVersion:0,resultType:"WIN",winningTeamId:$winner,resultMargin:2,resultText:"Corrected result",reason:"too short"}')"
expect_status 400 "$OWNER_TOKEN" PATCH "/matches/$MATCH_ID/result" "$INVALID_REASON" >/dev/null
INVALID_TYPE="$(jq -nc '{expectedVersion:0,resultType:"SUPER_WIN",winningTeamId:null,resultMargin:0,resultText:"Invalid result",reason:"A valid correction reason"}')"
expect_status 400 "$OWNER_TOKEN" PATCH "/matches/$MATCH_ID/result" "$INVALID_TYPE" >/dev/null
HISTORY="$(expect_status 200 "$OWNER_TOKEN" GET "/matches/$MATCH_ID/result/history")"
assert_json "$HISTORY" 'length == 0' "invalid requests must not create audit records"

echo "[5/9] Correct winner and verify persisted version-1 audit snapshot"
WIN_TEXT="Team A awarded victory by 2 runs"
WIN_BODY="$(jq -nc --arg winner "$TEAM_A_ID" --arg text "$WIN_TEXT" \
  '{expectedVersion:0,resultType:"WIN",winningTeamId:$winner,resultMargin:2,resultText:$text,reason:"Official scorecard review confirmed the winner"}')"
CORRECTION1="$(expect_status 200 "$OWNER_TOKEN" PATCH "/matches/$MATCH_ID/result" "$WIN_BODY")"
assert_json "$CORRECTION1" --arg match "$MATCH_ID" --arg winner "$TEAM_A_ID" \
  '.matchId == $match and .version == 1 and .resultType == "WIN" and .winningTeamId == $winner' \
  "first correction response/version is incorrect"
HISTORY="$(expect_status 200 "$OWNER_TOKEN" GET "/matches/$MATCH_ID/result/history")"
assert_json "$HISTORY" --arg text "$WIN_TEXT" \
  'length == 1 and .[0].previousVersion == 0 and .[0].newVersion == 1 and (.[0].previousResult | fromjson | .resultText) != $text and (.[0].correctedResult | fromjson | .resultText) == $text and .[0].reason == "Official scorecard review confirmed the winner" and  (.[0].actor | length) > 0' \
  "first before/after snapshot, actor, reason or version transition was not persisted"
assert_reconciliation "WIN correction" 1 0 0 2 0 1 0 0

echo "[6/9] Apply second correction, verify ordered history and reject stale version"
TIE_BODY="$(jq -nc '{expectedVersion:1,resultType:"TIE",winningTeamId:null,resultMargin:0,resultText:"Match tied after official review",reason:"Video review overturned the original scoring decision"}')"
CORRECTION2="$(expect_status 200 "$OWNER_TOKEN" PATCH "/matches/$MATCH_ID/result" "$TIE_BODY")"
assert_json "$CORRECTION2" '.version == 2 and .resultType == "TIE" and .winningTeamId == null and .resultMargin == 0' \
  "second correction response/version is incorrect"
STALE_BODY="$(jq -nc --arg winner "$TEAM_B_ID" '{expectedVersion:1,resultType:"WIN",winningTeamId:$winner,resultMargin:1,resultText:"Stale overwrite",reason:"This stale correction must be rejected"}')"
expect_status 409 "$OWNER_TOKEN" PATCH "/matches/$MATCH_ID/result" "$STALE_BODY" >/dev/null
HISTORY="$(expect_status 200 "$OWNER_TOKEN" GET "/matches/$MATCH_ID/result/history")"
assert_json "$HISTORY" --arg win "$WIN_TEXT" \
  'length == 2 and .[0].previousVersion == 1 and .[0].newVersion == 2 and (.[0].previousResult | fromjson | .resultText) == $win and (.[0].correctedResult | fromjson | .resultType) == "TIE" and .[1].previousVersion == 0 and .[1].newVersion == 1' \
  "history ordering or preserved first correction is incorrect"
FINAL_RESULT="$(expect_status 200 "$OWNER_TOKEN" GET "/matches/$MATCH_ID/result")"
assert_json "$FINAL_RESULT" '.resultType == "TIE" and .resultText == "Match tied after official review" and .winningTeamId == null' \
  "latest result does not reflect the second correction"
HISTORY_AFTER_STALE="$(expect_status 200 "$OWNER_TOKEN" GET "/matches/$MATCH_ID/result/history")"
assert_json "$HISTORY_AFTER_STALE" 'length == 2' "stale request changed audit history"

assert_reconciliation "TIE correction" 0 0 1 1 0 0 1 1

echo "[7/9] Verify ordinary team player cannot view or mutate correction history"
expect_status 403 "$PLAYER_TOKEN" GET "/matches/$MATCH_ID/result/history" >/dev/null
PLAYER_PATCH="$(jq -nc --arg winner "$TEAM_B_ID" '{expectedVersion:2,resultType:"WIN",winningTeamId:$winner,resultMargin:1,resultText:"Unauthorized overwrite",reason:"Player must not be allowed to edit"}')"
expect_status 403 "$PLAYER_TOKEN" PATCH "/matches/$MATCH_ID/result" "$PLAYER_PATCH" >/dev/null
FINAL_RESULT="$(expect_status 200 "$OWNER_TOKEN" GET "/matches/$MATCH_ID/result")"
assert_json "$FINAL_RESULT" '.resultType == "TIE" and .resultText == "Match tied after official review"' \
  "unauthorized request changed the match result"

echo "[8/9] Verify database row version and immutable correction count"
DB_STATE="$(psql -X -v ON_ERROR_STOP=1 -Atc \
  "SELECT m.result_version || ':' || COUNT(c.correction_id) FROM matches m LEFT JOIN match_result_corrections c ON c.match_id=m.id WHERE m.id='$MATCH_ID'::uuid GROUP BY m.id")"
[[ "$DB_STATE" == "2:2" ]] || { echo "FAIL: expected database version/count 2:2, received $DB_STATE" >&2; exit 1; }
DB_SNAPSHOTS="$(psql -X -v ON_ERROR_STOP=1 -Atc \
  "SELECT COUNT(*) FROM match_result_corrections WHERE match_id='$MATCH_ID'::uuid AND actor <> '' AND reason <> '' AND jsonb_typeof(previous_result)='object' AND jsonb_typeof(corrected_result)='object'")"
[[ "$DB_SNAPSHOTS" == "2" ]] || { echo "FAIL: expected two complete database audit snapshots, received $DB_SNAPSHOTS" >&2; exit 1; }

echo
echo "[9/9] Verify corrected result is still linked to exactly one league fixture"
LINKED_COUNT="$(psql -X -v ON_ERROR_STOP=1 -Atc "SELECT COUNT(*) FROM tournament_matches WHERE tournament_id='$RECON_TOURNAMENT_ID'::uuid AND match_id='$MATCH_ID'::uuid AND stage='LEAGUE'")"
[[ "$LINKED_COUNT" == "1" ]] || { echo "FAIL: expected one league link, found $LINKED_COUNT" >&2; exit 1; }

echo "=== MATCH RESULT CORRECTION + STANDINGS RECONCILIATION E2E PASSED ==="
echo "Verified authorized corrections, invalid payload rejection, immutable audit history, stale-version 409, non-manager 403, PostgreSQL persistence, live points-table recalculation and qualification consistency."
