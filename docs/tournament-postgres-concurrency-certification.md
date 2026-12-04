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
| `/tournaments/{id}` — TournamentDetailComponent | Open a DRAFT tournament; inspect Teams and Fixtures tabs | Overview, teams, fixture list, Activate and Generate fixtures actions load |
| `/tournaments/{id}` → Teams tab | Confirm at least two teams; add a team in DRAFT | Team list refreshes; duplicate registration is rejected |
| `/tournaments/{id}` → Fixtures tab / Generate fixtures | Trigger Generate Fixtures from two browser sessions close together | Exactly one fixture per unordered pair is persisted |
| `/tournaments/{id}/schedule` — TournamentScheduleComponent | Refresh after generation; test past time and exact-time conflict | Fixture count remains `N × (N - 1) / 2`; past/conflicting schedule is rejected |
| `/tournaments/{id}` → Activate tournament | Attempt activation before prerequisites, then after teams and fixtures exist | First attempt rejected; valid DRAFT → ACTIVE succeeds |
| `/tournaments/{id}/qualification` — TournamentQualificationComponent | Review qualification standings after completed/corrected results | Played, wins, losses, points and NRR reflect completed league fixtures |
| `/tournaments/{id}/matchday` — TournamentMatchdayReadinessComponent | Verify the tournament's fixtures and match readiness after activation | Readiness list reflects current fixtures and lifecycle state |

These are the actual Angular routes registered in `cricpulse-ui/src/app/app.routes.ts`. Teams and Fixtures are tabs/actions inside the tournament detail component; schedule, qualification and matchday readiness have their own routes. API endpoints exercised by CI are:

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
