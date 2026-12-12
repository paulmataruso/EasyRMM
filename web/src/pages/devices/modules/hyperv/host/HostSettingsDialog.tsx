import { useState, type FormEvent } from "react";
import { createPortal } from "react-dom";
import { FolderOpen } from "lucide-react";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Button, InlineError, TextField } from "../../../../../components/ui";
import { FileBrowserDialog } from "../../FileBrowserDialog";
import type { HvStatus } from "../types";
import { useHostChange } from "./useHostChange";

/** What hyperv.host_set answers: the values before and after as text, and whether a change needs the service restarted. */
export interface HostSet {
  done: boolean;
  old?: string;
  new?: string;
  restartNeeded: boolean;
}

type HostSettings = NonNullable<HvStatus["host"]>;

/**
 * The host's own settings (ADR-0099 section 4): the two default folders, NUMA spanning and enhanced session mode, in three groups. Only what
 * differs from the host is sent. The computer's name is typed to confirm (a tier 2 change).
 */
export function HostSettingsDialog({ device, host, onClose, onDone }: { device: Device; host: HostSettings; onClose: () => void; onDone: (result: HostSet) => void }) {
  const change = useHostChange(device.id, device.name);
  const [vmPath, setVmPath] = useState(host.vmPath);
  const [vhdPath, setVhdPath] = useState(host.vhdPath);
  const [numa, setNuma] = useState(host.numaSpanning);
  const [enhanced, setEnhanced] = useState(host.enhancedSession);
  const [typed, setTyped] = useState("");
  const [browsing, setBrowsing] = useState<"vm" | "vhd" | null>(null);

  const params: Record<string, unknown> = {};
  if (vmPath.trim() !== host.vmPath) params.vmPath = vmPath.trim();
  if (vhdPath.trim() !== host.vhdPath) params.vhdPath = vhdPath.trim();
  if (numa !== host.numaSpanning) params.numaSpanning = numa;
  if (enhanced !== host.enhancedSession) params.enhancedSession = enhanced;
  const changed = Object.keys(params).length > 0;
  const named = typed.trim().toLowerCase() === device.name.toLowerCase();
  const emptyPath = vmPath.trim() === "" || vhdPath.trim() === "";

  function submit(e: FormEvent) {
    e.preventDefault();
    change.mutate(
      { action: "hyperv.host_set", params },
      { onSuccess: (data) => onDone(data as HostSet) },
    );
  }

  return (
    <Dialog open onClose={onClose} title="Hyper-V host settings" description={`Settings of ${device.name}. Only what you change is sent.`}>
      <form onSubmit={submit} className="flex flex-col gap-4">
        <fieldset className="flex flex-col gap-3">
          <legend className="mb-1 text-sm font-medium">Where new files go</legend>
          <div className="flex items-end gap-2">
            <TextField className="flex-1" label="Virtual machines" hint="New virtual machines are made here." value={vmPath} onChange={(e) => setVmPath(e.target.value)} spellCheck={false} autoComplete="off" />
            <Button type="button" aria-label="Browse for the virtual machine folder" onClick={() => setBrowsing("vm")}>
              <FolderOpen className="size-4" aria-hidden />
            </Button>
          </div>
          <div className="flex items-end gap-2">
            <TextField className="flex-1" label="Virtual hard disks" hint="New disks are made here." value={vhdPath} onChange={(e) => setVhdPath(e.target.value)} spellCheck={false} autoComplete="off" />
            <Button type="button" aria-label="Browse for the virtual disk folder" onClick={() => setBrowsing("vhd")}>
              <FolderOpen className="size-4" aria-hidden />
            </Button>
          </div>
          <p className="text-xs text-muted">The folder must already be there, on a local disk. Existing virtual machines are not moved.</p>
        </fieldset>
        <fieldset className="flex flex-col gap-2">
          <legend className="mb-1 text-sm font-medium">Memory</legend>
          <label className="flex items-start gap-2 text-sm">
            <input type="checkbox" className="mt-1" checked={numa} onChange={(e) => setNuma(e.target.checked)} />
            <span>
              Let virtual machines use memory from more than one NUMA node
              <span className="block text-xs text-muted">Helps a large virtual machine start. The Hyper-V service must be restarted before a change counts.</span>
            </span>
          </label>
        </fieldset>
        <fieldset className="flex flex-col gap-2">
          <legend className="mb-1 text-sm font-medium">Connecting</legend>
          <label className="flex items-start gap-2 text-sm">
            <input type="checkbox" className="mt-1" checked={enhanced} onChange={(e) => setEnhanced(e.target.checked)} />
            <span>
              Allow enhanced session mode
              <span className="block text-xs text-muted">Lets a connection share the clipboard, drives and printers with the virtual machine.</span>
            </span>
          </label>
        </fieldset>
        <TextField
          label={
            <>
              Type the computer&apos;s name, <strong>{device.name}</strong>, to confirm
            </>
          }
          value={typed}
          onChange={(e) => setTyped(e.target.value)}
          autoComplete="off"
        />
        <InlineError error={change.error} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose} disabled={change.isPending}>
            Cancel
          </Button>
          <Button type="submit" variant="primary" loading={change.isPending} disabled={!changed || !named || emptyPath}>
            Save
          </Button>
        </div>
      </form>
      {browsing &&
        createPortal(
          <FileBrowserDialog
            device={device}
            action="hyperv.host_browse"
            title={browsing === "vm" ? "Choose the folder for virtual machines" : "Choose the folder for virtual disks"}
            mode="folder"
            onPick={(picked) => {
              if (browsing === "vm") setVmPath(picked);
              else setVhdPath(picked);
              setBrowsing(null);
            }}
            onClose={() => setBrowsing(null)}
          />,
          document.body,
        )}
    </Dialog>
  );
}
