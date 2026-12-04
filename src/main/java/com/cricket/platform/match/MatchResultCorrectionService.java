package com.cricket.platform.match;

import java.time.OffsetDateTime;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.UUID;

import org.springframework.http.HttpStatus;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.server.ResponseStatusException;

/**
 * Applies an explicitly authorized correction to a completed match result.
 * The match row lock serializes corrections and the version check prevents stale edits.
 */
@Component
public class MatchResultCorrectionService {
    private static final Set<String> RESULT_TYPES = Set.of("WIN", "TIE", "DRAW", "NO_RESULT", "ABANDONED");

    private final JdbcTemplate jdbc;

    public MatchResultCorrectionService(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Transactional
    public CorrectionResult correct(UUID matchId, CorrectionRequest request, String actor) {
        CurrentResult current = jdbc.queryForObject("""
                SELECT id, status, team_a_id, team_b_id, winning_team_id,
                       result_type, result_text, result_margin, result_summary, result_version
                FROM matches
                WHERE id = ?
                FOR UPDATE
                """, (rs, rowNum) -> new CurrentResult(
                rs.getObject("id", UUID.class),
                rs.getString("status"),
                rs.getObject("team_a_id", UUID.class),
                rs.getObject("team_b_id", UUID.class),
                rs.getObject("winning_team_id", UUID.class),
                rs.getString("result_type"),
                rs.getString("result_text"),
                rs.getObject("result_margin", Integer.class),
                rs.getString("result_summary"),
                rs.getInt("result_version")
        ), matchId);

        if (!"COMPLETED".equalsIgnoreCase(current.status())
                || current.resultType() == null || current.resultType().isBlank()) {
            throw new ResponseStatusException(HttpStatus.CONFLICT,
                    "Only a completed match with a persisted result can be corrected.");
        }
        if (request.expectedVersion() != current.version()) {
            throw new ResponseStatusException(HttpStatus.CONFLICT,
                    "The match result changed after it was loaded. Refresh before correcting it.");
        }

        String type = request.resultType().trim().toUpperCase(Locale.ROOT);
        validateCorrection(current.teamAId(), current.teamBId(), type,
                request.winningTeamId(), request.resultMargin(), request.resultText(), request.reason());

        String normalizedText = request.resultText().trim();
        String normalizedReason = request.reason().trim();
        String normalizedActor = actor == null ? "" : actor.trim();
        if (normalizedActor.isBlank() || normalizedActor.length() > 255) {
            throw new ResponseStatusException(HttpStatus.BAD_REQUEST, "A valid authenticated actor is required.");
        }

        int nextVersion = current.version() + 1;
        jdbc.update("""
                INSERT INTO match_result_corrections(
                    match_id, previous_version, new_version, previous_result,
                    corrected_result, reason, actor
                )
                VALUES (
                    ?, ?, ?,
                    jsonb_build_object(
                        'resultType', ?, 'winningTeamId', CAST(? AS TEXT), 'resultText', ?,
                        'resultMargin', ?, 'resultSummary', ?, 'version', ?
                    ),
                    jsonb_build_object(
                        'resultType', ?, 'winningTeamId', CAST(? AS TEXT), 'resultText', ?,
                        'resultMargin', ?, 'resultSummary', ?, 'version', ?
                    ),
                    ?, ?
                )
                """,
                matchId, current.version(), nextVersion,
                current.resultType(), current.winningTeamId(), current.resultText(),
                current.resultMargin(), current.resultSummary(), current.version(),
                type, request.winningTeamId(), normalizedText,
                request.resultMargin(), normalizedText, nextVersion,
                normalizedReason, normalizedActor
        );

        jdbc.update("""
                UPDATE matches
                SET result_type = ?,
                    winning_team_id = ?,
                    winner_team_id = ?,
                    result_text = ?,
                    result_margin = ?,
                    result_summary = ?,
                    result_version = ?
                WHERE id = ?
                """,
                type, request.winningTeamId(), request.winningTeamId(),
                normalizedText, request.resultMargin(), normalizedText, nextVersion, matchId
        );

        return new CorrectionResult(matchId, type, request.winningTeamId(),
                normalizedText, request.resultMargin(), nextVersion);
    }

    @Transactional(readOnly = true)
    public List<CorrectionRecord> history(UUID matchId) {
        return jdbc.query("""
                SELECT correction_id, previous_version, new_version,
                       previous_result::text, corrected_result::text,
                       reason, actor, created_at
                FROM match_result_corrections
                WHERE match_id = ?
                ORDER BY created_at DESC, correction_id DESC
                """, (rs, rowNum) -> new CorrectionRecord(
                rs.getObject("correction_id", UUID.class),
                rs.getInt("previous_version"),
                rs.getInt("new_version"),
                rs.getString("previous_result"),
                rs.getString("corrected_result"),
                rs.getString("reason"),
                rs.getString("actor"),
                rs.getObject("created_at", OffsetDateTime.class)
        ), matchId);
    }

    static void validateCorrection(UUID teamAId, UUID teamBId, String resultType,
                                   UUID winnerTeamId, int resultMargin,
                                   String resultText, String reason) {
        if (!RESULT_TYPES.contains(resultType)) {
            throw new ResponseStatusException(HttpStatus.BAD_REQUEST, "Unsupported match result type.");
        }
        if (teamAId == null || teamBId == null || teamAId.equals(teamBId)) {
            throw new ResponseStatusException(HttpStatus.CONFLICT, "The match teams are not configured correctly.");
        }
        if (resultText == null || resultText.isBlank() || resultText.trim().length() > 255) {
            throw new ResponseStatusException(HttpStatus.BAD_REQUEST,
                    "Result text is required and must not exceed 255 characters.");
        }
        if (reason == null || reason.trim().length() < 10 || reason.trim().length() > 500) {
            throw new ResponseStatusException(HttpStatus.BAD_REQUEST,
                    "Correction reason must contain between 10 and 500 characters.");
        }
        if (resultMargin < 0) {
            throw new ResponseStatusException(HttpStatus.BAD_REQUEST, "Result margin cannot be negative.");
        }
        if ("WIN".equals(resultType)) {
            if (winnerTeamId == null || (!winnerTeamId.equals(teamAId) && !winnerTeamId.equals(teamBId))) {
                throw new ResponseStatusException(HttpStatus.BAD_REQUEST,
                        "A win must name one of the two match teams as the winner.");
            }
            if (resultMargin == 0) {
                throw new ResponseStatusException(HttpStatus.BAD_REQUEST, "A win must have a positive result margin.");
            }
        } else if (winnerTeamId != null || resultMargin != 0) {
            throw new ResponseStatusException(HttpStatus.BAD_REQUEST,
                    "Tie, draw, no-result and abandoned results cannot have a winner or winning margin.");
        }
    }

    private record CurrentResult(
            UUID id, String status, UUID teamAId, UUID teamBId, UUID winningTeamId,
            String resultType, String resultText, Integer resultMargin, String resultSummary, int version
    ) {}

    public record CorrectionRequest(
            int expectedVersion,
            String resultType,
            UUID winningTeamId,
            int resultMargin,
            String resultText,
            String reason
    ) {}

    public record CorrectionResult(
            UUID matchId, String resultType, UUID winningTeamId,
            String resultText, int resultMargin, int version
    ) {}

    public record CorrectionRecord(
            UUID correctionId, int previousVersion, int newVersion,
            String previousResult, String correctedResult, String reason,
            String actor, OffsetDateTime createdAt
    ) {}
}
