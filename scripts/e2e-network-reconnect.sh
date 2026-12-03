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

echo "[5/5] Reconnect a public STOMP viewer and verify authoritative snapshot recovery"
innings_id="$(jq -r '.innings[0].id // empty' "$tmp/after.json")"
[[ -n "$innings_id" && "$innings_id" != null ]] || { echo "No innings available for reconnect certification" >&2; exit 1; }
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
