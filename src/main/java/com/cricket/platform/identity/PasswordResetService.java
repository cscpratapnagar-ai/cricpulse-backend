package com.cricket.platform.identity;

import jakarta.mail.MessagingException;
import jakarta.mail.internet.MimeMessage;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.mail.MailException;
import org.springframework.mail.javamail.JavaMailSender;
import org.springframework.mail.javamail.MimeMessageHelper;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.Base64;
import java.util.HexFormat;
import java.util.UUID;

@Service
public class PasswordResetService {
    private static final Logger log = LoggerFactory.getLogger(PasswordResetService.class);
    private static final int MAX_REQUESTS_PER_WINDOW = 3;
    private static final SecureRandom RANDOM = new SecureRandom();

    private final JdbcTemplate jdbc;
    private final PasswordEncoder passwordEncoder;
    private final JavaMailSender mailSender;
    private final SessionRegistryService sessions;
    private final String frontendUrl;
    private final String fromAddress;

    public PasswordResetService(
            JdbcTemplate jdbc,
            PasswordEncoder passwordEncoder,
            JavaMailSender mailSender,
            SessionRegistryService sessions,
            @Value("${app.password-reset.frontend-url:http://localhost:4200/reset-password}") String frontendUrl,
            @Value("${app.password-reset.from:no-reply@cricketpulse.app}") String fromAddress) {
        this.jdbc = jdbc;
        this.passwordEncoder = passwordEncoder;
        this.mailSender = mailSender;
        this.sessions = sessions;
        this.frontendUrl = frontendUrl;
        this.fromAddress = fromAddress;
    }

    /**
     * Always returns normally for unknown addresses and throttled requests to prevent account enumeration.
     * Only a SHA-256 fingerprint of the high-entropy reset token is persisted.
     */
    @Transactional
    public void requestReset(String email, String ipAddress) {
        String normalizedEmail = email.trim().toLowerCase();
        var users = jdbc.query("""
                SELECT id, email, full_name FROM users
                WHERE lower(email) = lower(?)
                """, (rs, row) -> new UserResetTarget(
                rs.getObject("id", UUID.class), rs.getString("email"), rs.getString("full_name")),
                normalizedEmail);
        if (users.isEmpty()) return;

        UserResetTarget user = users.getFirst();
        Integer recentRequests = jdbc.queryForObject("""
                SELECT COUNT(*) FROM password_reset_tokens
                WHERE user_id = ? AND created_at > now() - INTERVAL '15 minutes'
                """, Integer.class, user.id());
        if (recentRequests != null && recentRequests >= MAX_REQUESTS_PER_WINDOW) return;

        // Invalidate previous unused links before issuing a fresh one.
        jdbc.update("""
                UPDATE password_reset_tokens SET used_at = now()
                WHERE user_id = ? AND used_at IS NULL
                """, user.id());

        byte[] randomBytes = new byte[32];
        RANDOM.nextBytes(randomBytes);
        String rawToken = Base64.getUrlEncoder().withoutPadding().encodeToString(randomBytes);
        Instant expiresAt = Instant.now().plusSeconds(30 * 60L);
        jdbc.update("""
                INSERT INTO password_reset_tokens(token_hash, user_id, expires_at, requested_ip)
                VALUES (?, ?, ?, ?)
                """, fingerprint(rawToken), user.id(), Timestamp.from(expiresAt), truncate(ipAddress, 64));

        String resetLink = frontendUrl + (frontendUrl.contains("?") ? "&" : "?")
                + "token=" + rawToken;
        try {
            MimeMessage message = mailSender.createMimeMessage();
            MimeMessageHelper helper = new MimeMessageHelper(message, StandardCharsets.UTF_8.name());
            helper.setFrom(fromAddress);
            helper.setTo(user.email());
            helper.setSubject("Reset your CricketPulse password");
            helper.setText("""
                    Hello %s,

                    We received a request to reset your CricketPulse password.
                    Use the secure link below within 30 minutes. It can only be used once.

                    %s

                    If you did not request this change, you can safely ignore this email.
                    Your password will not change unless the link is used.

                    CricketPulse Security
                    """.formatted(user.fullName(), resetLink), false);
            mailSender.send(message);
        } catch (MailException | MessagingException exception) {
            // Do not expose account existence or reset tokens through API errors or logs.
            log.warn("Password reset email delivery failed for an account; verify SMTP configuration.");
        }
    }

    @Transactional
    public void resetPassword(String rawToken, String newPassword) {
        if (rawToken == null || rawToken.isBlank()) {
            throw new InvalidPasswordResetTokenException();
        }
        String tokenHash = fingerprint(rawToken);
        var tokens = jdbc.query("""
                SELECT user_id FROM password_reset_tokens
                WHERE token_hash = ? AND used_at IS NULL AND expires_at > now()
                FOR UPDATE
                """, (rs, row) -> rs.getObject("user_id", UUID.class), tokenHash);
        if (tokens.isEmpty()) throw new InvalidPasswordResetTokenException();

        UUID userId = tokens.getFirst();
        int updated = jdbc.update("""
                UPDATE users SET password_hash = ? WHERE id = ?
                """, passwordEncoder.encode(newPassword), userId);
        if (updated != 1) throw new InvalidPasswordResetTokenException();

        jdbc.update("""
                UPDATE password_reset_tokens SET used_at = now()
                WHERE user_id = ? AND used_at IS NULL
                """, userId);
        // Resetting a password signs the account out on every device.
        sessions.revokeAll(userId.toString());
    }

    private String fingerprint(String token) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256")
                    .digest(token.getBytes(StandardCharsets.UTF_8)));
        } catch (Exception exception) {
            throw new IllegalStateException("SHA-256 is unavailable", exception);
        }
    }

    private String truncate(String value, int max) {
        if (value == null) return null;
        return value.length() <= max ? value : value.substring(0, max);
    }

    private record UserResetTarget(UUID id, String email, String fullName) {}

    public static final class InvalidPasswordResetTokenException extends RuntimeException {
        public InvalidPasswordResetTokenException() {
            super("This password reset link is invalid or has expired. Request a new link.");
        }
    }
}
