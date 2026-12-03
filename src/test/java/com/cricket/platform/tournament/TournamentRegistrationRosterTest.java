package com.cricket.platform.tournament;

import org.junit.jupiter.api.Test;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.RowMapper;

import java.lang.reflect.Method;
import java.util.List;
import java.util.UUID;

import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.contains;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.doReturn;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;

class TournamentRegistrationRosterTest {

    private final JdbcTemplate jdbc = mock(JdbcTemplate.class);
    private final TournamentRegistrationController controller = new TournamentRegistrationController(jdbc);

    @Test
    void approvalRosterCreationPreservesJerseyAndPlayingStylesWithoutInventingCredentials() throws Exception {
        UUID registrationId = UUID.randomUUID();
        UUID teamId = UUID.randomUUID();
        doReturn(List.of(
                new TournamentRegistrationController.RosterPlayer("Aarav Patel", 7, "RIGHT_HAND", "FAST"),
                new TournamentRegistrationController.RosterPlayer("Dev Shah", 18, "LEFT_HAND", "OFF_SPIN")
        )).when(jdbc).query(
                contains("SELECT full_name, jersey_number, batting_style, bowling_style"),
                any(RowMapper.class),
                eq(registrationId));

        invokeCreateTeamRoster(teamId, registrationId);

        verify(jdbc).update(
                contains("INSERT INTO users(id, full_name, role)"),
                any(UUID.class), eq("Aarav Patel"));
        verify(jdbc).update(
                contains("INSERT INTO players(id, user_id, jersey_number, batting_style, bowling_style)"),
                any(UUID.class), any(UUID.class), eq(7), eq("RIGHT_HAND"), eq("FAST"));
        verify(jdbc).update(
                contains("INSERT INTO players(id, user_id, jersey_number, batting_style, bowling_style)"),
                any(UUID.class), any(UUID.class), eq(18), eq("LEFT_HAND"), eq("OFF_SPIN"));
        verify(jdbc).update(
                contains("INSERT INTO team_members(team_id, player_id, role)"),
                eq(teamId), any(UUID.class));
        verify(jdbc, times(2)).update(
                contains("INSERT INTO team_members(team_id, player_id, role)"),
                eq(teamId), any(UUID.class));

        // Public registration has no player email, phone or password fields.
        verify(jdbc, never()).update(contains("password_hash"), any(Object[].class));
        verify(jdbc, never()).update(contains("email"), any(Object[].class));
        verify(jdbc, never()).update(contains("phone"), any(Object[].class));
    }

    @Test
    void emptyRegistrationRosterDoesNotCreateOrphanPlayerAccounts() throws Exception {
        UUID registrationId = UUID.randomUUID();
        UUID teamId = UUID.randomUUID();
        doReturn(List.of()).when(jdbc).query(
                contains("SELECT full_name, jersey_number, batting_style, bowling_style"),
                any(RowMapper.class),
                eq(registrationId));

        assertDoesNotThrow(() -> invokeCreateTeamRoster(teamId, registrationId));

        verify(jdbc, never()).update(contains("INSERT INTO users"), any(Object[].class));
        verify(jdbc, never()).update(contains("INSERT INTO players"), any(Object[].class));
        verify(jdbc, never()).update(contains("INSERT INTO team_members"), any(Object[].class));
    }

    private void invokeCreateTeamRoster(UUID teamId, UUID registrationId) throws Exception {
        Method method = TournamentRegistrationController.class.getDeclaredMethod(
                "createTeamRoster", UUID.class, UUID.class);
        method.setAccessible(true);
        method.invoke(controller, teamId, registrationId);
    }
}
