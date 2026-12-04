import { useEffect, useState } from "react";
import { ScanSearch } from "lucide-react";
import { api } from "../../api/client";
import type { Device, HardeningInput, Job, List } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Button } from "../../components/ui";
import { plural } from "../../lib/format";
import { WINDOWS_MODULES } from "../hardening/windowsText";
import { RECOMMENDED } from "./hardeningText";

export type HardeningPart = { platform: "linux" | "windows"; devices: Device[] };

/**
 * Splits a chosen set of devices into the hardening checks it needs: one job per platform, since one job runs one script
 * (ADR-0051). Devices of another platform, or without an agent, are left out and counted.
 */
export function hardeningCheckParts(devices: Device[]): { parts: HardeningPart[]; left: Device[] } {
  const parts: HardeningPart[] = [];
  for (const platform of ["linux", "windows"] as const) {
    const ds = devices.filter((d) => d.platform === platform && d.agent !== null);
    if (ds.length > 0) parts.push({ platform, devices: ds });
  }
  const left = devices.filter((d) => (d.platform !== "linux" && d.platform !== "windows") || d.agent === null);
  return { parts, left };
}

/** The request for one platform's check: Linux checks its recommended modules, Windows all of its modules. */
export function hardeningCheckInput(p: HardeningPart): HardeningInput {
  const modules = p.platform === "windows" ? WINDOWS_MODULES.map((m) => m.id) : [...RECOMMENDED];
  return {
    deviceIds: p.devices.map((d) => d.id),
    ...(p.platform === "windows" ? { platform: "windows" as const } : {}),
    mode: "check",
    modules,
    options: {},
    waitHours: 24,
  };
}

/** Checks the hardening of the chosen devices at once, Windows and Linux together as one job each. */
export function BulkHardeningCheckDialog({ open, onClose, devices, onDone }: {
  open: boolean;
  onClose: () => void;
  devices: Device[];
  onDone?: () => void;
}) {
  const toast = useToast();
  const { parts, left } = hardeningCheckParts(devices);
  const [busy, setBusy] = useState(false);
  const [failed, setFailed] = useState<string[]>([]);

  async function run() {
    setBusy(true);
    const bad: string[] = [];
    let started = 0;
    for (const p of parts) {
      try {
        await api.post<Job>("/jobs/hardening", hardeningCheckInput(p));
        started += p.devices.length;
      } catch (e) {
        bad.push(`${p.platform === "windows" ? "Windows" : "Linux"}: ${e instanceof Error ? e.message : "the check was refused"}`);
      }
    }
    setBusy(false);
    setFailed(bad);
    if (started > 0) toast.success(`Checking hardening on ${plural(started, "device")}. The findings show on each device when its agent reports.`);
    if (bad.length === 0) {
      onClose();
      onDone?.();
    }
  }

  const name = (p: HardeningPart) => plural(p.devices.length, p.platform === "windows" ? "Windows computer" : "Linux computer");
  return (
    <Dialog
      open={open}
      onClose={onClose}
      title={`Check hardening on ${plural(devices.length, "device")}`}
      description="A check changes nothing. Windows and Linux computers each get their own job."
      footer={
        <>
          <Button onClick={onClose} disabled={busy}>
            Cancel
          </Button>
          <Button variant="primary" loading={busy} disabled={parts.length === 0} icon={<ScanSearch className="size-4" aria-hidden />} onClick={() => void run()}>
            Run {plural(parts.length, "check")}
          </Button>
        </>
      }
    >
      <ul className="list-disc space-y-1 pl-4 text-sm">
        {parts.map((p) => (
          <li key={p.platform}>{name(p)}</li>
        ))}
      </ul>
      {left.length > 0 && (
        <p className="mt-3 text-sm text-muted">
          Left out, as hardening covers only Windows and Linux computers with the EasyRMM agent: {left.map((d) => d.name).join(", ")}.
        </p>
      )}
      {failed.map((m) => (
        <Alert key={m} tone="danger" className="mt-3">
          {m}
        </Alert>
      ))}
    </Dialog>
  );
}

/**
 * The same dialog for a tree node (organization, site or group): it reads every device under the node, then offers the
 * check on them, so the right-click menu and the list's button do one thing.
 */
export function NodeHardeningCheckDialog({ node, onClose }: {
  node: { kind: "organization" | "site" | "group"; id: string; label: string };
  onClose: () => void;
}) {
  const [devices, setDevices] = useState<Device[] | null>(null);
  const [error, setError] = useState<string | null>(null);
  useEffect(() => {
    const ctl = new AbortController();
    const key = node.kind === "organization" ? "organizationId" : node.kind === "site" ? "siteId" : "groupId";
    void (async () => {
      const all: Device[] = [];
      let after: string | undefined;
      try {
        do {
          const page: List<Device> = await api.get<List<Device>>("/devices", { [key]: node.id, limit: 1000, after }, ctl.signal);
          all.push(...page.items);
          after = page.next;
        } while (after);
        setDevices(all);
      } catch (e) {
        if (!ctl.signal.aborted) setError(e instanceof Error ? e.message : "The devices could not be read.");
      }
    })();
    return () => ctl.abort();
  }, [node.kind, node.id]);
  if (devices === null) {
    return (
      <Dialog open onClose={onClose} title={`Check hardening: ${node.label}`} description="Reading the devices.">
        {error ? <Alert tone="danger">{error}</Alert> : null}
      </Dialog>
    );
  }
  return <BulkHardeningCheckDialog open onClose={onClose} devices={devices} />;
}
