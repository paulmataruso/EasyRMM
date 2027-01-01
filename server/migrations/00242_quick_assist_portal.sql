-- The Instant Support portal (ADR-0144): a standing, branded public page a
-- break-fix client opens to start a remote-support session themselves, over the
-- existing Quick Assist engine. Each "start" mints one one-time link that
-- carries the caller's self-reported identity, so the technician's queue shows
-- who is calling and why. The `portal` flag marks those links; the `intake_*`
-- columns hold the identity, shown on the session in the console and named in
-- the request's notice. The portal's own configuration (whether it is on, which
-- organization its break-fix sessions are filed under, and the landing page's
-- title and message) is a JSON row in `settings` under the key
-- `quickassist.portal`, like the Quick Assist branding.

-- +goose Up
ALTER TABLE quick_assist_links
    ADD COLUMN portal         boolean NOT NULL DEFAULT false,
    ADD COLUMN intake_name    text NOT NULL DEFAULT '' CHECK (char_length(intake_name) <= 120),
    ADD COLUMN intake_company text NOT NULL DEFAULT '' CHECK (char_length(intake_company) <= 120),
    ADD COLUMN intake_phone   text NOT NULL DEFAULT '' CHECK (char_length(intake_phone) <= 40),
    ADD COLUMN intake_issue   text NOT NULL DEFAULT '' CHECK (char_length(intake_issue) <= 1000);

-- +goose Down
ALTER TABLE quick_assist_links
    DROP COLUMN portal,
    DROP COLUMN intake_name,
    DROP COLUMN intake_company,
    DROP COLUMN intake_phone,
    DROP COLUMN intake_issue;
