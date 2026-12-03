-- An approval of an organization's syslog destination names the addresses it
-- covers (ADR-0060 slice 10, ADR-0053's organization policy): a private or local
-- address is dialled only inside them, and moving the destination clears them.
-- An approval given before this named only the host: a host that is an address
-- keeps it; one that is a name must be approved again, so that its addresses are
-- seen.

-- +goose Up
ALTER TABLE syslog_destinations ADD COLUMN approved_prefixes text[] NOT NULL DEFAULT '{}';
UPDATE syslog_destinations SET approved_prefixes = ARRAY[host] WHERE private_approved AND (host ~ '^[0-9]{1,3}([.][0-9]{1,3}){3}$' OR host ~ ':');
UPDATE syslog_destinations SET private_approved = false WHERE private_approved AND approved_prefixes = '{}';

-- +goose Down
ALTER TABLE syslog_destinations DROP COLUMN approved_prefixes;
