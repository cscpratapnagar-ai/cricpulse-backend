#!/usr/bin/env bash
set -euo pipefail

BASE_URL="${BASE_URL:-http://localhost:8080/api}"
: "${MATCH_ID:?MATCH_ID is required}"
: "${BROKER_CONTAINER:?BROKER_CONTAINER is required}"
: "${GITHUB_STEP_SUMMARY:?GITHUB_STEP_SUMMARY is required}"
: "${API_A_READINESS_URL:?API_A_READINESS_URL is required}"
: "${API_B_READINESS_URL:?API_B_READINESS_URL is required}"

DOWN_TIMEOUT_SECONDS="${DOWN_TIMEOUT_SECONDS:-45}"
RECOVERY_TIMEOUT_SECONDS="${RECOVERY_TIMEOUT_SECONDS:-180}"
for value in "$DOWN_TIMEOUT_SECONDS" "$RECOVERY_TIMEOUT_SECONDS"; do
  [[ "$value" =~ ^[0-9]+$ ]] || { echo "Timeout values must be positive integers" >&2; exit 1; }
done
(( DOWN_TIMEOUT_SECONDS >= 5 && DOWN_TIMEOUT_SECONDS <= 180 )) || { echo "DOWN_TIMEOUT_SECONDS must be 5..180" >&2; exit 1; }
(( RECOVERY_TIMEOUT_SECONDS >= 10 && RECOVERY_TIMEOUT_SECONDS <= 600 )) || { echo "RECOVERY_TIMEOUT_SECONDS must be 10..600" >&2; exit 1; }

tmp="$(mktemp -d)"
broker_stopped=0
cleanup() {
  if [[ "$broker_stopped" == "1" ]]; then
    echo "Safety cleanup: ensuring RabbitMQ is started" >&2
    docker start "$BROKER_CONTAINER" >/dev/null 2>&1 || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

state_url="$BASE_URL/public/matches/$MATCH_ID/broadcast-state"
snapshot_fingerprint() {
  local output="$1"
  curl -fsS --max-time 10 "$state_url" > "$output"
  jq -ce '
    [.innings[] | (.score // .) |
      select(.inningsId != null and .eventVersion != null) |
      {inningsId, eventVersion, runs, wickets, legalBalls}
    ] | sort_by(.inningsId)
  ' "$output"
}

relay_status() {
  local url="$1" output="$2"
  curl -sS --max-time 5 "$url" -o "$output" || true
  jq -r '.components.brokerRelay.status // "UNKNOWN"' "$output" 2>/dev/null || printf 'UNKNOWN\n'
}

echo "[1/5] Capture authoritative score projection and verify both relays are healthy"
before="$(snapshot_fingerprint "$tmp/snapshot-before.json")"
[[ "$(jq 'length' <<<"$before")" -gt 0 ]] || { echo "No versioned innings found in the broadcast snapshot" >&2; exit 1; }
for url in "$API_A_READINESS_URL" "$API_B_READINESS_URL"; do
  curl -fsS --max-time 5 "$url" | jq -e '.status == "UP" and .components.brokerRelay.status == "UP" and .components.brokerRelay.details.mode == "stomp-relay"' >/dev/null
  echo "PASS: relay ready at $url"
done

echo "[2/5] Stop RabbitMQ and require both API relays to withdraw readiness"
outage_started_ms="$(date +%s%3N)"
docker stop "$BROKER_CONTAINER" >/dev/null
broker_stopped=1
down_a=0
down_b=0
for attempt in $(seq 1 "$DOWN_TIMEOUT_SECONDS"); do
  status_a="$(relay_status "$API_A_READINESS_URL" "$tmp/readiness-a-down.json")"
  status_b="$(relay_status "$API_B_READINESS_URL" "$tmp/readiness-b-down.json")"
  [[ "$status_a" == "DOWN" ]] && down_a=1
  [[ "$status_b" == "DOWN" ]] && down_b=1
  if [[ "$down_a" == "1" && "$down_b" == "1" ]]; then break; fi
  sleep 1
done
[[ "$down_a" == "1" && "$down_b" == "1" ]] || {
  echo "FAIL: both relay health components did not report DOWN (A=$down_a B=$down_b)" >&2
  cat "$tmp/readiness-a-down.json" "$tmp/readiness-b-down.json" >&2 || true
  exit 1
}
echo "PASS: both API replicas explicitly reported brokerRelay DOWN"

echo "[3/5] Verify PostgreSQL-backed public snapshot remains readable and unchanged during broker outage"
during="$(snapshot_fingerprint "$tmp/snapshot-during.json")"
[[ "$during" == "$before" ]] || {
  echo "FAIL: authoritative score projection changed or became unreadable during broker outage" >&2
  diff -u <(jq . <<<"$before") <(jq . <<<"$during") >&2 || true
  exit 1
}
echo "PASS: REST snapshot remains available and version-identical while RabbitMQ is stopped"

echo "[4/5] Restart RabbitMQ and require both STOMP relays to recover"
docker start "$BROKER_CONTAINER" >/dev/null
broker_stopped=0
recovered=0
for attempt in $(seq 1 "$RECOVERY_TIMEOUT_SECONDS"); do
  if curl -fsS --max-time 5 "$API_A_READINESS_URL" > "$tmp/readiness-a-up.json" 2>/dev/null &&
     curl -fsS --max-time 5 "$API_B_READINESS_URL" > "$tmp/readiness-b-up.json" 2>/dev/null &&
     jq -e '.status == "UP" and .components.brokerRelay.status == "UP" and .components.brokerRelay.details.mode == "stomp-relay"' "$tmp/readiness-a-up.json" >/dev/null &&
     jq -e '.status == "UP" and .components.brokerRelay.status == "UP" and .components.brokerRelay.details.mode == "stomp-relay"' "$tmp/readiness-b-up.json" >/dev/null; then
    recovered=1
    break
  fi
  sleep 1
done
[[ "$recovered" == "1" ]] || {
  echo "FAIL: both API replicas did not restore STOMP relay readiness within ${RECOVERY_TIMEOUT_SECONDS}s" >&2
  cat "$tmp/readiness-a-up.json" "$tmp/readiness-b-up.json" >&2 || true
  exit 1
}
echo "PASS: both API replicas restored brokerRelay UP after RabbitMQ restart"

echo "[5/5] Verify authoritative public snapshot still matches its pre-outage version and score"
after="$(snapshot_fingerprint "$tmp/snapshot-after.json")"
[[ "$after" == "$before" ]] || {
  echo "FAIL: authoritative score projection changed across broker restart" >&2
  diff -u <(jq . <<<"$before") <(jq . <<<"$after") >&2 || true
  exit 1
}
outage_ended_ms="$(date +%s%3N)"
recovery_ms=$((outage_ended_ms - outage_started_ms))

{
  echo "## RabbitMQ broker restart and relay recovery certification"
  echo
  echo "- API replica A brokerRelay: UP → DOWN → UP"
  echo "- API replica B brokerRelay: UP → DOWN → UP"
  echo "- Versioned innings in authoritative snapshot: $(jq 'length' <<<"$after")"
  echo "- Public snapshot remained readable and version-identical during outage: yes"
  echo "- Public snapshot remained version-identical after broker restart: yes"
  echo "- Observed broker stop-to-both-relays-ready duration: ${recovery_ms} ms"
  echo
  echo "This certifies broker process restart, relay health recovery and PostgreSQL snapshot continuity in CI. It does not claim uninterrupted STOMP delivery during the outage or a production recovery SLO."
} >> "$GITHUB_STEP_SUMMARY"

echo "PASS: RabbitMQ outage, explicit relay DOWN/UP transitions and authoritative snapshot continuity"
