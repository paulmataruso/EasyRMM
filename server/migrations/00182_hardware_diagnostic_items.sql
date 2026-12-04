-- The outcome of Windows' volume scan (chkdsk /scan) and memory test, kept as a
-- hardware item of kind 'diagnostic' (ADR-0065, slice 7, amended 2026-12-04):
-- the server reads the run's output when the job ends. Also the kinds for
-- hardware RAID controllers, virtual drives and physical drives ('raid_controller',
-- 'raid_volume', 'raid_drive'), read by the agent from the controller's own tool.

-- +goose Up

ALTER TABLE device_hardware_items DROP CONSTRAINT device_hardware_items_kind_check;
ALTER TABLE device_hardware_items ADD CONSTRAINT device_hardware_items_kind_check
    CHECK (kind IN ('memory', 'memory_module', 'board', 'battery', 'memory_errors', 'whea', 'sensor', 'raid', 'psu', 'controller', 'diagnostic', 'raid_controller', 'raid_volume', 'raid_drive'));

-- +goose Down
DELETE FROM device_hardware_items WHERE kind IN ('diagnostic', 'raid_controller', 'raid_volume', 'raid_drive');
ALTER TABLE device_hardware_items DROP CONSTRAINT device_hardware_items_kind_check;
ALTER TABLE device_hardware_items ADD CONSTRAINT device_hardware_items_kind_check
    CHECK (kind IN ('memory', 'memory_module', 'board', 'battery', 'memory_errors', 'whea', 'sensor', 'raid', 'psu', 'controller'));
