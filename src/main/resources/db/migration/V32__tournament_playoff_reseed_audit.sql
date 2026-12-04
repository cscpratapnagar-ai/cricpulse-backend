-- Audit every controlled reset of a stale, not-yet-started playoff bracket.
CREATE TABLE tournament_playoff_reseed_audit (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tournament_id UUID NOT NULL REFERENCES tournaments(id),
    actor_user_id UUID NOT NULL REFERENCES users(id),
    old_top_four JSONB NOT NULL,
    new_top_four JSONB NOT NULL,
    previous_fixtures JSONB NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX idx_tournament_playoff_reseed_audit_tournament_created
    ON tournament_playoff_reseed_audit(tournament_id, created_at DESC);
