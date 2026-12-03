# Local full-access test account

This account seeder is enabled only when Spring profile `local` is active. It is not loaded by the default, test, staging, or production profiles.

## Default identity

- Name: `Shyam Patel`
- Email: `shyam.patel@gmail.com`
- Role: `ADMIN`

The default phone is `9999999999`; override it with `LOCAL_TEST_ADMIN_PHONE` if it conflicts with an existing local account.

## Start locally

PowerShell:

```powershell
$env:SPRING_PROFILES_ACTIVE = "local"
$env:LOCAL_TEST_ADMIN_PASSWORD = "Choose-A-Local-Password-12+"
$env:LOCAL_TEST_ADMIN_PHONE = "9999999999"
.mvnw spring-boot:run
```

Use a private local password of at least 12 characters. The application hashes it with the configured PasswordEncoder. Do not commit the password or use it outside a local development database.

On startup, the seeder idempotently:
- Creates or upgrades the configured account to platform `ADMIN`.
- Creates its player profile.
- Assigns tournament MANAGER and team MANAGER access for all existing workspaces.
- Adds active synthetic paid entitlements for all existing tournament and team scopes.

The seed does not create payment orders or claim that money was paid. It exists only to exercise paid-feature authorization in local development. Newly created workspaces are picked up on the next local backend restart.

## Verify

After startup, sign in through the normal UI using the configured email/password. Check `GET /api/payments/entitlements` and open the tournament and team features. This endpoint lists the account's active entitlements; feature access remains subject to each feature's normal role and scope checks.

Never enable `SPRING_PROFILES_ACTIVE=local` on a shared, staging, or production deployment.


## Change the local test account password

When the backend is running with `SPRING_PROFILES_ACTIVE=local`, select **Forgot password?** on the login page. The recovery form opens in a new tab and lets you set a new password with confirmation. No email or OTP is sent.

The endpoint updates only the configured `app.local-test-admin.email` account, enforces a 12–72 character password, stores the configured PasswordEncoder hash, and revokes that account's active sessions. The controller is registered only under the `local` Spring profile; it is not available in test, staging, or production.

If the local test account has not been seeded yet, start the backend once with `LOCAL_TEST_ADMIN_PASSWORD` set as shown above. After changing the password in the UI, use the new password at the next sign-in.
