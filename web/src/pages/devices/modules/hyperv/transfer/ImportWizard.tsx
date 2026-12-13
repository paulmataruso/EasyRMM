import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Badge, Button, Field, Input, InlineError, Select, Spinner } from "../../../../../components/ui";
import { useUrlState } from "../../../../../lib/urlState";
import { confirmText } from "../../winmod";
import { useSwitches } from "../network/switches";
import { FolderField } from "./FolderField";
import { blockingProblems, diskStateText, importBlocked, incompatibilityText, refusingDisks, type ImportCheck } from "./incompat";
import { useTransferRun } from "./useTransfer";

/**
 * Import of an exported virtual machine, in place (nothing is copied): pick the folder, see what Hyper-V says about it, choose the ID and a
 * switch for an adapter whose switch is not here, type the machine's name, and follow it in Tasks. The check is made before anything is
 * registered and leaves nothing behind.
 */
export function ImportWizard({ device, onClose }: { device: Device; onClose: () => void }) {
  const toast = useToast();
  const url = useUrlState();
  const [path, setPath] = useState("");
  const [checked, setChecked] = useState<ImportCheck | null>(null);
  const [newId, setNewId] = useState(false);
  const [switchId, setSwitchId] = useState("");
  const [typed, setTyped] = useState("");
  const check = useTransferRun<ImportCheck>(device, "hyperv.import_check");
  const start = useTransferRun(device, "hyperv.vm_import");
  const missing = checked?.adapters.some((a) => a.switchMissing) ?? false;
  const switches = useSwitches(device, missing);
  const blocked = checked ? importBlocked(checked) : false;
  const keepId = checked ? !newId && !checked.idInUse : false;
  const ready = checked !== null && !blocked && typed.trim() === checked.name;

  function runCheck(p: string) {
    setChecked(null);
    setTyped("");
    check.mutate(
      { params: { path: p.trim() } },
      {
        onSuccess: (c) => {
          setChecked(c);
          setNewId(c.idInUse);
        },
      },
    );
  }
  function pick(p: string) {
    setPath(p);
    runCheck(p);
  }
  function importIt() {
    if (!checked) return;
    start.mutate(
      {
        params: { path: path.trim(), vmName: checked.name, mode: keepId ? "register" : "newId", ...(switchId ? { switchId } : {}) },
        confirm: confirmText("hyperv.vm_import", checked.name),
      },
      {
        onSuccess: () => {
          toast.success(`Importing ${checked.name}. Follow it in Tasks.`);
          onClose();
          url.set({ section: "tasks", vm: null, view: null });
        },
      },
    );
  }

  return (
    <Dialog
      open
      onClose={onClose}
      title="Import a virtual machine"
      size="lg"
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" disabled={!ready || start.isPending} loading={start.isPending} onClick={importIt}>
            Import
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-4 text-sm">
        <FolderField device={device} label="Folder of the exported virtual machine" value={path} onChange={setPath} onPicked={pick} neededMb={0} />
        <div>
          <Button disabled={path.trim() === "" || check.isPending} loading={check.isPending} onClick={() => runCheck(path)}>
            Check this folder
          </Button>
        </div>
        {check.isPending && <Spinner label="Asking Hyper-V what is in the folder…" />}
        <InlineError error={check.error} />

        {checked && (
          <>
            {blocked && (
              <Alert tone="danger" title="This virtual machine cannot be imported from this folder">
                <ul className="list-disc pl-5">
                  {refusingDisks(checked.disks).map((d) => (
                    <li key={d.path + d.state}>
                      {d.name || "A disk"}: {diskStateText(d.state)}
                    </li>
                  ))}
                  {blockingProblems(checked.problems).map((p) => (
                    <li key={p.code + p.message}>{incompatibilityText(p)}</li>
                  ))}
                </ul>
                <p className="mt-1">Nothing was registered.</p>
              </Alert>
            )}
            {!blocked && checked.problems.length > 0 && (
              <Alert tone="info" title="Hyper-V says">
                <ul className="list-disc pl-5">
                  {checked.problems.map((p) => (
                    <li key={p.code + p.message}>{incompatibilityText(p)}</li>
                  ))}
                </ul>
              </Alert>
            )}
            <div className="flex flex-wrap items-center gap-2">
              <span className="font-medium">{checked.name}</span>
              <Badge>Generation {checked.generation}</Badge>
              <Badge>Version {checked.version}</Badge>
            </div>
            {checked.disks.length > 0 && (
              <ul className="rounded-md border border-line px-3 py-2">
                {checked.disks.map((d) => (
                  <li key={d.path + d.name + d.state} className="py-0.5">
                    <span className="font-mono text-xs">{d.name || "(empty)"}</span> <span className="text-muted">{diskStateText(d.state)}</span>
                  </li>
                ))}
              </ul>
            )}

            <fieldset className="flex flex-col gap-1">
              <legend className="mb-1 text-xs font-medium text-muted">Identifier</legend>
              <label className="flex items-start gap-2">
                <input type="radio" name="import-id" checked={!newId && !checked.idInUse} disabled={checked.idInUse} onChange={() => setNewId(false)} />
                <span>
                  Keep its ID
                  {checked.idInUse && <span className="text-muted"> (a virtual machine with this ID is already on this computer)</span>}
                </span>
              </label>
              <label className="flex items-start gap-2">
                <input type="radio" name="import-id" checked={newId || checked.idInUse} onChange={() => setNewId(true)} />
                <span>Give it a new ID</span>
              </label>
            </fieldset>

            {missing && (
              <Field label="Switch for the adapters whose switch is not on this computer">
                <Select aria-label="Switch" value={switchId} onChange={(e) => setSwitchId(e.target.value)}>
                  <option value="">Leave them disconnected</option>
                  {(switches.data?.data?.switches ?? []).map((s) => (
                    <option key={s.id} value={s.id}>
                      {s.name} ({s.type})
                    </option>
                  ))}
                </Select>
              </Field>
            )}

            <Field label={`Type ${checked.name} to confirm`}>
              <Input aria-label="Virtual machine name" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
            </Field>
          </>
        )}
        <InlineError error={start.error} />
      </div>
    </Dialog>
  );
}
