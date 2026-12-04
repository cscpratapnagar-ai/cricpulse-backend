package com.cricket.platform.tournament;

import org.junit.jupiter.api.Test;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.RowMapper;
import org.springframework.web.server.ResponseStatusException;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.ArgumentMatchers.*;
import static org.mockito.Mockito.*;

class TournamentPlayoffReseedTest {
    private final JdbcTemplate jdbc = mock(JdbcTemplate.class);
    private final TournamentPlayoffService service = new TournamentPlayoffService(jdbc);
    private final UUID tournamentId = UUID.randomUUID();

    @Test
    void reseedRejectsBracketOnceAnyPlayoffFixtureHasStarted() {
        when(jdbc.queryForMap(anyString(), eq(tournamentId)))
                .thenReturn(Map.of("status", "ACTIVE", "format", "T20", "overs", 20));
        UUID oldA=UUID.randomUUID(), oldB=UUID.randomUUID(), oldC=UUID.randomUUID(), oldD=UUID.randomUUID();
        var qualifier = fixture("QUALIFIER_1", oldA, oldB);
        var eliminator = fixture("ELIMINATOR", oldC, oldD);
        doReturn(List.of(qualifier)).when(jdbc).query(contains("WHERE tm.tournament_id=? AND tm.stage=?"),
                any(RowMapper.class), eq(tournamentId), eq("QUALIFIER_1"));
        doReturn(List.of(eliminator)).when(jdbc).query(contains("WHERE tm.tournament_id=? AND tm.stage=?"),
                any(RowMapper.class), eq(tournamentId), eq("ELIMINATOR"));
        when(jdbc.queryForObject(contains("SELECT COUNT(*)"), eq(Integer.class), eq(tournamentId))).thenReturn(1);
        List<TournamentController.PointRow> table = List.of(
                standing(UUID.randomUUID()), standing(UUID.randomUUID()),
                standing(UUID.randomUUID()), standing(UUID.randomUUID()));
        ResponseStatusException error = assertThrows(ResponseStatusException.class,
                () -> service.reseed(tournamentId, () -> table, UUID.randomUUID()));
        assertEquals(409, error.getStatusCode().value());
        assertTrue(error.getReason().contains("cannot be reseeded"));
        verify(jdbc, never()).update(anyString(), any(Object[].class));
    }

    @Test
    void reseedRejectsInactiveTournamentBeforeCalculatingStandings() {
        when(jdbc.queryForMap(anyString(), eq(tournamentId)))
                .thenReturn(Map.of("status", "COMPLETED", "format", "T20", "overs", 20));
        ResponseStatusException error = assertThrows(ResponseStatusException.class,
                () -> service.reseed(tournamentId, () -> { fail("Standings must not be calculated"); return List.of(); },
                        UUID.randomUUID()));
        assertEquals(409, error.getStatusCode().value());
        verify(jdbc, never()).update(anyString(), any(Object[].class));
    }

    private TournamentPlayoffService.Fixture fixture(String stage, UUID a, UUID b) {
        return new TournamentPlayoffService.Fixture(UUID.randomUUID(), 7, stage, stage, a, "A", b, "B", "SCHEDULED");
    }
    private TournamentController.PointRow standing(UUID id) {
        return new TournamentController.PointRow(id, "Team", 3, 2, 1, 0, 0, 4, 100, 90, 1.0);
    }
}
