package com.cricket.platform.match;

import org.junit.jupiter.api.Test;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.core.Authentication;

import java.util.UUID;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.mockito.ArgumentMatchers.contains;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.doReturn;
import static org.mockito.Mockito.inOrder;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

class SelectPlayingXiTest {

    private final JdbcTemplate jdbc = mock(JdbcTemplate.class);
    private final SelectPlayingXi selector = new SelectPlayingXi(jdbc);

    @Test
    void locksMatchBeforeCountingAndPersistingPlayingXiSelection() {
        UUID matchId = UUID.randomUUID();
        UUID teamId = UUID.randomUUID();
        UUID playerId = UUID.randomUUID();
        Authentication auth = authenticated("owner@example.com");
        stubSuccessfulSelection(matchId, teamId, playerId, 10, 0);

        selector.execute(matchId,
                new SelectPlayingXi.Request(teamId, playerId, true, false, false), auth);

        var order = inOrder(jdbc);
        order.verify(jdbc).queryForObject("SELECT id FROM matches WHERE id = ? FOR UPDATE", UUID.class, matchId);
        order.verify(jdbc).queryForObject("SELECT COUNT(*) FROM match_players WHERE match_id = ? AND team_id = ? AND is_playing_xi = TRUE", Integer.class, matchId, teamId);
        verify(jdbc).update("""\n                INSERT INTO match_players(match_id, team_id, player_id, is_playing_xi, is_captain, is_vice_captain, is_wicket_keeper)\n                VALUES (?, ?, ?, TRUE, ?, ?, ?)\n                ON CONFLICT (match_id, player_id) DO UPDATE SET\n                    team_id = EXCLUDED.team_id,\n                    is_playing_xi = TRUE,\n                    is_captain = EXCLUDED.is_captain,\n                    is_vice_captain = EXCLUDED.is_vice_captain,\n                    is_wicket_keeper = EXCLUDED.is_wicket_keeper\n                """, matchId, teamId, playerId, true, false, false);
    }

    @Test
    void rejectsTwelfthPlayerWithoutWritingAnyPlayingXiChange() {
        UUID matchId = UUID.randomUUID();
        UUID teamId = UUID.randomUUID();
        UUID playerId = UUID.randomUUID();
        Authentication auth = authenticated("owner@example.com");
        stubSuccessfulSelection(matchId, teamId, playerId, 11, 0);

        SelectPlayingXi.PlayingXiException error = assertThrows(
                SelectPlayingXi.PlayingXiException.class,
                () -> selector.execute(matchId,
                        new SelectPlayingXi.Request(teamId, playerId, false, false, false), auth));

        assertEquals("PLAYING_XI_FULL", error.getCode());
        verify(jdbc).queryForObject(contains("FOR UPDATE"), eq(UUID.class), eq(matchId));
        verify(jdbc, never()).update(contains("INSERT INTO match_players"), org.mockito.ArgumentMatchers.<Object[]>any());
        verify(jdbc, never()).update(contains("SET is_captain = FALSE"), org.mockito.ArgumentMatchers.<Object[]>any());
    }

    private Authentication authenticated(String principal) {
        Authentication auth = mock(Authentication.class);
        when(auth.isAuthenticated()).thenReturn(true);
        when(auth.getName()).thenReturn(principal);
        return auth;
    }

    private void stubSuccessfulSelection(UUID matchId, UUID teamId, UUID playerId,
                                         int currentXi, int alreadySelected) {
        doReturn(1).when(jdbc).queryForObject(contains("SELECT COUNT(*) FROM matches WHERE id = ?"), eq(Integer.class), eq(matchId));
        doReturn(matchId).when(jdbc).queryForObject(contains("FOR UPDATE"), eq(UUID.class), eq(matchId));
        doReturn(1).when(jdbc).queryForObject(contains("team_a_id = ? OR team_b_id = ?"), eq(Integer.class), eq(matchId), eq(teamId), eq(teamId));
        doReturn(1).when(jdbc).queryForObject(contains("FROM teams t JOIN users u"), eq(Integer.class), eq(teamId), eq("owner@example.com"), eq("owner@example.com"));
        doReturn(1).when(jdbc).queryForObject(contains("FROM team_members WHERE team_id = ? AND player_id = ?"), eq(Integer.class), eq(teamId), eq(playerId));
        doReturn("SCHEDULED").when(jdbc).queryForObject(contains("SELECT status FROM matches"), eq(String.class), eq(matchId));
        doReturn(currentXi).when(jdbc).queryForObject(contains("is_playing_xi = TRUE"), eq(Integer.class), eq(matchId), eq(teamId));
        doReturn(alreadySelected).when(jdbc).queryForObject(contains("player_id = ? AND is_playing_xi = TRUE"), eq(Integer.class), eq(matchId), eq(teamId), eq(playerId));
    }
}
