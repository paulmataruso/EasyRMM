import { useState, type ReactNode } from "react";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Badge, Button, Field, Input, InlineError, Segmented, Select, Spinner } from "../../../../../components/ui";
import { formatSize } from "../../../../../lib/format";
import { useUrlState } from "../../../../../lib/urlState";
import { CreateFolderTick, folderIsMissing } from "../../CreateFolderTick";
import { confirmText } from "../../winmod";
import { useSwitches } from "../network/switches";
import { FolderField } from "./FolderField";
import { blockingProblems, diskStateText, importBlocked, incompatibilityText, refusingDisks, type ImportCheck, type ShareChecked } from "./incompat";
import { NO_SHARE, ShareFields, shareReady, type Share } from "./ShareFields";
import { useShareCheck, useTransferRun } from "./useTransfer";

/**
 * Import of an exported virtual machine: from a folder of this computer in place, or from a share with a copy (ADR-0115 section 5).
 *
 * In place (nothing is copied): pick the folder, see what Hyper-V says about it, choose the ID and a
 * switch for an adapter whose switch is not here, type the machine's name, and follow it in Tasks. The check is made before anything is
 * registered and leaves nothing behind.
 */
export function ImportWizard({ device, onClose }: { device: Device; onClose: () => void }) {
  const [from, setFrom] = useState<"folder" | "share">("folder");
  const chooser = (
    <Segmented
      label="Import from"
      value={from}
      onChange={setFrom}
      options={[
        { value: "folder", label: "A folder on this computer" },
        { value: "share", label: "A share, with a copy" },
      ]}
    />
  );
  return from === "folder" ? <InPlaceImport device={device} onClose={onClose} chooser={chooser} /> : <CopyImport device={device} onClose={onClose} chooser={chooser} />;
}

function InPlaceImport({ device, onClose, chooser }: { device: Device; onClose: () => void; chooser: ReactNode }) {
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
        {chooser}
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

/**
 * Import with a copy: the export on a share is read, copied into a folder of this computer, checked against the checksums the export
 * listed, and registered there. The share itself is only read.
 */
function CopyImport({ device, onClose, chooser }: { device: Device; onClose: () => void; chooser: ReactNode }) {
  const toast = useToast();
  const url = useUrlState();
  const [share, setShare] = useState<Share>(NO_SHARE);
  const [checked, setChecked] = useState<ShareChecked | null>(null);
  const [destination, setDestination] = useState("");
  const [createFolder, setCreateFolder] = useState(false);
  const [newId, setNewId] = useState(false);
  const [switchId, setSwitchId] = useState("");
  const [typed, setTyped] = useState("");
  const check = useShareCheck(device);
  const start = useTransferRun(device, "hyperv.vm_import");
  const switches = useSwitches(device, checked !== null);
  const keepId = checked ? !newId && !checked.idInUse : false;
  const sizeMb = checked ? Math.ceil(checked.totalBytes / 2 ** 20) : 0;
  const ready = checked !== null && checked.missing.length === 0 && destination.trim() !== "" && typed.trim() === checked.name;

  function change(s: Share) {
    setShare(s);
    setChecked(null);
    setTyped("");
  }
  function runCheck() {
    setChecked(null);
    setTyped("");
    check.mutate(
      { path: share.path.trim(), shareDeviceId: share.deviceId },
      {
        onSuccess: (c) => {
          setChecked(c);
          setNewId(c.idInUse);
        },
      },
    );
  }
  function importIt() {
    if (!checked) return;
    start.mutate(
      {
        params: {
          path: share.path.trim(),
          shareDeviceId: share.deviceId,
          vmName: checked.name,
          mode: "copy",
          idMode: keepId ? "register" : "newId",
          destination: destination.trim(),
          sizeMb,
          ...(createFolder ? { createFolder: true } : {}),
          ...(switchId ? { switchId } : {}),
        },
        confirm: confirmText("hyperv.vm_import", checked.name),
      },
      {
        onSuccess: () => {
          toast.success(`Copying and importing ${checked.name}. Follow it in Tasks.`);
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
            Copy and import
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-4 text-sm">
        {chooser}
        <ShareFields device={device} value={share} onChange={change} label="Folder of the exported virtual machine on the share" />
        <div>
          <Button disabled={!shareReady(share) || check.isPending} loading={check.isPending} onClick={runCheck}>
            Check this export
          </Button>
        </div>
        {check.isPending && <Spinner label="Reading the export on the share…" />}
        <InlineError error={check.error} />

        {checked && (
          <>
            <div className="flex flex-wrap items-center gap-2">
              <span className="font-medium">{checked.name}</span>
              <Badge>Generation {checked.generation}</Badge>
              <Badge>
                {checked.files} files, {formatSize(checked.totalBytes)}
              </Badge>
              <Badge>{checked.encryption === "encrypted" ? "Encrypted connection" : "Connection not encrypted"}</Badge>
            </div>
            {checked.missing.length > 0 && (
              <Alert tone="danger" title="The export on the share is not complete">
                <ul className="list-disc pl-5">
                  {checked.missing.map((m) => (
                    <li key={m} className="font-mono text-xs">
                      {m}
                    </li>
                  ))}
                </ul>
                <p className="mt-1">These files are missing or not the size the export listed. Export the virtual machine again.</p>
              </Alert>
            )}
            {checked.encryption !== "encrypted" && <Alert tone="warn">The virtual machine&apos;s disks cross the network without encryption. The organization has allowed it.</Alert>}

            <FolderField
              device={device}
              label="Copy into this folder"
              value={destination}
              onChange={(v) => {
                setDestination(v);
                setCreateFolder(false);
                start.reset();
              }}
              neededMb={sizeMb}
            />
            <p className="text-muted">
              The machine is copied into a folder named <span className="font-mono">{checked.name}</span> there, checked, and registered. The share is only read.
            </p>

            <fieldset className="flex flex-col gap-1">
              <legend className="mb-1 text-xs font-medium text-muted">Identifier</legend>
              <label className="flex items-start gap-2">
                <input type="radio" name="copy-id" checked={keepId} disabled={checked.idInUse} onChange={() => setNewId(false)} />
                <span>
                  Keep its ID
                  {checked.idInUse && <span className="text-muted"> (a virtual machine with this ID is already on this computer)</span>}
                </span>
              </label>
              <label className="flex items-start gap-2">
                <input type="radio" name="copy-id" checked={!keepId} onChange={() => setNewId(true)} />
                <span>Give it a new ID</span>
              </label>
            </fieldset>

            <Field label="Switch for adapters whose switch is not on this computer">
              <Select aria-label="Switch" value={switchId} onChange={(e) => setSwitchId(e.target.value)}>
                <option value="">Leave them disconnected</option>
                {(switches.data?.data?.switches ?? []).map((s) => (
                  <option key={s.id} value={s.id}>
                    {s.name} ({s.type})
                  </option>
                ))}
              </Select>
            </Field>

            <Field label={`Type ${checked.name} to confirm`}>
              <Input aria-label="Virtual machine name" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
            </Field>
          </>
        )}
        <InlineError error={start.error} />
        {(createFolder || folderIsMissing(start.error)) && <CreateFolderTick checked={createFolder} onChange={setCreateFolder} />}
      </div>
    </Dialog>
  );
}
