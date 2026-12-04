-- The parts a management controller reports over Redfish (ADR-0098): storage
-- controllers, volumes and drives, memory modules and batteries, as hardware
-- item kinds of their own, so that the in-band cards keep their own facts.

-- +goose Up

ALTER TABLE device_hardware_items DROP CONSTRAINT device_hardware_items_kind_check;
ALTER TABLE device_hardware_items ADD CONSTRAINT device_hardware_items_kind_check
    CHECK (kind IN ('memory', 'memory_module', 'board', 'battery', 'memory_errors', 'whea', 'sensor', 'raid', 'psu', 'controller', 'diagnostic', 'raid_controller', 'raid_volume', 'raid_drive',
                    'bmc_controller', 'bmc_volume', 'bmc_drive', 'bmc_memory', 'bmc_battery'));

-- +goose Down
DELETE FROM device_hardware_items WHERE kind IN ('bmc_controller', 'bmc_volume', 'bmc_drive', 'bmc_memory', 'bmc_battery');
ALTER TABLE device_hardware_items DROP CONSTRAINT device_hardware_items_kind_check;
ALTER TABLE device_hardware_items ADD CONSTRAINT device_hardware_items_kind_check
    CHECK (kind IN ('memory', 'memory_module', 'board', 'battery', 'memory_errors', 'whea', 'sensor', 'raid', 'psu', 'controller', 'diagnostic', 'raid_controller', 'raid_volume', 'raid_drive'));
