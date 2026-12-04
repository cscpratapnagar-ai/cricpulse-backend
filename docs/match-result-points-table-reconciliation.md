# Match Result and Tournament Standings Reconciliation Certification

## Goal

A completed match result is an authoritative input to tournament league standings. When an authorized scorer corrects a winner to another result type, the points table and qualification preview must reflect the corrected result immediately, without stale cached rows or manual repair.

The standings are calculated from persisted `matches`, `innings` and `tournament_matches` rows on each request. The correction endpoint updates the result and immutable audit record in one transaction. This certification proves the two read APIs observe the same committed correction.

## API / UI route map

| User-facing route | Component | What to test |
| --- | --- | --- |
| `/matches/{matchId}/result` | `MatchResultComponent` | Open a completed match, inspect result and correction history, submit an authorized WIN correction, then submit a TIE correction |
| `/matches/{matchId}/scorecard` | `MatchScorecardComponent` | Confirm innings runs, wickets and overs remain unchanged when only the official result is corrected |
| `/matches/{matchId}` | `MatchDetailComponent` | Re-open the match centre and confirm the corrected result summary is consistent |
| `/tournaments/{tournamentId}/qualification` | `TournamentQualificationComponent` | Refresh after each correction; table points, wins/losses/ties and NRR must match the points-table API |
| `/tournaments/{tournamentId}` | `TournamentDetailComponent` | Confirm tournament status and fixture count remain unchanged |

## Manual UI test sequence

Use a disposable tournament with two registered teams and one completed LEAGUE fixture.

1. Open `/matches/{matchId}/result` as the match manager.
2. Confirm the current result version and audit history.
3. Correct the result to WIN for Team A, add a reason of at least 10 characters, and save.
4. Open `/tournaments/{tournamentId}/qualification` and refresh. Team A must show 2 points / 1 win; Team B must show 0 points / 1 loss.
5. Return to the match result and correct it to TIE.
6. Refresh qualification. Both teams must show 1 point / 1 tie; wins and losses must be zero.
7. Confirm NRR is unchanged by result-only corrections because the innings scorecard did not change.
8. Verify the audit history contains both versions and the latest result summary.
9. Sign in as a non-manager and verify result correction remains forbidden.

## CI proof

`scripts/e2e-match-result-correction.sh` now creates a disposable tournament, registers both match teams, links the already-completed match as a LEAGUE fixture, and checks the persisted API responses after each correction:

- WIN correction: Team A = 2 points / 1 win; Team B = 0 points / 1 loss.
- TIE correction: both teams = 1 point / 1 tie; no wins or losses.
- NRR remains unchanged across result-only corrections.
- Qualification preview table matches the points-table result and remains ineligible for a top-four bracket with only two teams.
- Match result audit version and row count remain exactly 2 after the stale-version and unauthorized attempts.
- The completed match remains linked to exactly one league fixture.

The E2E runs against the disposable PostgreSQL database and live CI API, not a mocked controller.

## Local checks

```bash
bash -n scripts/e2e-match-result-correction.sh
mvn -B -ntp test
```
