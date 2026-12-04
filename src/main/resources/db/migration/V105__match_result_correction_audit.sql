ALTER TABLE matches
    ADD COLUMN IF NOT EXISTS result_version INTEGER NOT NULL DEFAULT 0;

ALTER TABLE matches
    ADD CONSTRAINT ck_matches_result_version_non_negative
    CHECK (result_version >= 0);

CREATE TABLE match_result_corrections (
    correction_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    match_id UUID NOT NULL REFERENCES matches(id) ON DELETE CASCADE,
    previous_version INTEGER NOT NULL,
    new_version INTEGER NOT NULL,
    previous_result JSONB NOT NULL,
    corrected_result JSONB NOT NULL,
    reason VARCHAR(500) NOT NULL,
    actor VARCHAR(255) NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT ck_match_result_correction_versions
        CHECK (previous_version >= 0 AND new_version = previous_version + 1)
);

CREATE INDEX idx_match_result_corrections_history
    ON match_result_corrections(match_id, created_at DESC, correction_id DESC);
