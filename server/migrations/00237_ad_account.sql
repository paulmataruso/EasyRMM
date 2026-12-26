-- The Active Directory account (ADR-0125): a credential kind of its own, one
-- at most for an organization and one for each of its sites.

-- +goose Up

ALTER TABLE credentials DROP CONSTRAINT credentials_kind_check;
ALTER TABLE credentials ADD CONSTRAINT credentials_kind_check
    CHECK (kind IN ('login', 'licence_key', 'wifi_key', 'bmc', 'other', 'ssh_key', 'ssh_host_key', 'ca_backup', 'ad_account'));

CREATE UNIQUE INDEX credentials_ad_account_org_key ON credentials (organization_id) WHERE kind = 'ad_account' AND site_id IS NULL;
CREATE UNIQUE INDEX credentials_ad_account_site_key ON credentials (site_id) WHERE kind = 'ad_account' AND site_id IS NOT NULL;

-- +goose Down

SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM credentials WHERE kind = 'ad_account';
DROP INDEX credentials_ad_account_org_key;
DROP INDEX credentials_ad_account_site_key;
ALTER TABLE credentials DROP CONSTRAINT credentials_kind_check;
ALTER TABLE credentials ADD CONSTRAINT credentials_kind_check
    CHECK (kind IN ('login', 'licence_key', 'wifi_key', 'bmc', 'other', 'ssh_key', 'ssh_host_key', 'ca_backup'));
