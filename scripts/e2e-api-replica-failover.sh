#!/usr/bin/env bash
set -euo pipefail

BASE_URL="${BASE_URL:-http://localhost:8080/api}"
SECONDARY_BASE_URL="${SECONDARY_BASE_URL:-http://localhost:8081/api}"
PRIMARY_PID_FILE="${PRIMARY_PID_FILE:?PRIMARY_PID_FILE is required}"
EMAIL="${EMAIL:?EMAIL is required}"
OWNER_B_EMAIL="${OWNER_B_EMAIL:?OWNER_B_EMAIL is required}"
PASSWORD="${PASSWORD:?PASSWORD is required}"
TEAM_A_ID="${TEAM_A_ID:?TEAM_A_ID is required}"
TEAM_B_ID="${TEAM_B_ID:?TEAM_B_ID is required}"
STRIKER_ID="${STRIKER_ID:?STRIKER_ID is required}"
NON_STRIKER_ID="${NON_STRIKER_ID:?NON_STRIKER_ID is required}"
BOWLER_ID="${BOWLER_ID:?BOWLER_ID is required}"

command -v curl >/dev/null
command -v jq >/dev/null
command -v node >/dev/null
tmp="$(mktemp -d)"
ws_pid=""
cleanup() {
  if [[ -n "$ws_pid" ]]; then kill "$ws_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

login_token() {
  local email="$1" jar="$2" csrf token
  curl -fsS -b "$jar" -c "$jar" "$BASE_URL/auth/csrf" >/dev/null
  csrf="$(awk '$6 == "XSRF-TOKEN" { value=$7 } END { print value }' "$jar")"
  [[ -n "$csrf" ]] || { echo "CSRF cookie missing for $email" >&2; return 1; }
  curl -fsS -b "$jar" -c "$jar" -X POST "$BASE_URL/auth/login" \
    -H 'Content-Type: application/json' -H "X-XSRF-TOKEN: $csrf" \
    --data "$(jq -nc --arg email "$email" --arg password "$PASSWORD" '{email:$email,password:$password}')" >/dev/null
  token="$(awk '$6 == "CRICPULSE_ACCESS" { value=$7 } END { print value }' "$jar")"
  [[ -n "$token" ]] || { echo "Access cookie missing for $email" >&2; return 1; }
  printf '%s' "$token"
}

request() {
  local base="$1" token="$2" method="$3" path="$4" body="${5:-}" extra_header="${6:-}" status
  local -a args=(-sS -o "$tmp/response.json" -w '%{http_code}' -X "$method" "$base$path" -H "Authorization: Bearer $token" -H 'Content-Type: application/json')
  if [[ -n "$extra_header" ]]; then args+=(-H "$extra_header"); fi
  if [[ -n "$body" ]]; then args+=(--data "$body"); fi
  status="$(curl "${args[@]}")"
  if [[ ! "$status" =~ ^2[0-9][0-9]$ ]]; then
    echo "FAIL: $method $base$path returned HTTP $status" >&2
    cat "$tmp/response.json" >&2
    exit 1
  fi
  cat "$tmp/response.json"
}

echo "[1/7] Authenticate two independent team owners"
token_a="$(login_token "$EMAIL" "$tmp/owner-a.cookies")"
token_b="$(login_token "$OWNER_B_EMAIL" "$tmp/owner-b.cookies")"

echo "[2/7] Create an isolated match and acquire a scorer lease"
match="$(request "$BASE_URL" "$token_a" POST "/matches" "$(jq -nc --arg a "$TEAM_A_ID" --arg b "$TEAM_B_ID" --arg name "CricPulse replica failover $(date -u +%s)" '{name:$name,teamAId:$a,teamBId:$b,format:"CUSTOM",totalOvers:4}')")"
match_id="$(jq -r '.id // empty' <<<"$match")"
[[ -n "$match_id" && "$match_id" != null ]]
for player in "$STRIKER_ID" "$NON_STRIKER_ID"; do
  request "$BASE_URL" "$token_a" POST "/matches/$match_id/playing-xi" "$(jq -nc --arg team "$TEAM_A_ID" --arg player "$player" '{teamId:$team,playerId:$player,captain:false,viceCaptain:false,wicketKeeper:false}')" >/dev/null
done
request "$BASE_URL" "$token_b" POST "/matches/$match_id/playing-xi" "$(jq -nc --arg team "$TEAM_B_ID" --arg player "$BOWLER_ID" '{teamId:$team,playerId:$player,captain:false,viceCaptain:false,wicketKeeper:false}')" >/dev/null
request "$BASE_URL" "$token_a" POST "/matches/$match_id/toss" "$(jq -nc --arg match "$match_id" --arg team "$TEAM_A_ID" '{matchId:$match,winnerTeamId:$team,decision:"BAT"}')" >/dev/null
innings="$(request "$BASE_URL" "$token_a" POST "/scoring/innings" "$(jq -nc --arg match "$match_id" --arg team "$TEAM_A_ID" --arg striker "$STRIKER_ID" --arg non "$NON_STRIKER_ID" --arg bowler "$BOWLER_ID" '{matchId:$match,inningsNumber:1,battingTeamId:$team,strikerId:$striker,nonStrikerId:$non,currentBowlerId:$bowler}')")"
innings_id="$(jq -r '.id // .inningsId // empty' <<<"$innings")"
[[ -n "$innings_id" && "$innings_id" != null ]]
if [[ -n "${GITHUB_ENV:-}" ]]; then echo "E2E_FAILOVER_INNINGS_ID=$innings_id" >> "$GITHUB_ENV"; fi
request "$BASE_URL" "$token_a" POST "/scoring/innings/$innings_id/opening" "$(jq -nc --arg striker "$STRIKER_ID" --arg non "$NON_STRIKER_ID" --arg bowler "$BOWLER_ID" '{strikerId:$striker,nonStrikerId:$non,bowlerId:$bowler}')" >/dev/null
lease_token="$(cat /proc/sys/kernel/random/uuid)"
request "$BASE_URL" "$token_a" POST "/scoring/innings/$innings_id/lease" "$(jq -nc --arg token "$lease_token" '{leaseToken:$token}')" >/dev/null

echo "[3/7] Subscribe public and authenticated private viewers through replica B"
export WS_URL="${SECONDARY_BASE_URL%/api}/ws"
export WS_URL="${WS_URL/http:\/\//ws:\/\/}"
export WS_URL="${WS_URL/https:\/\//wss:\/\/}"
export INNINGS_ID="$innings_id"
export BASE_URL_PRIMARY="$BASE_URL"
export BASE_URL="$SECONDARY_BASE_URL"
export PRIVATE_TOKEN_A="$token_a"
export PRIVATE_TOKEN_B="$token_b"
export WS_READY_FILE="$tmp/ws-ready"
export WS_DONE_FILE="$tmp/ws-done"
export WS_OUTPUT_FILE="$tmp/ws-result.json"
node scripts/e2e-api-replica-failover.mjs >"$tmp/ws.log" 2>&1 &
ws_pid=$!
for attempt in {1..150}; do
  [[ -f "$WS_READY_FILE" ]] && break
  if ! kill -0 "$ws_pid" 2>/dev/null; then cat "$tmp/ws.log" >&2; exit 1; fi
  sleep 0.1
done
[[ -f "$WS_READY_FILE" ]] || { echo "Replica B STOMP viewers did not become ready" >&2; cat "$tmp/ws.log" >&2; exit 1; }

echo "[4/7] Commit the first delivery through replica A"
first_delivery="$(jq -nc --arg innings "$innings_id" --arg striker "$STRIKER_ID" --arg non "$NON_STRIKER_ID" --arg bowler "$BOWLER_ID" '{inningsId:$innings,strikerId:$striker,nonStrikerId:$non,bowlerId:$bowler,overNumber:0,ballNumber:1,batRuns:2,extraRuns:0,extraType:null,wicketType:null}')"
request "$BASE_URL_PRIMARY" "$token_a" POST "/scoring/innings/$innings_id/deliveries" "$first_delivery" "X-Scorer-Lease: $lease_token" >/dev/null

echo "[5/7] Stop replica A and prove replica B remains ready"
primary_pid="$(cat "$PRIMARY_PID_FILE")"
kill "$primary_pid"
primary_stopped=0
for attempt in {1..40}; do
  if ! curl -fsS --max-time 2 "${BASE_URL_PRIMARY%/api}/actuator/health/readiness" >/dev/null 2>&1; then primary_stopped=1; break; fi
  sleep 0.25
done
[[ "$primary_stopped" == "1" ]] || { echo "Primary API readiness remained available after process shutdown" >&2; exit 1; }
if curl -fsS --max-time 2 "${BASE_URL_PRIMARY%/api}/actuator/health/readiness" >/dev/null 2>&1; then
  echo "Primary API readiness remained reachable after process shutdown" >&2
  exit 1
fi
curl -fsS "${SECONDARY_BASE_URL%/api}/actuator/health/readiness" | jq -e '.status == "UP" and .components.brokerRelay.details.mode == "stomp-relay"' >/dev/null

echo "[6/7] Continue scoring through replica B while replica A is down"
second_delivery="$(jq -nc --arg innings "$innings_id" --arg striker "$STRIKER_ID" --arg non "$NON_STRIKER_ID" --arg bowler "$BOWLER_ID" '{inningsId:$innings,strikerId:$striker,nonStrikerId:$non,bowlerId:$bowler,overNumber:0,ballNumber:2,batRuns:1,extraRuns:0,extraType:null,wicketType:null}')"
request "$SECONDARY_BASE_URL" "$token_a" POST "/scoring/innings/$innings_id/deliveries" "$second_delivery" "X-Scorer-Lease: $lease_token" >/dev/null
snapshot="$(request "$SECONDARY_BASE_URL" "$token_a" GET "/public/innings/$innings_id")"
[[ "$(jq -r '.runs' <<<"$snapshot")" == "3" ]]
[[ "$(jq -r '.wickets' <<<"$snapshot")" == "0" ]]
[[ "$(jq -r '.legalBalls' <<<"$snapshot")" == "2" ]]

echo "[7/7] Require all replica-B viewers to observe both ordered events and latest REST version"
for attempt in {1..300}; do
  [[ -f "$WS_DONE_FILE" ]] && break
  if ! kill -0 "$ws_pid" 2>/dev/null; then cat "$tmp/ws.log" >&2; exit 1; fi
  sleep 0.1
done
[[ -f "$WS_DONE_FILE" ]] || { echo "Replica B STOMP viewers did not finish" >&2; cat "$tmp/ws.log" >&2; exit 1; }
cat "$tmp/ws.log"
jq -e '.ok == true and .crossReplicaFailover == true and .privateTopicParity == true and .recoveredEventVersion == .latestEventVersion' "$WS_OUTPUT_FILE" >/dev/null
echo "PASS: API replica B continued authenticated scoring and public/private STOMP fan-out after replica A shutdown"
