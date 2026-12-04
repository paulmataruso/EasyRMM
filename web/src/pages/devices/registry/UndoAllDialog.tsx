import { useState } from "react";
import { Link } from "react-router";
import type { RegistryUndoAllResult } from "../../../api/types";
import { Dialog } from "../../../components/Dialog";
import { Alert, Button, InlineError, TextField } from "../../../components/ui";
import { plural } from "../../../lib/format";
import { undoAll } from "./runQuery";

/**
 * "Undo on all" for a registry change made on many devices (ADR-0067, Bulk changes): one undo per device, each from its
 * own backup and with its own check. It asks for the second factor and for the number of devices typed. A device whose
 * change cannot be undone (it failed, was undone, its data was removed, or the value changed since) is listed and left
 * alone; "Undo anyway" puts the old data back over a value that changed since.
 */
export function UndoAllDialog({ open, jobId, devices, onClose, onDone }: { open: boolean; jobId: string; devices: number; onClose: () => void; onDone?: () => void }) {
  const [typed, setTyped] = useState("");
  const [anyway, setAnyway] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const [result, setResult] = useState<RegistryUndoAllResult | null>(null);

  const close = () => {
    setTyped("");
    setAnyway(false);
    setError(null);
    setResult(null);
    onClose();
  };
  async function go() {
    setBusy(true);
    setError(null);
    try {
      setResult(await undoAll(jobId, Number(typed.trim()), anyway));
      onDone?.();
    } catch (e) {
      setError(e);
    } finally {
      setBusy(false);
    }
  }
  const matches = typed.trim() === String(devices);
  return (
    <Dialog
      open={open}
      onClose={close}
      title="Undo on all devices"
      description={`Puts back the old data on ${plural(devices, "device")}, each from its own backup.`}
      footer={
        result ? (
          <Button variant="primary" onClick={close}>
            Close
          </Button>
        ) : (
          <>
            <Button onClick={close} disabled={busy}>
              Cancel
            </Button>
            <Button variant="danger" onClick={() => void go()} disabled={!matches} loading={busy}>
              Undo on all
            </Button>
          </>
        )
      }
    >
      {result ? (
        <div className="flex flex-col gap-3">
          <Alert tone={result.undone.length > 0 ? "ok" : "warn"} title={`Undo started on ${plural(result.undone.length, "device")}`}>
            Each device makes its own undo; its result is on the device’s Changes list.
          </Alert>
          {result.skipped.length > 0 && (
            <Alert tone="warn" title={`${plural(result.skipped.length, "device")} left alone`}>
              <ul className="list-disc pl-5">
                {result.skipped.map((s) => (
                  <li key={s.runId}>
                    <Link to={`/devices/${s.deviceId}`} className="underline">
                      Device
                    </Link>
                    : {s.reason}
                  </li>
                ))}
              </ul>
            </Alert>
          )}
        </div>
      ) : (
        <form
          className="flex flex-col gap-3"
          onSubmit={(e) => {
            e.preventDefault();
            if (matches) void go();
          }}
        >
          <p className="text-sm">A device whose change was not made, was already undone, or had its data removed is left alone. You will be asked for your second factor.</p>
          <label className="flex items-center gap-2 text-sm">
            <input type="checkbox" checked={anyway} onChange={(e) => setAnyway(e.target.checked)} />
            Undo anyway where the value changed since (puts the old data over whatever is there now)
          </label>
          <TextField label={`Type ${devices}, the number of devices, to confirm`} value={typed} onChange={(e) => setTyped(e.target.value)} inputMode="numeric" autoComplete="off" />
          <InlineError error={error} />
        </form>
      )}
    </Dialog>
  );
}
