-- Alert policies of kind "log": detections over collected logs (ADR-0060,
-- slice 8).
--
-- A log policy names one detection (the fixed set in the server's
-- logdetections package) in check_name, on the policy and on its alerts, as a
-- disk health policy names its check there. A counted detection (failed
-- sign-ins) also takes a threshold of events and minutes; the others take
-- neither, and keep minutes at 1.
--
-- An alert of a log policy counts further matches into value and last_value
-- and notes the latest match in last_match_at. It stays open until someone
-- resolves it, or 7 days pass with no match: a new resolution, expired.
--
-- The defaults are shared policies, on or off as the ADR's table says, which
-- super administrators change or turn off. A name an administrator already
-- uses is tried once more with " (logs)" appended; an installation that has
-- both names gets no default of that detection. alert_policies forces
-- row-level security, on its owner too.

-- +goose Up
ALTER TABLE alert_policies
    DROP CONSTRAINT alert_policies_check_name_check,
    DROP CONSTRAINT alert_policies_check_name,
    ADD CONSTRAINT alert_policies_check_name CHECK (check_name IS NOT NULL AND CASE kind
        WHEN 'disk_health' THEN check_name IN ('failing', 'errors', 'pending', 'wear', 'temperature')
        WHEN 'log' THEN check_name ~ '^[a-z][a-z_]{2,39}$'
        ELSE false END
        OR (kind NOT IN ('disk_health', 'log') AND check_name IS NULL));

ALTER TABLE alerts
    DROP CONSTRAINT alerts_check_name_check,
    DROP CONSTRAINT alerts_check_name,
    DROP CONSTRAINT alerts_resolution_check,
    ADD CONSTRAINT alerts_check_name CHECK (check_name IS NOT NULL AND CASE kind
        WHEN 'disk_health' THEN check_name IN ('failing', 'errors', 'pending', 'wear', 'temperature')
        WHEN 'log' THEN check_name ~ '^[a-z][a-z_]{2,39}$'
        ELSE false END
        OR (kind NOT IN ('disk_health', 'log') AND check_name IS NULL)),
    ADD COLUMN last_match_at timestamptz,
    ADD CONSTRAINT alerts_resolution_check CHECK (resolution IN ('cleared', 'manual', 'not_covered', 'policy_off',
        'policy_changed', 'policy_deleted', 'subject_gone', 'module_off', 'role_removed', 'not_applicable', 'suppressed',
        'uninstalled', 'expired'));

SELECT set_config('easyrmm.scope_all', 'on', true);
WITH wanted (name, description, check_name, threshold, minutes, severity, enabled) AS (VALUES
    ('Log cleared', 'A Windows event log was cleared (Security 1102, System 104), by someone outside EasyRMM.', 'log_cleared', NULL::integer, 1, 'critical', true),
    ('Audit policy changed', 'The audit policy changed (Windows 4719, auditd CONFIG_CHANGE). Changes EasyRMM made itself are shown in the logs and raise no alert.', 'audit_policy_changed', NULL, 1, 'warning', true),
    ('Malware found', 'Microsoft Defender found or acted on malware (1006, 1015, 1116, 1117), or ClamAV or Defender for Endpoint on Linux found a threat.', 'malware_found', NULL, 1, 'critical', true),
    ('Protection turned off', 'Microsoft Defender''s protection was turned off or its settings weakened (5001, 5010, 5012). Changes EasyRMM made itself raise no alert.', 'protection_off', NULL, 1, 'critical', true),
    ('Tamper Protection blocked a change', 'Something tried to change a setting Tamper Protection guards (Defender 5013).', 'tamper_blocked', NULL, 1, 'warning', true),
    ('Privileged group changed', 'Someone was added to Administrators, Domain Admins, Enterprise Admins or Schema Admins (4728, 4732, 4756), or to sudo or wheel on Linux.', 'privileged_group', NULL, 1, 'warning', true),
    ('Failed sign-ins', 'At least this many failed sign-ins (Windows 4625, SSH failures) on one computer within the minutes set.', 'failed_signins', 20, 10, 'warning', true),
    ('Sudo refused', 'sudo refused a command or a user.', 'sudo_refused', NULL, 1, 'warning', true),
    ('Account created', 'A user account was created (4720, auditd ADD_USER).', 'account_created', NULL, 1, 'warning', false),
    ('Account locked out', 'An account was locked out (4740).', 'account_locked', NULL, 1, 'warning', false),
    ('Service installed', 'A service was installed (7045, 4697). Software installs do this too.', 'service_installed', NULL, 1, 'warning', false)
), first AS (
    INSERT INTO alert_policies (name, description, kind, check_name, threshold, minutes, severity, enabled)
    SELECT name, description, 'log', check_name, threshold, minutes, severity, enabled FROM wanted
    ON CONFLICT DO NOTHING
    RETURNING check_name
)
INSERT INTO alert_policies (name, description, kind, check_name, threshold, minutes, severity, enabled)
SELECT name || ' (logs)', description, 'log', check_name, threshold, minutes, severity, enabled
FROM wanted WHERE check_name NOT IN (SELECT check_name FROM first)
ON CONFLICT DO NOTHING;

-- +goose Down
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alerts WHERE kind = 'log';
DELETE FROM alert_policies WHERE kind = 'log';
UPDATE alerts SET resolution = 'cleared' WHERE resolution = 'expired';
ALTER TABLE alerts
    DROP CONSTRAINT alerts_resolution_check,
    DROP COLUMN last_match_at,
    DROP CONSTRAINT alerts_check_name,
    ADD CONSTRAINT alerts_check_name CHECK ((kind = 'disk_health') = (check_name IS NOT NULL)),
    ADD CONSTRAINT alerts_check_name_check CHECK (check_name IN ('failing', 'errors', 'pending', 'wear', 'temperature')),
    ADD CONSTRAINT alerts_resolution_check CHECK (resolution IN ('cleared', 'manual', 'not_covered', 'policy_off',
        'policy_changed', 'policy_deleted', 'subject_gone', 'module_off', 'role_removed', 'not_applicable', 'suppressed',
        'uninstalled'));
ALTER TABLE alert_policies
    DROP CONSTRAINT alert_policies_check_name,
    ADD CONSTRAINT alert_policies_check_name CHECK ((kind = 'disk_health') = (check_name IS NOT NULL)),
    ADD CONSTRAINT alert_policies_check_name_check CHECK (check_name IN ('failing', 'errors', 'pending', 'wear', 'temperature'));
