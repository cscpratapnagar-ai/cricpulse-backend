package com.cricket.platform.dev;

import com.cricket.platform.identity.SessionRegistryService;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.Size;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.context.annotation.Profile;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.server.ResponseStatusException;

import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.UUID;

/**
 * Password recovery for the configured local test administrator only.
 * This controller does not exist unless the local Spring profile is active.
 */
@RestController
@Profile("local")
@RequestMapping("/api/auth")
public class LocalPasswordRecoveryController {
    private final JdbcTemplate jdbc;
    private final PasswordEncoder passwordEncoder;
    private final SessionRegistryService sessions;
    private final String accountEmail;
    private final String accountName;

    public LocalPasswordRecoveryController(
            JdbcTemplate jdbc,
            PasswordEncoder passwordEncoder,
            SessionRegistryService sessions,
            @Value("${app.local-test-admin.email:shyam.patel@gmail.com}") String accountEmail,
            @Value("${app.local-test-admin.full-name:Shyam Patel}") String accountName) {
        this.jdbc = jdbc;
        this.passwordEncoder = passwordEncoder;
        this.sessions = sessions;
        this.accountEmail = accountEmail.trim().toLowerCase();
        this.accountName = accountName.trim();
    }

    @GetMapping("/local-account")
    public LocalAccountView localAccount() {
        return jdbc.query(
                "SELECT role FROM users WHERE lower(email) = lower(?)",
                (rs, row) -> rs.getString("role"),
                accountEmail
        ).stream().findFirst()
                .map(role -> new LocalAccountView(accountName, accountEmail, role))
                .orElseThrow(() -> new ResponseStatusException(
                        HttpStatus.NOT_FOUND, "The configured local test account has not been seeded."));
    }

    @PostMapping("/local-password")
    @Transactional
    public ResponseEntity<Map<String, String>> updateLocalPassword(
            @Valid @RequestBody LocalPasswordRequest request) {
        if (request.newPassword().getBytes(StandardCharsets.UTF_8).length > 72) {
            throw new ResponseStatusException(
                    HttpStatus.BAD_REQUEST, "Password must not exceed 72 UTF-8 bytes.");
        }

        UUID userId = jdbc.query(
                "SELECT id FROM users WHERE lower(email) = lower(?)",
                (rs, row) -> rs.getObject("id", UUID.class),
                accountEmail
        ).stream().findFirst().orElseThrow(() -> new ResponseStatusException(
                HttpStatus.NOT_FOUND, "The configured local test account has not been seeded."));

        int updated = jdbc.update(
                "UPDATE users SET password_hash = ? WHERE id = ?",
                passwordEncoder.encode(request.newPassword()), userId);
        if (updated != 1) {
            throw new ResponseStatusException(
                    HttpStatus.CONFLICT, "The local test account password was not changed.");
        }

        sessions.revokeAll(userId.toString());
        return ResponseEntity.ok(Map.of(
                "message", "Local test account password updated. Sign in again with the new password."));
    }

    public record LocalAccountView(String fullName, String email, String role) {}

    public record LocalPasswordRequest(
            @NotBlank @Size(min = 12, max = 72) String newPassword) {}
}
