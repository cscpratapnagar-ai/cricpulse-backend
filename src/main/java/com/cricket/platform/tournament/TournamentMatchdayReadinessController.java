package com.cricket.platform.tournament;

import org.springframework.http.HttpStatus;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.core.Authentication;
import org.springframework.security.core.GrantedAuthority;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.server.ResponseStatusException;

import java.time.OffsetDateTime;
import java.util.List;
import java.util.UUID;

/**
 * Read-optimized, tournament-scoped snapshot for the Match-Day Readiness board.
 * Access is limited to the tournament owner, delegated MANAGER, or global ADMIN.
 */
@RestController
@RequestMapping("/api/tournaments")
public class TournamentMatchdayReadinessController {
    private final JdbcTemplate jdbc;

    public TournamentMatchdayReadinessController(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @GetMapping("/{tournamentId}/matchday-readiness")
    public ReadinessResponse getReadiness(@PathVariable UUID tournamentId, Authentication authentication) {
        if (authentication == null || !authentication.isAuthenticated()) {
            throw new ResponseStatusException(HttpStatus.UNAUTHORIZED, "Authentication is required.");
        }

        boolean admin = authentication.getAuthorities().stream()
                .map(GrantedAuthority::getAuthority)
                .anyMatch("ROLE_ADMIN"::equals);
        if (!admin) {
            String principal = authentication.getName();
            Integer allowed = jdbc.queryForObject("""
                    SELECT COUNT(*)
                    FROM tournaments t
                    WHERE t.id = ?
                      AND (
                        LOWER(TRIM((SELECT u.email FROM users u WHERE u.id = t.owner_id))) = LOWER(TRIM(?))
                        OR CAST(t.owner_id AS TEXT) = (
                            SELECT CAST(u.id AS TEXT) FROM users u
                            WHERE LOWER(TRIM(u.email)) = LOWER(TRIM(?))
                               OR CAST(u.id AS TEXT) = ?
                            LIMIT 1
                        )
                        OR EXISTS (
                            SELECT 1 FROM tournament_staff ts
                            JOIN users u ON u.id = ts.user_id
                            WHERE ts.tournament_id = t.id
                              AND ts.role = 'MANAGER'
                              AND (LOWER(TRIM(u.email)) = LOWER(TRIM(?)) OR CAST(u.id AS TEXT) = ?)
                        )
                      )
                    """, Integer.class, tournamentId, principal, principal, principal, principal, principal);
            if (allowed == null || allowed == 0) {
                throw new ResponseStatusException(HttpStatus.NOT_FOUND, "Tournament not found.");
            }
        }

        TournamentSummary tournament = jdbc.query("""
                SELECT id, name, format, overs, status
                FROM tournaments WHERE id = ?
                """, rs -> rs.next()
                ? new TournamentSummary(rs.getObject("id", UUID.class), rs.getString("name"),
                    rs.getString("format"), rs.getInt("overs"), rs.getString("status"))
                : null, tournamentId);
        if (tournament == null) {
            throw new ResponseStatusException(HttpStatus.NOT_FOUND, "Tournament not found.");
        }

        List<FixtureReadiness> fixtures = jdbc.query("""
                SELECT tm.match_id,
                       tm.fixture_number,
                       tm.stage,
                       m.name AS match_name,
                       m.team_a_id,
                       ta.name AS team_a_name,
                       m.team_b_id,
                       tb.name AS team_b_name,
                       m.status,
                       m.scheduled_at,
                       (SELECT COUNT(*) FROM match_players mp
                        WHERE mp.match_id = m.id AND mp.team_id = m.team_a_id
                          AND mp.is_playing_xi = TRUE) AS team_a_xi_count,
                       (SELECT COUNT(*) FROM match_players mp
                        WHERE mp.match_id = m.id AND mp.team_id = m.team_b_id
                          AND mp.is_playing_xi = TRUE) AS team_b_xi_count,
                       (m.toss_winner_team_id IS NOT NULL AND m.toss_decision IS NOT NULL) AS toss_recorded,
                       (SELECT COUNT(*) FROM match_staff ms
                        WHERE ms.match_id = m.id AND ms.role = 'SCORER') AS scorer_count,
                       (SELECT COUNT(*) FROM match_staff ms
                        WHERE ms.match_id = m.id AND ms.role = 'UMPIRE') AS umpire_count,
                       (SELECT COUNT(*) FROM match_staff ms
                        WHERE ms.match_id = m.id AND ms.role = 'STREAMER') AS streamer_count,
                       EXISTS (
                         SELECT 1 FROM user_entitlements ue
                         WHERE ue.tournament_id = tm.tournament_id
                           AND ue.package_code = 'BROADCAST_ADDON'
                           AND ue.revoked_at IS NULL
                           AND (ue.expires_at IS NULL OR ue.expires_at > now())
                       ) AS broadcast_package_active
                FROM tournament_matches tm
                JOIN matches m ON m.id = tm.match_id
                JOIN teams ta ON ta.id = m.team_a_id
                JOIN teams tb ON tb.id = m.team_b_id
                WHERE tm.tournament_id = ?
                ORDER BY COALESCE(tm.fixture_number, 999999), m.scheduled_at NULLS LAST, m.created_at
                """, (rs, row) -> new FixtureReadiness(
                rs.getObject("match_id", UUID.class),
                rs.getObject("fixture_number", Integer.class),
                rs.getString("stage"),
                rs.getString("match_name"),
                rs.getObject("team_a_id", UUID.class),
                rs.getString("team_a_name"),
                rs.getObject("team_b_id", UUID.class),
                rs.getString("team_b_name"),
                rs.getString("status"),
                rs.getObject("scheduled_at", OffsetDateTime.class),
                rs.getInt("team_a_xi_count"),
                rs.getInt("team_b_xi_count"),
                rs.getBoolean("toss_recorded"),
                rs.getInt("scorer_count"),
                rs.getInt("umpire_count"),
                rs.getInt("streamer_count"),
                rs.getBoolean("broadcast_package_active")
        ), tournamentId);

        return new ReadinessResponse(tournament, fixtures, fixtures.size());
    }

    public record TournamentSummary(UUID id, String name, String format, int overs, String status) {}
    public record FixtureReadiness(
            UUID matchId, Integer fixtureNumber, String stage, String matchName,
            UUID teamAId, String teamAName, UUID teamBId, String teamBName,
            String status, OffsetDateTime scheduledAt,
            int teamAXiCount, int teamBXiCount, boolean tossRecorded,
            int scorerCount, int umpireCount, int streamerCount,
            boolean broadcastPackageActive) {}
    public record ReadinessResponse(TournamentSummary tournament, List<FixtureReadiness> fixtures, int totalFixtures) {}
}
