-- Two more lock-out guards a typed agreement may lift (ADR-0073 amended 2026-12-04, ADR-0078 "Lock-out guards"):
-- the sign-in rights guard (deny_logon) and the last administrator guard (last_admin).

-- +goose Up
ALTER TABLE compliance_fix_items DROP CONSTRAINT IF EXISTS compliance_fix_items_lifted_guards_check;
ALTER TABLE compliance_fix_items ADD CONSTRAINT compliance_fix_items_lifted_guards_check
    CHECK (lifted_guards <@ ARRAY['ports_checked', 'lockout_exposed', 'domain_controller', 'deny_logon', 'last_admin']);
ALTER TABLE compliance_fix_agreements DROP CONSTRAINT IF EXISTS compliance_fix_agreements_lifted_guards_check;
ALTER TABLE compliance_fix_agreements ADD CONSTRAINT compliance_fix_agreements_lifted_guards_check
    CHECK (lifted_guards <@ ARRAY['ports_checked', 'lockout_exposed', 'domain_controller', 'deny_logon', 'last_admin']);

-- +goose Down
ALTER TABLE compliance_fix_agreements DROP CONSTRAINT IF EXISTS compliance_fix_agreements_lifted_guards_check;
ALTER TABLE compliance_fix_agreements ADD CONSTRAINT compliance_fix_agreements_lifted_guards_check
    CHECK (lifted_guards <@ ARRAY['ports_checked', 'lockout_exposed', 'domain_controller']);
ALTER TABLE compliance_fix_items DROP CONSTRAINT IF EXISTS compliance_fix_items_lifted_guards_check;
ALTER TABLE compliance_fix_items ADD CONSTRAINT compliance_fix_items_lifted_guards_check
    CHECK (lifted_guards <@ ARRAY['ports_checked', 'lockout_exposed', 'domain_controller']);
