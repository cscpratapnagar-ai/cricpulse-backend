package com.cricket.platform.match;

import org.junit.jupiter.api.Test;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.core.Authentication;

import java.util.UUID;

import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyString;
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
        stubSuccessfulSelection(matchId, 10, 0);

        selector.execute(matchId,
                new SelectPlayingXi.Request(teamId, playerId, true, false, false), auth);

        var order = inOrder(jdbc);
        order.verify(jdbc).queryForObject(contains("FOR UPDATE"), eq(UUID.class), eq(matchId));
        order.verify(jdbc).queryForObject(contains("is_playing_xi = TRUE"), eq(Integer.class), eq(matchId), eq(teamId));
        verify(jdbc).update(contains("INSERT INTO match_players"), matchId, teamId, playerId, true, false, false);
    }

    @Test
    void rejectsTwelfthPlayerWithoutWritingAnyPlayingXiChange() {
        UUID matchId = UUID.randomUUID();
        UUID teamId = UUID.randomUUID();
        UUID playerId = UUID.randomUUID();
        Authentication auth = authenticated("owner@example.com");
        stubSuccessfulSelection(matchId, 11, 0);

        SelectPlayingXi.PlayingXiException error = assertThrows(
                SelectPlayingXi.PlayingXiException.class,
                () -> selector.execute(matchId,
                        new SelectPlayingXi.Request(teamId, playerId, false, false, false), auth));

        org.junit.jupiter.api.Assertions.assertEquals("PLAYING_XI_FULL", error.getCode());
        verify(jdbc).queryForObject(contains("FOR UPDATE"), eq(UUID.class), eq(matchId));
        verify(jdbc, never()).update(contains("INSERT INTO match_players"), any(Object[].class));
        verify(jdbc, never()).update(contains("SET is_captain = FALSE"), any(Object[].class));
    }

    private Authentication authenticated(String principal) {
        Authentication auth = mock(Authentication.class);
        when(auth.isAuthenticated()).thenReturn(true);
        when(auth.getName()).thenReturn(principal);
        return auth;
    }

    @SuppressWarnings({"rawtypes", "unchecked"})
    private void stubSuccessfulSelection(UUID matchId, int currentXi, int alreadySelected) {
        org.mockito.Mockito.doAnswer(invocation -> {
            String sql = invocation.getArgument(0);
            if (sql.contains("FOR UPDATE")) return matchId;
            if (sql.contains("SELECT status")) return "SCHEDULED";
            if (sql.contains("is_playing_xi = TRUE") && sql.contains("player_id = ?")) return alreadySelected;
            if (sql.contains("is_playing_xi = TRUE")) return currentXi;
            return 1;
        }).when(jdbc).queryForObject(anyString(), (Class) any(Class.class), any(Object[].class));
    }
}
