package com.cricket.platform.match;

import org.junit.jupiter.api.Test;
import org.springframework.http.HttpStatus;
import org.springframework.web.server.ResponseStatusException;

import java.util.UUID;

import static org.junit.jupiter.api.Assertions.*;

class MatchResultCorrectionServiceTest {
    private final UUID teamA = UUID.randomUUID();
    private final UUID teamB = UUID.randomUUID();

    @Test
    void acceptsWinnerFromEitherMatchTeam() {
        assertDoesNotThrow(() -> MatchResultCorrectionService.validateCorrection(
                teamA, teamB, "WIN", teamB, 4, "Falcons won by 4 runs",
                "Official scorecard correction"));
    }

    @Test
    void acceptsTieWithoutWinnerOrMargin() {
        assertDoesNotThrow(() -> MatchResultCorrectionService.validateCorrection(
                teamA, teamB, "TIE", null, 0, "Match tied",
                "Scorer confirmed tie after review"));
    }

    @Test
    void rejectsWinnerOutsideMatch() {
        ResponseStatusException error = assertThrows(ResponseStatusException.class,
                () -> MatchResultCorrectionService.validateCorrection(
                        teamA, teamB, "WIN", UUID.randomUUID(), 3, "Invalid winner",
                        "Official scorecard correction"));
        assertEquals(HttpStatus.BAD_REQUEST, error.getStatusCode());
    }

    @Test
    void rejectsNonWinResultWithWinnerOrMargin() {
        assertThrows(ResponseStatusException.class,
                () -> MatchResultCorrectionService.validateCorrection(
                        teamA, teamB, "NO_RESULT", teamA, 0, "No result",
                        "Weather stopped the match"));
        assertThrows(ResponseStatusException.class,
                () -> MatchResultCorrectionService.validateCorrection(
                        teamA, teamB, "ABANDONED", null, 1, "Match abandoned",
                        "Weather stopped the match"));
    }

    @Test
    void rejectsInvalidTypeAndMissingReason() {
        ResponseStatusException invalidType = assertThrows(ResponseStatusException.class,
                () -> MatchResultCorrectionService.validateCorrection(
                        teamA, teamB, "UNKNOWN", null, 0, "Invalid", "Valid correction reason"));
        assertEquals(HttpStatus.BAD_REQUEST, invalidType.getStatusCode());

        assertThrows(ResponseStatusException.class,
                () -> MatchResultCorrectionService.validateCorrection(
                        teamA, teamB, "TIE", null, 0, "Match tied", "wrong"));
    }

    @Test
    void rejectsZeroMarginForWinAndNegativeMargin() {
        assertThrows(ResponseStatusException.class,
                () -> MatchResultCorrectionService.validateCorrection(
                        teamA, teamB, "WIN", teamA, 0, "Team A won", "Official scorecard correction"));
        assertThrows(ResponseStatusException.class,
                () -> MatchResultCorrectionService.validateCorrection(
                        teamA, teamB, "TIE", null, -1, "Match tied", "Official scorecard correction"));
    }
}
