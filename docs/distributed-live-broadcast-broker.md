# Distributed live broadcast broker
## Why the relay is required
The Spring simple broker stores subscriptions inside one JVM. With multiple API replicas, a scoring command handled by replica A cannot fan out to viewers connected to replica B. Task #176 switches staging and production to a Spring STOMP broker relay backed by RabbitMQ while retaining the simple broker for local/CI runs unless explicitly enabled.
## Message flow
1. The scoring API commits the authoritative score projection.
2. The existing scoring publisher sends the same versioned event to existing public and private /topic destinations.
3. Spring's broker relay forwards topic messages to RabbitMQ's STOMP plugin.
4. RabbitMQ fans topic events out to subscribers connected through any API replica.
5. The existing inbound interceptor continues authorizing private subscriptions and active device sessions. Public topics remain anonymous and read-only.
6. The REST broadcast snapshot remains the source of truth after reconnect.
## Configuration
Set WEBSOCKET_BROKER_RELAY_ENABLED=true, host, port (61613), client/system login and passcode, and virtual host. Staging and production compose provision a private RabbitMQ service, enable the STOMP plugin, and wait for broker health before starting the API. Broker ports are not published on those hosts.
Use dedicated strong RABBITMQ_USERNAME and RABBITMQ_PASSWORD deployment secrets. Do not reuse database or JWT credentials. Local compose has development-only credentials and publishes STOMP/management ports on loopback only.
## Cross-replica publication ordering
Each API replica publishes committed score callbacks through `LiveScoreBroadcastPublicationGuard`. The callback carries the exact committed `state_version` separately from the delivery-event version. Before sending, the guard locks the innings row and reads the current authoritative projection. If the projection has advanced beyond the callback's captured version, the stale callback is discarded so it cannot pair a newer score with older `eventId`, `sequenceNo`, or `eventType` metadata; if the projection is behind, publication fails closed. Only an exact-version snapshot newer than the durable `broadcast_publication_cursors` value is sent to both private and public topics, then the cursor is advanced in the same database transaction. This serializes publishers across replicas and suppresses stale callbacks. If a broker send fails, the transaction rolls back and the cursor is not advanced. A process crash after broker acceptance but before the cursor transaction commits can still produce a duplicate on retry; clients must treat `eventVersion` as the monotonic deduplication key. This is ordered latest-snapshot publication, not an exactly-once event log. REST snapshots remain authoritative.

## Availability and recovery
- Spring's broker relay owns the STOMP system connection and reconnect lifecycle.
- The brokerRelay actuator health indicator follows Spring BrokerAvailabilityEvent notifications.
- With relay enabled, readiness is DOWN until the relay system connection is available and returns DOWN if the broker connection is lost. Container health checks prevent routing traffic to an API instance without a broker connection.
- With relay disabled, health reports UP for local simple-broker mode.
- Reconnecting viewers must fetch the latest broadcast snapshot before treating the stream as current.
## Boundaries
- RabbitMQ provides cross-replica topic fan-out; it does not make score mutations durable. PostgreSQL remains the source of truth.
- Existing score event versions and idempotency remain the ordering/deduplication contract. Clients should discard duplicate/stale versions and recover using REST snapshot.
- This does not claim exactly-once delivery. STOMP reconnects may require a fresh snapshot.
- Two-replica message delivery and broker restart/recovery still require dedicated staging certification in the reserved final test week.
- No production deployment or release tag is performed by this change.
## Local relay mode
Start docker compose up -d postgres rabbitmq, then run the API with relay enabled and host localhost, port 61613, client/system login cricpulse and passcode local-cricpulse-broker-password. The readiness endpoint reports brokerRelay UP only after the relay system connection is established.

## Deployment environment file additions

Before a staging or production deployment, add exactly one RABBITMQ_USERNAME and RABBITMQ_PASSWORD entry to the host-owned mode-0600 .env file. Use a dedicated non-guest account name and a randomly generated password of at least 20 characters. Host preflight rejects missing, duplicate, guest, short, and development-placeholder credentials before compose validation or deployment.

## Automated cross-replica public fan-out certification

The backend CI starts two API JVMs against the same PostgreSQL database and RabbitMQ STOMP broker. The real-wicket broadcast E2E performs all scoring commands through API replica A, while an anonymous public STOMP viewer subscribes through replica A and a second anonymous viewer subscribes through replica B before the first delivery is committed. Both viewers must receive the same ordered RUN_OUT and BOWLED event IDs, event versions, runs, wickets, and legal-ball counts. The test then reconnects a public viewer through replica B and verifies that the REST snapshot on the shared API state matches the latest committed event version and score. The same run also authenticates two independent match owners and subscribes them to the private innings topic through API replicas A and B. Both private viewers must receive the same ordered event IDs, versions, and score snapshots as the public viewers. A dedicated CI step then stops RabbitMQ, requires both API readiness probes to transition DOWN, restarts the broker, waits for both relay health indicators to return UP, and confirms the persisted public broadcast snapshot remains available. This is CI-level outage/readiness and snapshot-recovery evidence; it does not claim zero message interruption during the broker outage, production failover SLOs, or full staging network-partition certification.


## Automated API replica failover certification

The backend CI now runs `scripts/e2e-api-replica-failover.sh` with two API replicas sharing PostgreSQL and RabbitMQ:

- Creates an isolated match and obtains an active scorer lease through replica A.
- Connects an anonymous public viewer and two independently authenticated private viewers through replica B before scoring begins.
- Commits the first delivery through replica A and requires all three viewers on replica B to receive its committed event.
- Stops API replica A and verifies its readiness endpoint becomes unavailable while replica B remains ready with its RabbitMQ STOMP relay healthy.
- Commits the next delivery through replica B using the same persisted scorer lease. This proves that scoring writes continue after the original API replica is lost.
- Requires the same replica-B public and private subscriptions to receive both ordered event IDs and versions, without duplicate or missing events.
- Fetches the authoritative REST snapshot through replica B and compares its score and event version with the last STOMP event.

This is a deterministic two-replica process-failure test against CI PostgreSQL and RabbitMQ. It does not establish a production failover SLO, test loss of the shared PostgreSQL or RabbitMQ service, or replace staging checks with real browsers, mobile devices, OBS, vMix, and network interruption.

## Network partition and live viewer reconnect certification

Backend CI routes API replica B's RabbitMQ STOMP relay through a dedicated Toxiproxy TCP proxy while replica A remains connected directly to RabbitMQ. The network-fault E2E applies a 350ms latency toxic with jitter, then a full-duplex timeout toxic to blackhole the broker link. It requires the relay readiness indicator to withdraw during the partition and return UP after both toxics are removed. The test checks that PostgreSQL-backed public broadcast state remains readable throughout, then creates a fresh anonymous STOMP WebSocket connection, completes CONNECT/SUBSCRIBE, and compares the recovered REST snapshot version before and after reconnect.

The Node reconnect check also exercises the client monotonic-version acceptance contract: duplicate and lower event versions are rejected, while a strictly newer version is accepted. This is a controlled TCP latency/blackhole CI certification; Toxiproxy does not simulate RF/mobile packet loss, and the test is not a production latency SLO or a substitute for real OBS/vMix and mobile-network acceptance.
