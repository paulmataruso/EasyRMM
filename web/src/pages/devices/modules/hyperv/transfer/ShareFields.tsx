import { Link } from "react-router";
import type { Device } from "../../../../../api/types";
import { SelectField, TextField } from "../../../../../components/ui";
import { usePeerHosts } from "../replica/useReplica";

/** A folder on a share: the computer of the organization that serves it, and the path that names that computer. */
export interface Share {
  deviceId: string;
  path: string;
}

export const NO_SHARE: Share = { deviceId: "", path: "" };

/** True when the path is \\server\share\folder. The server and the host check it again. */
export const isSharePath = (path: string) => /^\\\\[^\\]+\\[^\\]+\\[^\\]+/.test(path.trim());

export const shareReady = (s: Share) => s.deviceId !== "" && isSharePath(s.path);

export function ShareFields({ device, value, onChange, label }: { device: Device; value: Share; onChange: (s: Share) => void; label: string }) {
  const hosts = usePeerHosts(device);
  return (
    <>
      <SelectField
        label="Computer that serves the share"
        value={value.deviceId}
        onChange={(e) => {
          const name = hosts.find((h) => h.id === e.target.value)?.name;
          onChange({ deviceId: e.target.value, path: name ? `\\\\${name}\\` : "" });
        }}
        hint="Only computers of this organization can be used."
      >
        <option value="">Choose a computer</option>
        {hosts.map((h) => (
          <option key={h.id} value={h.id}>
            {h.name}
          </option>
        ))}
      </SelectField>
      <TextField
        label={label}
        value={value.path}
        onChange={(e) => onChange({ ...value, path: e.target.value })}
        placeholder={"\\\\fileserver\\share\\folder"}
        className="font-mono"
        autoComplete="off"
        hint={`${device.name} reaches the share with its own computer account (${device.name.split(".")[0]}$): that account needs rights on the share and on the folder.`}
      />
      {value.deviceId !== "" && (
        <p className="text-sm">
          <Link to={`/devices/${value.deviceId}?tab=roles`} className="text-accent hover:underline">
            Set those rights in File shares, on the computer that serves the share
          </Link>
        </p>
      )}
    </>
  );
}
