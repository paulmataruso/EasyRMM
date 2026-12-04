-- Lifting a lock-out guard by a typed agreement, item by item (ADR-0078, section 6 and "Lock-out guards"): the guards
-- an item's fix was agreed to without, kept on the item (so an approval and an undo carry them) and on each
-- agreement (so the record shows what the person lifted).

-- +goose Up
ALTER TABLE compliance_fix_items ADD COLUMN lifted_guards text[] NOT NULL DEFAULT '{}'
    CHECK (lifted_guards <@ ARRAY['ports_checked', 'lockout_exposed', 'domain_controller']);
ALTER TABLE compliance_fix_agreements ADD COLUMN lifted_guards text[] NOT NULL DEFAULT '{}'
    CHECK (lifted_guards <@ ARRAY['ports_checked', 'lockout_exposed', 'domain_controller']);

-- +goose Down
ALTER TABLE compliance_fix_agreements DROP COLUMN lifted_guards;
ALTER TABLE compliance_fix_items DROP COLUMN lifted_guards;
