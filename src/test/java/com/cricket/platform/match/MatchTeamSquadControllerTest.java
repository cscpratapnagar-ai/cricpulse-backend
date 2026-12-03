package com.cricket.platform.match;

import org.junit.jupiter.api.Test;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.RowMapper;
import org.springframework.security.core.Authentication;
import org.springframework.web.server.ResponseStatusException;

import java.util.List;
import java.util.UUID;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.contains;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.doReturn;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

class MatchTeamSquadControllerTest {

    private final JdbcTemplate jdbc = mock(JdbcTemplate.class);
    private final MatchTeamSquadController controller = new MatchTeamSquadController(jdbc);

    @Test
    void teamOwnerCanReadSquadAndUnclaimedPlayersRemainVisibleWithoutContactDetails() {
        UUID matchId = UUID.randomUUID();
        UUID teamId = UUID.randomUUID();
        UUID playerId = UUID.randomUUID();
        UUID userId = UUID.randomUUID();
        Authentication authentication = mock(Authentication.class);
        when(authentication.isAuthenticated()).thenReturn(true);
        when(authentication.getName()).thenReturn("organizer@example.com");

        // First count verifies that the team belongs to the match; second verifies owner/manager access.
        doReturn(1, 1).when(jdbc).queryForObject(
                anyString(), eq(Integer.class), any(Object[].class));
        MatchTeamSquadController.MemberView expected = new MatchTeamSquadController.MemberView(
                teamId, playerId, userId, "Aarav Patel", null, null, "PLAYER");
        doReturn(List.of(expected)).when(jdbc).query(
                contains("SELECT tm.team_id, tm.player_id, p.user_id"),
                any(RowMapper.class),
                eq(teamId));

        List<MatchTeamSquadController.MemberView> result =
                controller.members(matchId, teamId, authentication);

        assertEquals(List.of(expected), result);
        assertEquals(playerId, result.get(0).playerId());
        assertEquals("PLAYER", result.get(0).role());
        assertEquals(null, result.get(0).email());
        assertEquals(null, result.get(0).phone());
        verify(jdbc).queryForObject(contains("team_a_id = ? OR m.team_b_id = ?"),
                eq(Integer.class), eq(matchId), eq(teamId), eq(teamId));
        verify(jdbc).queryForObject(contains("t.owner_id"), eq(Integer.class),
                eq(matchId), eq("organizer@example.com"), eq("organizer@example.com"),
                eq("organizer@example.com"), eq("organizer@example.com"));
    }

    @Test
    void authenticatedNonManagerCannotReadMatchSquad() {
        UUID matchId = UUID.randomUUID();
        UUID teamId = UUID.randomUUID();
        Authentication authentication = mock(Authentication.class);
        when(authentication.isAuthenticated()).thenReturn(true);
        when(authentication.getName()).thenReturn("player@example.com");
        doReturn(1, 0).when(jdbc).queryForObject(
                anyString(), eq(Integer.class), any(Object[].class));

        ResponseStatusException error = assertThrows(ResponseStatusException.class,
                () -> controller.members(matchId, teamId, authentication));

        assertEquals(403, error.getStatusCode().value());
    }

    @Test
    void unauthenticatedRequestCannotReadMatchSquad() {
        UUID matchId = UUID.randomUUID();
        UUID teamId = UUID.randomUUID();

        ResponseStatusException error = assertThrows(ResponseStatusException.class,
                () -> controller.members(matchId, teamId, null));

        assertEquals(401, error.getStatusCode().value());
    }
}
