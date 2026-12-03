import { useEffect, useRef, useState } from "react";
import { Eye, Lock } from "lucide-react";
import { errorMessage } from "../../../api/client";
import type { Device, RegistryRevealed, RegistryValue, RegistryView } from "../../../api/types";
import { Dialog } from "../../../components/Dialog";
import { Alert, Badge, Button, Spinner } from "../../../components/ui";
import { locationText, typeName, valueData, valueName, viewName, type Location } from "./registryText";
import { revealMasked, startQuery } from "./runQuery";

type Phase = { kind: "ask" } | { kind: "reading" } | { kind: "shown"; value: RegistryRevealed } | { kind: "failed"; message: string };

/**
 * Shows one masked value (ADR-0067, Masked values): the agent reads it once, the server keeps it apart, and it is shown
 * only after the session has stepped up. Each reveal is recorded in the audit log with the name and size, never the data.
 * Closing the dialog drops what was shown; revealing again asks the computer again.
 */
export function RevealDialog({ device, view, loc, value, onClose }: { device: Device; view: RegistryView; loc: Location; value: RegistryValue; onClose: () => void }) {
  const [phase, setPhase] = useState<Phase>({ kind: "ask" });
  const gone = useRef(false);
  useEffect(() => {
    gone.current = false;
    return () => {
      gone.current = true;
    };
  }, []);

  async function reveal() {
    setPhase({ kind: "reading" });
    try {
      const r = await (await startQuery(device.id, { op: "reveal", view, hive: loc.hive, path: loc.path, valueName: value.name })).result;
      const one = r.values?.[0];
      if (r.state !== "reported" || !one?.ref) {
        if (!gone.current) setPhase({ kind: "failed", message: r.reason || "The computer did not send the value." });
        return;
      }
      const shown = await revealMasked(one.ref);
      if (!gone.current) setPhase({ kind: "shown", value: shown });
    } catch (e) {
      if (!gone.current) setPhase({ kind: "failed", message: errorMessage(e) });
    }
  }

  return (
    <Dialog
      open
      onClose={onClose}
      title="Reveal a masked value"
      description={
        <span className="flex flex-wrap items-center gap-2 text-sm">
          <span className="font-medium">{device.name}</span>
          <span className="text-muted">
            {device.organizationName} / {device.siteName}
          </span>
          <Badge tone="info">{viewName(view)}</Badge>
        </span>
      }
      footer={
        <>
          <Button onClick={onClose}>{phase.kind === "shown" ? "Hide and close" : "Cancel"}</Button>
          {phase.kind !== "shown" && (
            <Button variant="primary" onClick={() => void reveal()} loading={phase.kind === "reading"} icon={<Eye className="size-4" aria-hidden />}>
              Reveal
            </Button>
          )}
        </>
      }
    >
      <div className="flex flex-col gap-3 text-sm">
        <p>
          <span className="text-muted">Key </span>
          <code className="break-all">{locationText(loc)}</code>
        </p>
        <p>
          <span className="text-muted">Value </span>
          <code className="break-all">{valueName(value)}</code> <Badge tone="neutral" icon={<Lock className="size-3" aria-hidden />}>Masked</Badge>
        </p>
        {phase.kind === "ask" && (
          <Alert tone="info" title="Showing this is recorded">
            You confirm with your second factor. The audit log records who revealed which value and its size, not the data. Nothing else shows it.
          </Alert>
        )}
        {phase.kind === "reading" && <Spinner label="Reading the value from the computer…" />}
        {phase.kind === "failed" && (
          <Alert tone="danger" title="The value was not shown">
            {phase.message}
          </Alert>
        )}
        {phase.kind === "shown" && (
          <div role="region" aria-label="Revealed value" className="rounded-md border border-line p-3">
            <p className="text-xs text-muted">{typeName(phase.value.value.type)}</p>
            <p className="mt-1 font-mono text-sm break-all">{valueData(phase.value.value)}</p>
          </div>
        )}
      </div>
    </Dialog>
  );
}
