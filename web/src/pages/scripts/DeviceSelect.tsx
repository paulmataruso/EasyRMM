import { useId } from "react";
import { useList } from "../../api/hooks";
import type { Device } from "../../api/types";
import { Field, Select } from "../../components/ui";

/** Chooses one device of the organization, site and group above it, to see the scripts it ran. */
export function DeviceSelect({
  organizationId,
  siteId,
  groupId,
  value,
  onChange,
}: {
  organizationId: string;
  siteId: string;
  groupId: string;
  value: string;
  onChange: (v: string) => void;
}) {
  const id = useId();
  const devices = useList<Device>("/devices", {
    organizationId: organizationId || undefined,
    siteId: siteId || undefined,
    groupId: groupId || undefined,
  });
  return (
    <Field label="Device" htmlFor={id} className="min-w-44">
      <Select id={id} value={value} onChange={(e) => onChange(e.target.value)} disabled={devices.isPending} className="max-w-56">
        <option value="">Choose a device</option>
        {devices.items.map((d) => (
          <option key={d.id} value={d.id}>
            {d.name}
          </option>
        ))}
      </Select>
    </Field>
  );
}
