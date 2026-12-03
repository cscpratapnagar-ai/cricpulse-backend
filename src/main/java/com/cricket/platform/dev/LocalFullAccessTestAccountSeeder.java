package com.cricket.platform.dev;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.ApplicationArguments;
import org.springframework.boot.ApplicationRunner;
import org.springframework.context.annotation.Profile;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Transactional;

import java.util.UUID;

/**
 * Creates an isolated full-access account for local development only.
 * This bean is not loaded by staging, test, or production profiles.
 */
@Component
@Profile("local")
public class LocalFullAccessTestAccountSeeder implements ApplicationRunner {
    private final JdbcTemplate jdbc;
    private final PasswordEncoder passwordEncoder;
    private final String fullName;
    private final String email;
    private final String phone;
    private final String password;

    public LocalFullAccessTestAccountSeeder(
            JdbcTemplate jdbc,
            PasswordEncoder passwordEncoder,
            @Value("${app.local-test-admin.full-name:Shyam Patel}") String fullName,
            @Value("${app.local-test-admin.email:shyam.patel@gmail.com}") String email,
            @Value("${app.local-test-admin.phone:9999999999}") String phone,
            @Value("${app.local-test-admin.password:}") String password) {
        this.jdbc = jdbc;
        this.passwordEncoder = passwordEncoder;
        this.fullName = fullName.trim();
        this.email = email.trim().toLowerCase();
        this.phone = phone.trim();
        this.password = password;
    }

    @Override
    @Transactional
    public void run(ApplicationArguments args) {
        if (password.length() < 12) {
            throw new IllegalStateException(
                    "Set LOCAL_TEST_ADMIN_PASSWORD to a local-only password with at least 12 characters.");
        }
        if (fullName.length() < 2 || !email.contains("@") || phone.isBlank()) {
            throw new IllegalStateException("Local full-access test account details are invalid.");
        }

        UUID userId = jdbc.queryForObject(
                """
                INSERT INTO users(id, full_name, email, phone, role, password_hash)
                VALUES (?, ?, ?, ?, 'ADMIN', ?)
                ON CONFLICT (email) DO UPDATE
                    SET full_name = EXCLUDED.full_name,
                        phone = EXCLUDED.phone,
                        role = 'ADMIN',
                        password_hash = EXCLUDED.password_hash
                RETURNING id
                """,
                UUID.class, UUID.randomUUID(), fullName, email, phone, passwordEncoder.encode(password));

        UUID playerId = jdbc.queryForObject(
                """
                INSERT INTO players(id, user_id)
                VALUES (?, ?)
                ON CONFLICT (user_id) DO UPDATE SET user_id = EXCLUDED.user_id
                RETURNING id
                """,
                UUID.class, UUID.randomUUID(), userId);

        // Give the local test administrator management access to all existing workspaces.
        jdbc.update(
                """
                INSERT INTO tournament_staff(tournament_id, user_id, role)
                SELECT id, ?, 'MANAGER' FROM tournaments
                ON CONFLICT (tournament_id, user_id, role) DO NOTHING
                """, userId);
        jdbc.update(
                """
                INSERT INTO team_members(team_id, player_id, role)
                SELECT id, ?, 'MANAGER' FROM teams
                ON CONFLICT (team_id, player_id) DO UPDATE SET role = 'MANAGER'
                """, playerId);

        // Grant every currently implemented paid package against every existing scope.
        // These are local synthetic entitlements, not payment records and never run outside profile=local.
        jdbc.update(
                """
                INSERT INTO user_entitlements
                    (user_id, tournament_id, package_code, activation_source, activated_by)
                SELECT ?, t.id, packages.package_code, 'MANUAL', ?
                FROM tournaments t
                CROSS JOIN (VALUES ('ORGANIZER_PLUS'), ('ORGANIZER_PRO'), ('BROADCAST_ADDON'))
                    AS packages(package_code)
                WHERE NOT EXISTS (
                    SELECT 1 FROM user_entitlements ue
                    WHERE ue.user_id = ? AND ue.tournament_id = t.id
                      AND ue.package_code = packages.package_code
                      AND ue.revoked_at IS NULL
                )
                """, userId, userId, userId);
        jdbc.update(
                """
                INSERT INTO user_entitlements
                    (user_id, team_id, package_code, activation_source, activated_by, expires_at)
                SELECT ?, t.id, packages.package_code, 'MANUAL', ?,
                       CASE WHEN packages.package_code = 'CLUB_ACADEMY_PLUS'
                            THEN now() + interval '1 year' ELSE NULL END
                FROM teams t
                CROSS JOIN (VALUES ('CLUB_ACADEMY_PLUS'), ('ACADEMY_BRANDING'))
                    AS packages(package_code)
                WHERE NOT EXISTS (
                    SELECT 1 FROM user_entitlements ue
                    WHERE ue.user_id = ? AND ue.team_id = t.id
                      AND ue.package_code = packages.package_code
                      AND ue.revoked_at IS NULL
                )
                """, userId, userId, userId);
    }
}
