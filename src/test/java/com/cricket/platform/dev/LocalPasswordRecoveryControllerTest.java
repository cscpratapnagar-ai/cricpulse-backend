package com.cricket.platform.dev;

import com.cricket.platform.identity.SessionRegistryService;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.mockito.Mock;
import org.mockito.junit.jupiter.MockitoExtension;
import org.springframework.http.HttpStatus;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.RowMapper;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.web.server.ResponseStatusException;

import java.util.List;
import java.util.UUID;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

@ExtendWith(MockitoExtension.class)
class LocalPasswordRecoveryControllerTest {
    private static final String ACCOUNT_EMAIL = "admin@example.test";
    private static final UUID USER_ID = UUID.randomUUID();

    @Mock private JdbcTemplate jdbc;
    @Mock private PasswordEncoder passwordEncoder;
    @Mock private SessionRegistryService sessions;

    private LocalPasswordRecoveryController controller;

    @BeforeEach
    void setUp() {
        controller = new LocalPasswordRecoveryController(
                jdbc, passwordEncoder, sessions, ACCOUNT_EMAIL, "Local Admin");
    }

    @Test
    void returnsOnlyConfiguredLocalAccountIdentity() {
        when(jdbc.query(
                eq("SELECT role FROM users WHERE lower(email) = lower(?)"),
                org.mockito.ArgumentMatchers.<RowMapper<String>>any(),
                eq(ACCOUNT_EMAIL))).thenReturn(List.of("ADMIN"));

        LocalPasswordRecoveryController.LocalAccountView account = controller.localAccount();

        assertEquals("Local Admin", account.fullName());
        assertEquals(ACCOUNT_EMAIL, account.email());
        assertEquals("ADMIN", account.role());
    }

    @Test
    void reportsMissingSeededAccountAsNotFound() {
        when(jdbc.query(
                eq("SELECT role FROM users WHERE lower(email) = lower(?)"),
                org.mockito.ArgumentMatchers.<RowMapper<String>>any(),
                eq(ACCOUNT_EMAIL))).thenReturn(List.of());

        ResponseStatusException error = assertThrows(
                ResponseStatusException.class, controller::localAccount);

        assertEquals(HttpStatus.NOT_FOUND, error.getStatusCode());
    }

    @Test
    void updatesPasswordWithBcryptAndRevokesAllSessions() {
        String rawPassword = "New-Local-Password-2026!";
        when(jdbc.query(
                eq("SELECT id FROM users WHERE lower(email) = lower(?)"),
                org.mockito.ArgumentMatchers.<RowMapper<UUID>>any(),
                eq(ACCOUNT_EMAIL))).thenReturn(List.of(USER_ID));
        when(passwordEncoder.encode(rawPassword)).thenReturn("$2a$bcrypt-hash");
        when(jdbc.update(
                eq("UPDATE users SET password_hash = ? WHERE id = ?"),
                eq("$2a$bcrypt-hash"), eq(USER_ID))).thenReturn(1);

        var response = controller.updateLocalPassword(
                new LocalPasswordRecoveryController.LocalPasswordRequest(rawPassword));

        assertEquals(200, response.getStatusCode().value());
        verify(sessions).revokeAll(USER_ID.toString());
    }

    @Test
    void rejectsPasswordExceedingBcryptUtf8ByteLimit() {
        String password = "é".repeat(37);

        ResponseStatusException error = assertThrows(
                ResponseStatusException.class,
                () -> controller.updateLocalPassword(
                        new LocalPasswordRecoveryController.LocalPasswordRequest(password)));

        assertEquals(HttpStatus.BAD_REQUEST, error.getStatusCode());
    }
}
