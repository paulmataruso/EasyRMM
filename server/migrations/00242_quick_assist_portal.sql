-- The Instant Support portal (ADR-0144): a standing, branded public page a
-- break-fix client opens to start a remote-support session themselves, over the
-- existing Quick Assist engine. A public-page request belongs to no customer
-- organization: it is filed under a single hidden "Requests" holding
-- organization and shown to the technicians as the org-less Requests group, and
-- only a request from a generated link carries a real organization. The `portal`
-- flag marks the public-page links and their sessions; the `intake_*` columns
-- hold the caller's self-reported identity, shown on the session in the console
-- and named in the request's notice. The portal's own configuration (whether it
-- is on, and the landing page's title and message) is a JSON row in `settings`
-- under the key `quickassist.portal`, like the Quick Assist branding.
--
-- `organizations.system` marks an organization the server keeps for itself (the
-- Requests holding organization): it is hidden from the organization list, the
-- pickers and search, and it is never billed. Ordinary row-level security
-- already hides it (no one is assigned to it); the flag hides it from the
-- platform administrators who can see every organization.

-- +goose Up
ALTER TABLE quick_assist_links
    ADD COLUMN portal         boolean NOT NULL DEFAULT false,
    ADD COLUMN intake_name    text NOT NULL DEFAULT '' CHECK (char_length(intake_name) <= 120),
    ADD COLUMN intake_company text NOT NULL DEFAULT '' CHECK (char_length(intake_company) <= 120),
    ADD COLUMN intake_phone   text NOT NULL DEFAULT '' CHECK (char_length(intake_phone) <= 40),
    ADD COLUMN intake_issue   text NOT NULL DEFAULT '' CHECK (char_length(intake_issue) <= 1000);

ALTER TABLE organizations
    ADD COLUMN system boolean NOT NULL DEFAULT false;

-- +goose Down
ALTER TABLE organizations
    DROP COLUMN system;

ALTER TABLE quick_assist_links
    DROP COLUMN portal,
    DROP COLUMN intake_name,
    DROP COLUMN intake_company,
    DROP COLUMN intake_phone,
    DROP COLUMN intake_issue;
