# Tournament PostgreSQL concurrency and lifecycle certification

## Scope

Tournament-scoped write requests must serialize across all API replicas. The controller uses a PostgreSQL row-level lock on the owning `tournaments` row, held for the full Spring transaction. This prevents concurrent requests from independently reading the same fixture set and inserting duplicate round-robin pairs.

The lock is acquired by the following write paths before reading mutable tournament state:

- `PATCH /api/tournaments/{id}`
- `PATCH /api/tournaments/{id}/status`
- `POST /api/tournaments/{id}/teams/{teamId}`
- `DELETE /api/tournaments/{id}/teams/{teamId}`
- `POST /api/tournaments/{id}/matches/{matchId}`
- `POST /api/tournaments/{id}/fixtures/generate`
- `POST /api/tournaments/{id}/fixtures/{matchId}/schedule`
- `POST /api/tournaments/{id}/playoffs/progress`

The database transaction remains the atomicity boundary: if any fixture insert fails, the transaction rolls back both the generated match rows and tournament-match links.

## CI regression

`scripts/e2e-tournament-hardening.sh` now starts two fixture-generation HTTP requests concurrently against the same empty disposable DRAFT tournament. It verifies:

1. Both HTTP requests complete successfully.
2. The sum of both `generated` counters equals exactly `N × (N - 1) / 2`.
3. The sum of both `skipped` counters accounts for every pair.
4. Both responses report the same expected pair total.
5. PostgreSQL-backed fixture listing contains exactly one fixture per unordered team pair.
6. The existing reverse-order duplicate, retry/idempotency, invalid stage, duplicate registration, past schedule, points-table and qualification checks still pass.

## UI / manual test routing

Open the organizer UI and use a disposable tournament:

| Screen / route | Action | Expected result |
| --- | --- | --- |
| `/tournaments/{id}` | Open a DRAFT tournament with at least two registered teams | Tournament overview loads |
| `/tournaments/{id}/fixtures` (fixture section from tournament workspace) | Trigger fixture generation twice rapidly from two browser sessions or API clients | Only one fixture per unordered team pair is persisted |
| `/tournaments/{id}/fixtures` | Refresh after both requests finish | Fixture count remains `N × (N - 1) / 2` |
| `/tournaments/{id}/status` (status action in overview) | Activate with missing teams/fixtures, then with prerequisites | Invalid activation is rejected; valid DRAFT → ACTIVE succeeds |
| `/tournaments/{id}/fixtures/{matchId}/schedule` (schedule action on fixture row) | Submit a past time and an exact-time conflict | HTTP 400 / 409 and original database values remain unchanged |
| `/tournaments/{id}/points-table` | Re-open standings after completed match result changes | Played/win/loss/points/NRR are recalculated from current completed league fixtures |

> The route strings above identify the corresponding API resources where applicable; the actual organizer UI uses the tournament workspace and fixture-row actions rather than standalone pages for every API endpoint.

## Local verification

```bash
mvn -B -ntp test
bash -n scripts/e2e-tournament-hardening.sh
bash -n scripts/e2e-tournament-scheduling-hardening.sh
```

The full integration workflow additionally boots PostgreSQL and two API replicas; its E2E step is the authoritative concurrent-request check.