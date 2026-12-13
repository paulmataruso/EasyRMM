import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { FileBrowserDialog } from "../../FileBrowserDialog";
import { useOffline } from "./offline";
import { RunDialog } from "./RunDialog";
import { stemOf } from "./disks";

interface VmRef {
  id: string;
  name: string;
}

/** Pick a disk file in the host's folder browser, then attach it to the machine (its name typed to confirm). */
export function AttachDiskFlow({ device, vm, onClose }: { device: Device; vm: VmRef; onClose: () => void }) {
  const [path, setPath] = useState<string | null>(null);
  if (path === null) {
    return <FileBrowserDialog device={device} action="hyperv.host_browse" title="Choose a disk to attach" mode="file" extensions={[".vhdx", ".vhd"]} onPick={setPath} onClose={onClose} />;
  }
  return <AttachDialog device={device} vm={vm} path={path} onClose={onClose} />;
}

function AttachDialog({ device, vm, path, onClose }: { device: Device; vm: VmRef; path: string; onClose: () => void }) {
  const offline = useOffline(device);
  const name = path.slice(path.lastIndexOf("\\") + 1);
  return (
    <RunDialog
      title={`Attach ${name}`}
      description={`Adds the disk to ${vm.name} on the next free slot. A disk that any machine or checkpoint already uses is refused.`}
      label="Attach"
      device={device}
      offline={offline}
      onClose={onClose}
      build={() => ({ action: "hyperv.vm_disk_attach", params: { vmId: vm.id, vmName: vm.name, path }, subject: vm.name })}
    >
      <p className="break-all text-sm text-muted">{stemOf(name)} at {path}</p>
    </RunDialog>
  );
}

/** Pick a DVD image in the host's folder browser and put it in the machine's DVD drive (a drive is added when there is none). */
export function SetImageFlow({ device, vm, drive, onClose }: { device: Device; vm: VmRef; drive?: { number: number; location: number }; onClose: () => void }) {
  const [path, setPath] = useState<string | null>(null);
  if (path === null) {
    return <FileBrowserDialog device={device} action="hyperv.host_browse" title="Choose a DVD image" mode="file" extensions={[".iso"]} onPick={setPath} onClose={onClose} />;
  }
  return <DvdDialog device={device} vm={vm} drive={drive} path={path} onClose={onClose} />;
}

/** Put an image in a DVD drive, or take it out (path ""). A tier 1 change: no question beyond the dialog itself. */
export function DvdDialog({ device, vm, drive, path, onClose }: { device: Device; vm: VmRef; drive?: { number: number; location: number }; path: string; onClose: () => void }) {
  const offline = useOffline(device);
  return (
    <RunDialog
      title={path ? "Put the image in the DVD drive" : "Eject the DVD image"}
      description={path ? `${path} goes into the DVD drive of ${vm.name}. The file is not changed.` : `Takes the image out of the DVD drive of ${vm.name}. The file stays on the host.`}
      label={path ? "Put in" : "Eject"}
      device={device}
      offline={offline}
      onClose={onClose}
      build={() => ({ action: "hyperv.vm_dvd_set", params: { vmId: vm.id, vmName: vm.name, ...(path ? { path } : {}), ...(drive ? { number: drive.number, location: drive.location } : {}) } })}
    />
  );
}
