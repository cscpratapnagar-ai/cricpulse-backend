#!/usr/bin/env bash
set -euo pipefail

BASE_URL="${BASE_URL:-http://localhost:8080/api}"
SECONDARY_BASE_URL="${SECONDARY_BASE_URL:-http://localhost:8081/api}"
: "${GITHUB_STEP_SUMMARY:?GITHUB_STEP_SUMMARY is required}"
: "${BROKER_CONTAINER:?BROKER_CONTAINER is required}"
: "${API_A_READINESS_URL:?API_A_READINESS_URL is required}"
: "${API_B_READINESS_URL:?API_B_READINESS_URL is required}"
: "${EMAIL:?EMAIL is required}"
: "${OWNER_B_EMAIL:?OWNER_B_EMAIL is required}"
: "${PASSWORD:?PASSWORD is required}"
: "${TEAM_A_ID:?TEAM_A_ID is required}"
: "${TEAM_B_ID:?TEAM_B_ID is required}"
: "${STRIKER_ID:?STRIKER_ID is required}"
: "${NON_STRIKER_ID:?NON_STRIKER_ID is required}"
: "${BOWLER_ID:?BOWLER_ID is required}"

command -v curl >/dev/null
command -v jq >/dev/null
command -v node >/dev/null
command -v docker >/dev/null

tmp="$(mktemp -d)"
monitor_pid=""
broker_stopped=0
cleanup() {
  if [[ "$broker_stopped" == "1" ]]; then
    docker start "$BROKER_CONTAINER" >/dev/null 2>&1 || true
  fi
  if [[ -n "$monitor_pid" ]]; then
    kill "$monitor_pid" 2>/dev/null || true
    wait "$monitor_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

login_token() {
  local email="$1" jar="$2" csrf token status
  curl -fsS -b "$jar" -c "$jar" "$BASE_URL/auth/csrf" >/dev/null
  csrf="$(awk '$6 == "XSRF-TOKEN" { value=$7 } END { print value }' "$jar")"
  [[ -n "$csrf" ]] || { echo "CSRF cookie missing for $email" >&2; return 1; }
  status="$(curl -sS -b "$jar" -c "$jar" -o "$tmp/login.json" -w '%{http_code}' \
    -X POST "$BASE_URL/auth/login" -H 'Content-Type: application/json' \
    -H "X-XSRF-TOKEN: $csrf" \
    --data "$(jq -nc --arg email "$email" --arg password "$PASSWORD" '{email:$email,password:$password}')")"
  [[ "$status" == "200" ]] || { echo "Login failed for $email (HTTP $status)" >&2; cat "$tmp/login.json" >&2; return 1; }
  token="$(awk '$6 == "CRICPULSE_ACCESS" { value=$7 } END { print value }' "$jar")"
  [[ -n "$token" ]] || { echo "HttpOnly access cookie missing for $email" >&2; return 1; }
  printf '%s' "$token"
}

request() {
  local base="$1" token="$2" method="$3" path="$4" body="${5:-}" header="${6:-}" status
  local -a args=(-sS --max-time 15 -o "$tmp/response.json" -w '%{http_code}' -X "$method" "$base$path"
    -H "Authorization: Bearer $token" -H 'Content-Type: application/json')
  [[ -n "$header" ]] && args+=(-H "$header")
  [[ -n "$body" ]] && args+=(--data "$body")
  status="$(curl "${args[@]}")"
  if [[ ! "$status" =~ ^2[0-9][0-9]$ ]]; then
    echo "FAIL: $method $base$path returned HTTP $status" >&2
    cat "$tmp/response.json" >&2
    exit 1
  fi
  cat "$tmp/response.json"
}

relay_status() {
  local url="$1" output="$2"
  curl -sS --max-time 5 "$url" -o "$output" || true
  jq -r '.components.brokerRelay.status // "UNKNOWN"' "$output" 2>/dev/null || printf 'UNKNOWN\n'
}

wait_for_relays() {
  local expected="$1" timeout="$2" a b
  local deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    a="$(relay_status "$API_A_READINESS_URL" "$tmp/relay-a.json")"
    b="$(relay_status "$API_B_READINESS_URL" "$tmp/relay-b.json")"
    if [[ "$a" == "$expected" && "$b" == "$expected" ]]; then
      echo "PASS: both API broker relays are $expected"
      return 0
    fi
    sleep 1
  done
  echo "Both API broker relays did not reach $expected within ${timeout}s (A=$a B=$b)" >&2
  cat "$tmp/relay-a.json" "$tmp/relay-b.json" >&2 || true
  return 1
}

echo "[1/7] Confirm both API replicas and RabbitMQ STOMP relays are healthy"
for url in "$API_A_READINESS_URL" "$API_B_READINESS_URL"; do
  curl -fsS --max-time 5 "$url" | jq -e '.status == "UP" and .components.brokerRelay.status == "UP" and .components.brokerRelay.details.mode == "stomp-relay"' >/dev/null
done

echo "[2/7] Authenticate two independent team owners"
token_a="$(login_token "$EMAIL" "$tmp/owner-a.cookies")"
token_b="$(login_token "$OWNER_B_EMAIL" "$tmp/owner-b.cookies")"

echo "[3/7] Create a disposable match and innings"
match="$(request "$BASE_URL" "$token_a" POST "/matches" "$(jq -nc --arg a "$TEAM_A_ID" --arg b "$TEAM_B_ID" --arg name "CricPulse live STOMP reconnect $(date -u +%s)" '{name:$name,teamAId:$a,teamBId:$b,format:"CUSTOM",totalOvers:4}')")"
match_id="$(jq -r '.id // empty' <<<"$match")"
[[ -n "$match_id" && "$match_id" != null ]] || { echo "Match ID missing" >&2; exit 1; }
for player in "$STRIKER_ID" "$NON_STRIKER_ID"; do
  request "$BASE_URL" "$token_a" POST "/matches/$match_id/playing-xi" \
    "$(jq -nc --arg team "$TEAM_A_ID" --arg player "$player" '{teamId:$team,playerId:$player,captain:false,viceCaptain:false,wicketKeeper:false}')" >/dev/null
done
request "$BASE_URL" "$token_b" POST "/matches/$match_id/playing-xi" \
  "$(jq -nc --arg team "$TEAM_B_ID" --arg player "$BOWLER_ID" '{teamId:$team,playerId:$player,captain:false,viceCaptain:false,wicketKeeper:false}')" >/dev/null
request "$BASE_URL" "$token_a" POST "/matches/$match_id/toss" \
  "$(jq -nc --arg match "$match_id" --arg team "$TEAM_A_ID" '{matchId:$match,winnerTeamId:$team,decision:"BAT"}')" >/dev/null
innings="$(request "$BASE_URL" "$token_a" POST "/scoring/innings" \
  "$(jq -nc --arg match "$match_id" --arg team "$TEAM_A_ID" --arg striker "$STRIKER_ID" --arg non "$NON_STRIKER_ID" --arg bowler "$BOWLER_ID" '{matchId:$match,inningsNumber:1,battingTeamId:$team,strikerId:$striker,nonStrikerId:$non,currentBowlerId:$bowler}')")"
innings_id="$(jq -r '.id // .inningsId // empty' <<<"$innings")"
[[ -n "$innings_id" && "$innings_id" != null ]] || { echo "Innings ID missing" >&2; exit 1; }
request "$BASE_URL" "$token_a" POST "/scoring/innings/$innings_id/opening" \
  "$(jq -nc --arg striker "$STRIKER_ID" --arg non "$NON_STRIKER_ID" --arg bowler "$BOWLER_ID" '{strikerId:$striker,nonStrikerId:$non,bowlerId:$bowler}')" >/dev/null
lease_token="$(cat /proc/sys/kernel/random/uuid)"
request "$BASE_URL" "$token_a" POST "/scoring/innings/$innings_id/lease" \
  "$(jq -nc --arg token "$lease_token" '{leaseToken:$token}')" >/dev/null

echo "[4/7] Connect two viewers BEFORE stopping RabbitMQ"
export WS_URL_A="${BASE_URL%/api}/ws"
export WS_URL_B="${SECONDARY_BASE_URL%/api}/ws"
export WS_URL_A="${WS_URL_A/http:\/\//ws:\/\/}"
export WS_URL_A="${WS_URL_A/https:\/\//wss:\/\/}"
export WS_URL_B="${WS_URL_B/http:\/\//ws:\/\/}"
export WS_URL_B="${WS_URL_B/https:\/\//wss:\/\/}"
export API_BASE_URL_A="$BASE_URL"
export API_BASE_URL_B="$SECONDARY_BASE_URL"
export INNINGS_ID="$innings_id"
export WS_READY_FILE="$tmp/viewers-ready"
export WS_DISCONNECTED_FILE="$tmp/viewers-disconnected"
export WS_ALLOW_RECONNECT_FILE="$tmp/allow-reconnect"
export WS_RECOVERED_FILE="$tmp/viewers-recovered"
export WS_DONE_FILE="$tmp/scoring-done"
export WS_OUTPUT_FILE="$tmp/viewer-result.json"
node scripts/e2e-rabbitmq-stomp-recovery.mjs >"$tmp/viewers.log" 2>&1 &
monitor_pid=$!
for attempt in {1..200}; do
  [[ -f "$WS_READY_FILE" ]] && break
  if ! kill -0 "$monitor_pid" 2>/dev/null; then cat "$tmp/viewers.log" >&2; exit 1; fi
  sleep 0.1
done
[[ -f "$WS_READY_FILE" ]] || { echo "Initial viewers did not connect and subscribe" >&2; cat "$tmp/viewers.log" >&2; exit 1; }

echo "[5/7] Restart RabbitMQ while both original viewer sockets are live"
docker stop "$BROKER_CONTAINER" >/dev/null
broker_stopped=1
wait_for_relays DOWN 45
for attempt in {1..450}; do
  [[ -f "$WS_DISCONNECTED_FILE" ]] && break
  if ! kill -0 "$monitor_pid" 2>/dev/null; then cat "$tmp/viewers.log" >&2; exit 1; fi
  sleep 0.1
done
[[ -f "$WS_DISCONNECTED_FILE" ]] || { echo "Original viewer sockets did not both disconnect during broker restart" >&2; cat "$tmp/viewers.log" >&2; exit 1; }
echo "PASS: both original STOMP viewer sessions disconnected during broker outage"

echo "[6/7] Restart RabbitMQ, wait for both relays, then allow viewers to reconnect"
docker start "$BROKER_CONTAINER" >/dev/null
broker_stopped=0
wait_for_relays UP 180
touch "$WS_ALLOW_RECONNECT_FILE"
for attempt in {1..1500}; do
  [[ -f "$WS_RECOVERED_FILE" ]] && break
  if ! kill -0 "$monitor_pid" 2>/dev/null; then cat "$tmp/viewers.log" >&2; exit 1; fi
  sleep 0.1
done
[[ -f "$WS_RECOVERED_FILE" ]] || { echo "Original viewers did not reconnect/resubscribe" >&2; cat "$tmp/viewers.log" >&2; exit 1; }

echo "[7/7] Commit a new scoring event and verify fan-out, deduplication and REST parity"
delivery="$(jq -nc --arg innings "$innings_id" --arg striker "$STRIKER_ID" --arg non "$NON_STRIKER_ID" --arg bowler "$BOWLER_ID" \
  '{inningsId:$innings,strikerId:$striker,nonStrikerId:$non,bowlerId:$bowler,overNumber:0,ballNumber:1,batRuns:2,extraRuns:0,extraType:null,wicketType:null}')"
request "$BASE_URL" "$token_a" POST "/scoring/innings/$innings_id/deliveries" "$delivery" "X-Scorer-Lease: $lease_token" >/dev/null
touch "$WS_DONE_FILE"
for attempt in {1..300}; do
  if ! kill -0 "$monitor_pid" 2>/dev/null; then break; fi
  sleep 0.1
done
if kill -0 "$monitor_pid" 2>/dev/null; then
  echo "STOMP recovery monitor did not finish within 30 seconds" >&2
  cat "$tmp/viewers.log" >&2
  exit 1
fi
if ! wait "$monitor_pid"; then
  monitor_pid=""
  cat "$tmp/viewers.log" >&2
  cat "$WS_OUTPUT_FILE" >&2 || true
  exit 1
fi
monitor_pid=""
cat "$tmp/viewers.log"
jq -e '.ok == true and .originalViewerSocketsDisconnectedDuringBrokerRestart == true and .originalViewersReconnectedAndResubscribed == true and .exactlyOnePostReconnectEventPerViewer == true and .crossReplicaEventParity == true and .restSnapshotsAgree == true' "$WS_OUTPUT_FILE" >/dev/null

{
  echo "## RabbitMQ restart: automatic live STOMP viewer recovery certification"
  echo
  echo "- Two viewers subscribed before the broker was stopped: passed"
  echo "- Both original WebSocket sessions disconnected during broker outage: passed"
  echo "- RabbitMQ restarted and both API relay readiness checks returned UP: passed"
  echo "- The same two viewers reconnected and re-subscribed automatically: passed"
  echo "- Exactly one new event with matching eventId/eventVersion reached both viewers: passed"
  echo "- Both REST snapshots matched the recovered live event: passed"
  echo
  echo "This certifies controlled CI recovery after a RabbitMQ broker restart; it does not claim uninterrupted delivery while RabbitMQ is unavailable."
} >> "$GITHUB_STEP_SUMMARY"

echo "PASS: original STOMP viewers disconnected, reconnected and received identical live scoring events after RabbitMQ restart"
