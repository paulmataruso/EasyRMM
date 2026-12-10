import { useCallback, useEffect, useState, type ReactNode } from "react";
import { api, errorMessage } from "../api/client";
import type { Device, PackageIndexStatus, PackageSearchResponse, PackageSearchResult, PackageSearchSource } from "../api/types";
import { formatDateTime, formatRelative } from "../lib/format";
import { AsyncCombobox } from "./AsyncCombobox";
import { DevicePicker } from "./DevicePicker";
import { Button } from "./ui";

/** The sources whose search runs on a computer (S1 answers choco itself, through the server). */
const ON_COMPUTER: PackageSearchSource[] = ["apt", "dnf", "winget"];

/**
 * The one Package ID field (ADR-0106, ADR-0107): suggestions from the server's own package index, which answers at
 * once, or from a search on a computer where the index has nothing (apt, dnf, winget). Anything typed is accepted.
 * Every place that asks for a package ID uses this.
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
  // When the index that answered was loaded: shown under the field, with the button that loads it again.
  const [indexedAt, setIndexedAt] = useState("");

  const search = useCallback(
    async (q: string, signal: AbortSignal) => {
      // A computer chosen by hand is searched itself; the computer the caller is working on only says which OS release.
      const r = await api.get<PackageSearchResponse>(
        "/software/package-search",
        { source, q, ...(device ? { deviceId: device } : {}), ...(picked ? { via: "device" } : {}) },
        signal,
      );
      setIndexedAt(r.via === "index" ? (r.indexedAt ?? "") : "");
      const from = r.via === "device" && r.deviceName ? `Results from ${r.deviceName}'s repositories.` : "";
      const more = r.truncated ? "More packages match. Type more to narrow the list." : "";
      return { items: r.results, disabled: r.disabled, note: [from, r.note || more].filter(Boolean).join(" ") };
    },
    [source, device, picked],
  );

  const classify = useCallback((d: Device) => (d.platform === (source === "winget" ? "windows" : "linux") ? d.canManageSoftware : null), [source]);

  const footer = (
    <div className="flex flex-col gap-2">
      {indexedAt && <IndexFreshness at={indexedAt} />}
      {needsComputer && (
        <div>
          <Button type="button" variant="ghost" size="sm" aria-expanded={choosing} onClick={() => setChoosing((c) => !c)}>
            {choosing ? "Hide computers" : picked ? "Search on another computer" : "Search on a computer"}
          </Button>
        </div>
      )}
      {needsComputer && choosing && (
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
  );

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

/**
 * "Package index from <time>" and the button that loads it again (ADR-0107). The refresh runs on the server in the
 * background and takes a few minutes; the line says so while it runs, and the new list is used by the next search.
 */
function IndexFreshness({ at }: { at: string }) {
  const [state, setState] = useState<"idle" | "starting" | "running" | "done">("idle");
  const [failure, setFailure] = useState("");

  useEffect(() => {
    if (state !== "running") return;
    let stop = false;
    const timer = setInterval(() => {
      api.get<PackageIndexStatus>("/software/package-index").then(
        (st) => {
          if (!stop && !st.refreshing) setState("done");
        },
        () => {},
      );
    }, 4000);
    return () => {
      stop = true;
      clearInterval(timer);
    };
  }, [state]);

  async function refresh() {
    setState("starting");
    setFailure("");
    try {
      await api.post("/software/package-index/refresh");
      setState("running");
    } catch (e) {
      setFailure(errorMessage(e));
      setState("idle");
    }
  }

  return (
    <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-subtle">
      <span title={formatDateTime(at)}>
        {state === "running" ? "Refreshing the package index. This takes a few minutes; the next search uses the new list." : state === "done" ? "Package index refreshed." : `Package index from ${formatRelative(at)}.`}
      </span>
      <Button type="button" variant="ghost" size="sm" disabled={state === "starting" || state === "running"} onClick={() => void refresh()}>
        Refresh index
      </Button>
      {failure && <span role="alert" className="text-danger">{failure}</span>}
    </div>
  );
}
