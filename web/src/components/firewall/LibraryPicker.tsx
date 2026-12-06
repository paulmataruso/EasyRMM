import { useState } from "react";
import { useFwLibrary, type FwLibraryEntry, type FwLibraryRule, type FwPlatform } from "../../api/fwLibrary";
import { SelectField } from "../ui";

/** The ports a computer really uses, where the library's SSH and Remote Desktop entries follow them. */
export interface HostPorts {
  ssh?: string[];
  rdp?: string[];
}

/** True when the entry's own port is not known yet. The library's 22 and 3389 are never offered as a guess. */
export function portUnknown(entry: FwLibraryEntry, ports: HostPorts = {}): boolean {
  return (entry.resolve === "ssh_ports" && !ports.ssh?.length) || (entry.resolve === "rdp_port" && !ports.rdp?.length);
}

/** The entry's rules with the includes expanded and the computer's own ports put in. */
export function libraryRules(entry: FwLibraryEntry, all: FwLibraryEntry[], platform: FwPlatform, ports: HostPorts = {}, depth = 0): FwLibraryRule[] {
  const own = entry.rules.filter((r) => !r.platform || r.platform === platform);
  const inner = depth > 3 ? [] : (entry.includes ?? []).flatMap((id) => {
    const e = all.find((x) => x.id === id);
    return e ? libraryRules(e, all, platform, ports, depth + 1) : [];
  });
  const resolved = own.flatMap((r) => {
    if (entry.resolve === "ssh_ports") return (ports.ssh ?? []).map((p) => ({ ...r, port: p }));
    if (entry.resolve === "rdp_port") return (ports.rdp ?? []).map((p) => ({ ...r, port: p }));
    return [r];
  });
  return [...resolved, ...inner];
}

/**
 * "Add from the library": the well-known services (Allow HTTP, HTTPS, SSH, Remote Desktop, …) of the platform. SSH and
 * Remote Desktop follow the computer's own ports (`ports`) and are off until it reports them: 22 and 3389 are never guessed. The caller turns
 * the chosen entry's rules into a rule form, or into rules of a template.
 */
export function LibraryPicker({
  platform,
  onPick,
  ports,
  label = "Add from the library",
}: {
  platform: FwPlatform;
  onPick: (entry: FwLibraryEntry, rules: FwLibraryRule[]) => void;
  ports?: HostPorts;
  label?: string;
}) {
  const lib = useFwLibrary(platform);
  const [last, setLast] = useState<FwLibraryEntry | null>(null);
  const items = lib.data?.items ?? [];
  const usable = items.filter((e) => e.rules.length > 0 || (e.includes?.length ?? 0) > 0);
  return (
    <div>
      <SelectField
        label={label}
        value=""
        disabled={lib.isPending || usable.length === 0}
        hint={lib.isError ? "The library could not be read." : undefined}
        onChange={(e) => {
          const entry = usable.find((x) => x.id === e.target.value);
          if (!entry) return;
          setLast(entry);
          onPick(entry, libraryRules(entry, items, platform, ports));
        }}
      >
        <option value="">{lib.isPending ? "Reading the library…" : "Choose a service…"}</option>
        {usable.map((e) => (
          <option key={e.id} value={e.id} disabled={portUnknown(e, ports)}>
            {portUnknown(e, ports) ? `${e.label} (port not reported yet)` : e.label}
          </option>
        ))}
      </SelectField>
      {last && <p className="mt-1 text-xs text-muted">{last.description}</p>}
      {last?.warning && <p className="mt-1 text-xs text-warn">{last.warning}</p>}
    </div>
  );
}
