# Tournament PostgreSQL concurrency and lifecycle certification

## Scope

Tournament-scoped write requests serialize across all API replicas. The controller uses a PostgreSQL row-level lock on the owning `tournaments` row, held for the full Spring transaction. This prevents concurrent requests from independently reading the same fixture set and inserting duplicate round-robin pairs.

The lock is acquired by these write paths before reading mutable tournament state:

- `PATCH /api/tournaments/{id}`
- `PATCH /api/tournaments/{id}/status`
- `POST /api/tournaments/{id}/teams/{teamId}`
- `DELETE /api/tournaments/{id}/teams/{teamId}`
- `POST /api/tournaments/{id}/matches/{matchId}`
- `POST /api/tournaments/{id}/fixtures/generate`
- `POST /api/tournaments/{id}/fixtures/{matchId}/schedule`
- `POST /api/tournaments/{id}/playoffs/progress`

The database transaction remains the atomicity boundary: if any fixture insert fails, the transaction rolls back both generated match rows and tournament-match links.

## CI regression

`scripts/e2e-tournament-hardening.sh` sends two fixture-generation HTTP requests concurrently to separate API replicas sharing the same PostgreSQL database. It verifies:

1. Both HTTP requests complete successfully.
2. The sum of both `generated` counters equals exactly `N × (N - 1) / 2`.
3. The sum of both `skipped` counters accounts for every pair.
4. Both responses report the same expected pair total.
5. PostgreSQL-backed fixture listing contains exactly one fixture per unordered team pair.
6. Reverse-order duplicate, retry/idempotency, invalid stage, duplicate registration, past schedule, points-table and qualification checks still pass.

## UI test routing and manual checks

Use a disposable DRAFT tournament with at least two registered teams. Open the organizer's tournament workspace and test these user-visible screens/actions:

| UI location | Action | Expected result |
| --- | --- | --- |
| Tournament workspace: `/tournaments/{tournamentId}` | Open a DRAFT tournament | Overview and current status load |
| Tournament workspace → Teams | Confirm at least two teams are registered | Teams list matches the backend response |
| Tournament workspace → Fixtures | Trigger Generate Fixtures from two sessions close together | Exactly one fixture per unordered pair is created |
| Tournament workspace → Fixtures | Refresh both sessions | Fixture count remains `N × (N - 1) / 2`; no duplicate pair appears |
| Tournament workspace → Status / Activate | Attempt activation before prerequisites, then after adding teams and fixtures | First attempt rejected; valid DRAFT → ACTIVE succeeds |
| Tournament workspace → Fixture row → Schedule | Submit a past time and a time already used by another fixture | Past time rejected; conflict rejected; saved schedule remains unchanged |
| Tournament workspace → Points Table | View after match results are completed or corrected | Played, wins, losses, points and NRR reflect current completed league fixtures |

The route above is the organizer workspace entry point; Teams, Fixtures, Status, Schedule and Points Table are workspace sections/actions, not assumed standalone Angular routes. API endpoints exercised by CI are:

- `GET /api/tournaments/{id}`
- `GET /api/tournaments/{id}/teams`
- `POST /api/tournaments/{id}/fixtures/generate`
- `GET /api/tournaments/{id}/fixtures`
- `PATCH /api/tournaments/{id}/status`
- `POST /api/tournaments/{id}/fixtures/{matchId}/schedule`
- `GET /api/tournaments/{id}/points-table`
- `GET /api/tournaments/{id}/qualification`

## Local verification

```bash
mvn -B -ntp test
bash -n scripts/e2e-tournament-hardening.sh
bash -n scripts/e2e-tournament-scheduling-hardening.sh
```

The full integration workflow boots PostgreSQL and two API replicas; its concurrent-request E2E is the authoritative cross-replica check.