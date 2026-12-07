import { useCallback, useState, type ReactNode } from "react";
import { api } from "../api/client";
import type { Device, PackageSearchResponse, PackageSearchResult, PackageSearchSource } from "../api/types";
import { AsyncCombobox } from "./AsyncCombobox";
import { DevicePicker } from "./DevicePicker";
import { Button } from "./ui";

/** The sources whose search runs on a computer (S1 answers choco itself, through the server). */
const ON_COMPUTER: PackageSearchSource[] = ["apt", "dnf", "winget"];

/**
 * The one Package ID field (ADR-0106): suggestions from the server's lookup (Chocolatey) or from a search on a
 * computer (apt, dnf, winget). Anything typed is accepted. Every place that asks for a package ID uses this.
 */
export function PackageIdPicker({ source, value, onChange, label = "Package ID", deviceId, required, hint, error, placeholder, maxLength = 128, className }: {
  source: PackageSearchSource;
  value: string;
  onChange: (value: string) => void;
  label?: ReactNode;
  /** The computer the caller is already working on: searched when the source needs one. */
  deviceId?: string;
  required?: boolean;
  hint?: ReactNode;
  error?: string | null;
  placeholder?: string;
  maxLength?: number;
  className?: string;
}) {
  const needsComputer = ON_COMPUTER.includes(source);
  const [choosing, setChoosing] = useState(false);
  const [chosen, setChosen] = useState<{ source: PackageSearchSource; id: string } | null>(null);
  // A computer chosen for one source is not meant for another.
  const picked = chosen && chosen.source === source ? chosen.id : "";
  const device = picked || (needsComputer ? (deviceId ?? "") : "");

  const search = useCallback(
    async (q: string, signal: AbortSignal) => {
      const r = await api.get<PackageSearchResponse>("/software/package-search", { source, q, ...(device ? { deviceId: device } : {}) }, signal);
      const from = r.via === "device" && r.deviceName ? `Results from ${r.deviceName}'s repositories.` : "";
      const more = r.truncated ? "More packages match. Type more to narrow the list." : "";
      return { items: r.results, disabled: r.disabled, note: [from, r.note || more].filter(Boolean).join(" ") };
    },
    [source, device],
  );

  const classify = useCallback((d: Device) => (d.platform === (source === "winget" ? "windows" : "linux") ? d.canManageSoftware : null), [source]);

  const footer = needsComputer ? (
    <div className="flex flex-col gap-2">
      <div>
        <Button type="button" variant="ghost" size="sm" aria-expanded={choosing} onClick={() => setChoosing((c) => !c)}>
          {choosing ? "Hide computers" : picked ? "Search on another computer" : "Search on a computer"}
        </Button>
      </div>
      {choosing && (
        <DevicePicker
          classify={classify}
          selected={new Set(picked ? [picked] : [])}
          onChange={(next) => {
            const id = [...next].find((x) => x !== picked) ?? "";
            setChosen(id ? { source, id } : null);
          }}
          error={null}
          empty={{ title: "No computer to search on", body: "Searching needs an online computer with the EasyRMM agent, where your role manages software." }}
          excluded={(n) => `${n} not listed: no EasyRMM agent, or your role does not manage software there.`}
        />
      )}
    </div>
  ) : undefined;

  return (
    <AsyncCombobox<PackageSearchResult>
      label={label}
      value={value}
      onChange={onChange}
      search={search}
      itemId={(r) => r.id}
      renderItem={(r) => (
        <>
          <span className="flex flex-wrap items-baseline gap-x-2">
            <span className="font-medium">{r.name}</span>
            <span className="font-mono text-xs text-muted">{r.id}</span>
            {r.version && <span className="text-xs text-subtle">{r.version}</span>}
          </span>
          {r.publisher && <span className="block text-xs text-muted">{r.publisher}</span>}
          {r.summary && <span className="block truncate text-xs text-subtle">{r.summary}</span>}
        </>
      )}
      noun="packages"
      required={required}
      hint={hint}
      error={error}
      placeholder={placeholder}
      maxLength={maxLength}
      className={className}
      footer={footer}
    />
  );
}
