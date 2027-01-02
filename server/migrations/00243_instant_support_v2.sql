-- Instant Support v2 (ADR-0145). The public intake form now captures only a
-- first and last name, so the four `intake_*` columns added in 00242 (name,
-- company, phone, issue) give way to `intake_first` and `intake_last`. The
-- portal is off on the host and these columns hold nothing yet, so replacing
-- them in place is safe.
--
-- `quick_assist_sessions.code_from_tech` snapshots, at enrolment, whether the
-- session uses the tech-issued code mode (the technician reads the six-digit
-- code to the caller, who types it), so that changing the global setting never
-- strands a session that is already running. In that mode no code exists at
-- enrolment, so `session_code_hash` becomes nullable: it is filled when the
-- technician issues the code.

-- +goose Up
ALTER TABLE quick_assist_links
    DROP COLUMN intake_name,
    DROP COLUMN intake_company,
    DROP COLUMN intake_phone,
    DROP COLUMN intake_issue,
    ADD COLUMN intake_first text NOT NULL DEFAULT '' CHECK (char_length(intake_first) <= 120),
    ADD COLUMN intake_last  text NOT NULL DEFAULT '' CHECK (char_length(intake_last) <= 120);

ALTER TABLE quick_assist_sessions
    ADD COLUMN code_from_tech boolean NOT NULL DEFAULT false,
    ALTER COLUMN session_code_hash DROP NOT NULL;

-- +goose Down
UPDATE quick_assist_sessions SET session_code_hash = ''::bytea WHERE session_code_hash IS NULL;

ALTER TABLE quick_assist_sessions
    ALTER COLUMN session_code_hash SET NOT NULL,
    DROP COLUMN code_from_tech;

ALTER TABLE quick_assist_links
    DROP COLUMN intake_first,
    DROP COLUMN intake_last,
    ADD COLUMN intake_name    text NOT NULL DEFAULT '' CHECK (char_length(intake_name) <= 120),
    ADD COLUMN intake_company text NOT NULL DEFAULT '' CHECK (char_length(intake_company) <= 120),
    ADD COLUMN intake_phone   text NOT NULL DEFAULT '' CHECK (char_length(intake_phone) <= 40),
    ADD COLUMN intake_issue   text NOT NULL DEFAULT '' CHECK (char_length(intake_issue) <= 1000);
