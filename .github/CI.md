# CI tiers

## Pull requests: Backend PR Fast CI

Every pull request targeting `main` or `release` runs two jobs in parallel:

- **Backend unit tests and package**: PostgreSQL-backed Maven tests, the frontend/backend match-result contract, and application packaging. Maven dependencies are cached by `setup-java`.
- **Workflow safety and shell contracts**: syntax checks for every shell/Node script and the production/staging deployment, rollback, backup/restore, release-evidence, and image-provenance contract tests.

Superseded runs for the same pull request are cancelled automatically.

## Full integration certification

The full `Backend CI` suite retains the live API, PostgreSQL, RabbitMQ/STOMP, multi-replica, failover, scoring, tournament lifecycle, backup/restore, and deployment-safety certification.

It runs:
- automatically on pushes to `main` and `release`;
- manually through **Actions → Backend CI → Run workflow**; or
- on a pull request when the `full-integration` label is applied, or when its title starts with `[full-integration]`.

Use the `full-integration` label or `[full-integration]` title prefix for changes that materially affect database migrations, authentication/authorization, scoring and match lifecycle, WebSocket/STOMP delivery, tournament lifecycle, payments/entitlements, or deployment/recovery behavior. Keep the label while the PR is being updated so every new commit is fully certified.

## Safety policy

The fast PR workflow does not replace the full integration suite. It moves the expensive live-system certification out of every routine PR run while retaining unit tests, packaging, script syntax, and production/staging safety contracts as parallel PR gates. Full certification remains available before merge for high-risk changes and runs automatically after every merge to `main` or `release`.

No workflow in this change deploys to staging or production, promotes a release, or creates a tag.
