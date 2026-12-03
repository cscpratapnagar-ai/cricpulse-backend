#!/usr/bin/env bash
set -euo pipefail

API_BASE_URL="${API_BASE_URL:-http://localhost:8081/api}"
PROXY_ADMIN_URL="${PROXY_ADMIN_URL:-http://localhost:8474}"
: "${MATCH_ID:?MATCH_ID is required}"
: "${GITHUB_STEP_SUMMARY:?GITHUB_STEP_SUMMARY is required}"

tmp="$(mktemp -d)"
cleanup() {
  curl -fsS -X DELETE "$PROXY_ADMIN_URL/proxies/cricpulse-api-b/toxics/broker-blackhole-upstream" >/dev/null 2>&1 || true
  curl -fsS -X DELETE "$PROXY_ADMIN_URL/proxies/cricpulse-api-b/toxics/broker-blackhole-downstream" >/dev/null 2>&1 || true
  curl -fsS -X DELETE "$PROXY_ADMIN_URL/proxies/cricpulse-api-b/toxics/relay-latency" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

proxy_url="$PROXY_ADMIN_URL/proxies/cricpulse-api-b"
readiness_url="${API_BASE_URL%/api}/actuator/health/readiness"
state_url="$API_BASE_URL/public/matches/$MATCH_ID/broadcast-state"

echo "[1/5] Verify replica B is healthy through the network fault proxy"
curl -fsS "$readiness_url" | jq -e '.status == "UP" and .components.brokerRelay.details.mode == "stomp-relay"' >/dev/null
curl -fsS "$state_url" > "$tmp/before.json"
jq -e --arg match "$MATCH_ID" '.match.id == $match and (.innings | type == "array")' "$tmp/before.json" >/dev/null

echo "[2/5] Inject broker-link latency and verify REST snapshot remains readable"
curl -fsS -X POST "$proxy_url/toxics" -H 'Content-Type: application/json' \
  --data '{"name":"relay-latency","type":"latency","stream":"downstream","toxicity":1.0,"attributes":{"latency":350,"jitter":100}}' >/dev/null
curl -fsS "$state_url" > "$tmp/latency.json"
jq -e --arg match "$MATCH_ID" '.match.id == $match and (.innings | type == "array")' "$tmp/latency.json" >/dev/null
curl -fsS -X DELETE "$proxy_url/toxics/relay-latency" >/dev/null

echo "[3/5] Blackhole both broker-link directions and require readiness to withdraw"
curl -fsS -X POST "$proxy_url/toxics" -H 'Content-Type: application/json' \
  --data '{"name":"broker-blackhole-upstream","type":"timeout","stream":"upstream","toxicity":1.0,"attributes":{"timeout":0}}' >/dev/null
curl -fsS -X POST "$proxy_url/toxics" -H 'Content-Type: application/json' \
  --data '{"name":"broker-blackhole-downstream","type":"timeout","stream":"downstream","toxicity":1.0,"attributes":{"timeout":0}}' >/dev/null
broker_down=false
for attempt in {1..45}; do
  if ! curl -fsS --max-time 2 "$readiness_url" | jq -e '.status == "UP" and .components.brokerRelay.status == "UP"' >/dev/null 2>&1; then
    broker_down=true
    break
  fi
  sleep 1
done
[[ "$broker_down" == true ]] || { echo "Replica B readiness did not withdraw during broker network blackhole" >&2; exit 1; }
echo "PASS: broker network partition caused relay readiness withdrawal"

echo "[4/5] Heal the network and require relay readiness recovery"
curl -fsS -X DELETE "$proxy_url/toxics/broker-blackhole-upstream" >/dev/null
curl -fsS -X DELETE "$proxy_url/toxics/broker-blackhole-downstream" >/dev/null
recovered=false
for attempt in {1..90}; do
  if curl -fsS --max-time 2 "$readiness_url" | jq -e '.status == "UP" and .components.brokerRelay.details.mode == "stomp-relay"' >/dev/null 2>&1; then
    recovered=true
    break
  fi
  sleep 2
done
[[ "$recovered" == true ]] || { echo "Replica B relay did not recover after network healing" >&2; exit 1; }
curl -fsS "$state_url" > "$tmp/after.json"
jq -e --arg match "$MATCH_ID" '.match.id == $match and (.innings | type == "array")' "$tmp/after.json" >/dev/null

echo "[5/5] Create an isolated innings, reconnect a public STOMP viewer and verify snapshot recovery"
: "${EMAIL:?EMAIL is required}"
: "${PASSWORD:?PASSWORD is required}"
: "${TEAM_A_ID:?TEAM_A_ID is required}"
: "${TEAM_B_ID:?TEAM_B_ID is required}"
: "${STRIKER_ID:?STRIKER_ID is required}"
: "${NON_STRIKER_ID:?NON_STRIKER_ID is required}"
: "${BOWLER_ID:?BOWLER_ID is required}"

cookie_jar="$tmp/reconnect.cookies"
curl -fsS -c "$cookie_jar" "$API_BASE_URL/auth/csrf" >/dev/null
csrf="$(awk '$6 == "XSRF-TOKEN" { value=$7 } END { print value }' "$cookie_jar")"
[[ -n "$csrf" ]] || { echo "CSRF cookie missing for reconnect fixture owner" >&2; exit 1; }
curl -fsS -b "$cookie_jar" -c "$cookie_jar" -X POST "$API_BASE_URL/auth/login" \
  -H 'Content-Type: application/json' -H "X-XSRF-TOKEN: $csrf" \
  --data "$(jq -nc --arg email "$EMAIL" --arg password "$PASSWORD" '{email:$email,password:$password}')" >/dev/null
access_token="$(awk '$6 == "CRICPULSE_ACCESS" { value=$7 } END { print value }' "$cookie_jar")"
[[ -n "$access_token" ]] || { echo "Access cookie missing for reconnect fixture owner" >&2; exit 1; }

api_request() {
  local method="$1" path="$2" body="${3:-}" status
  local -a args=(-sS -o "$tmp/reconnect-response.json" -w '%{http_code}' -X "$method" "$API_BASE_URL$path" \
    -H "Authorization: Bearer $access_token" -H 'Content-Type: application/json')
  [[ -z "$body" ]] || args+=(--data "$body")
  status="$(curl "${args[@]}")"
  if [[ ! "$status" =~ ^2[0-9][0-9]$ ]]; then
    echo "Reconnect fixture $method $path returned HTTP $status" >&2
    cat "$tmp/reconnect-response.json" >&2
    exit 1
  fi
  cat "$tmp/reconnect-response.json"
}
match="$(api_request POST /matches "$(jq -nc --arg a "$TEAM_A_ID" --arg b "$TEAM_B_ID" --arg name "CricPulse network reconnect $(date -u +%s)" '{name:$name,teamAId:$a,teamBId:$b,format:"CUSTOM",totalOvers:4}')")"
reconnect_match_id="$(jq -r '.id // empty' <<<"$match")"
[[ -n "$reconnect_match_id" && "$reconnect_match_id" != null ]]
for player in "$STRIKER_ID" "$NON_STRIKER_ID"; do
  api_request POST "/matches/$reconnect_match_id/playing-xi" "$(jq -nc --arg team "$TEAM_A_ID" --arg player "$player" '{teamId:$team,playerId:$player,captain:false,viceCaptain:false,wicketKeeper:false}')" >/dev/null
done
api_request POST "/matches/$reconnect_match_id/playing-xi" "$(jq -nc --arg team "$TEAM_B_ID" --arg player "$BOWLER_ID" '{teamId:$team,playerId:$player,captain:false,viceCaptain:false,wicketKeeper:false}')" >/dev/null
api_request POST "/matches/$reconnect_match_id/toss" "$(jq -nc --arg match "$reconnect_match_id" --arg team "$TEAM_A_ID" '{matchId:$match,winnerTeamId:$team,decision:"BAT"}')" >/dev/null
innings="$(api_request POST /scoring/innings "$(jq -nc --arg match "$reconnect_match_id" --arg team "$TEAM_A_ID" --arg striker "$STRIKER_ID" --arg non "$NON_STRIKER_ID" --arg bowler "$BOWLER_ID" '{matchId:$match,inningsNumber:1,battingTeamId:$team,strikerId:$striker,nonStrikerId:$non,currentBowlerId:$bowler}')")"
innings_id="$(jq -r '.id // .inningsId // empty' <<<"$innings")"
[[ -n "$innings_id" && "$innings_id" != null ]]
api_request POST "/scoring/innings/$innings_id/opening" "$(jq -nc --arg striker "$STRIKER_ID" --arg non "$NON_STRIKER_ID" --arg bowler "$BOWLER_ID" '{strikerId:$striker,nonStrikerId:$non,bowlerId:$bowler}')" >/dev/null
export WS_URL="${API_BASE_URL%/api}/ws"
export WS_URL="${WS_URL/http:\/\//ws:\/\/}"
export WS_URL="${WS_URL/https:\/\//wss:\/\/}"
export API_BASE_URL INNINGS_ID="$innings_id"
node scripts/e2e-network-reconnect.mjs

{
  echo "## Network failure and live reconnect certification"
  echo
  echo "- Toxiproxy latency: 350ms + 100ms jitter; REST broadcast snapshot remained readable."
  echo "- Full-duplex broker-link blackhole: API replica B readiness withdrew."
  echo "- Network healing: Spring STOMP relay reconnected and readiness returned UP."
  echo "- Public STOMP viewer: reconnected and re-subscribed; REST snapshot version remained authoritative."
  echo "- Duplicate and stale event versions: monotonic cursor rejected replay and out-of-order versions."
  echo
  echo "This is a controlled CI network-fault test, not a production packet-loss SLO or physical mobile/OBS network acceptance."
} >> "$GITHUB_STEP_SUMMARY"

echo "PASS: broker network interruption, relay recovery, STOMP viewer reconnect and snapshot consistency"
