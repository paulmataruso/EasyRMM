import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Alert, Field, Select } from "../../../../../components/ui";
import { useWinmodRead } from "../../winmod";
import { RunDialog } from "../storage/RunDialog";
import { useOffline } from "../storage/offline";
import type { VmPage } from "../types";
import type { IsoRow } from "./images";

/**
 * Puts an image in a virtual machine's DVD drive (tier 2: the machine's name typed). The computer refuses while the image is in another machine, while an
 * operation (a move above all) is open on this one, and while the image is not finished. The machine is sent by its ID.
 */
export function AttachImageDialog({ device, image, onClose }: { device: Device; image: IsoRow; onClose: () => void }) {
  const offline = useOffline(device);
  const vms = useWinmodRead<VmPage>(device.id, "hyperv.vm_list", {});
  const choices = (vms.data?.data?.items ?? []).filter((v) => !v.clustered && !v.incomplete);
  const [id, setId] = useState("");
  const vm = choices.find((v) => v.id === id);
  const elsewhere = image.mountedOn.filter((m) => m.vmId.toLowerCase() !== id.toLowerCase());
  return (
    <RunDialog
      title={`Put ${image.name} in a virtual machine`}
      description="The image goes in the machine's DVD drive (a drive is added when it has none). The file is not changed."
      label="Put in"
      device={device}
      offline={offline}
      valid={vm !== undefined && elsewhere.length === 0}
      onClose={onClose}
      build={() => ({ action: "hyperv.iso_attach", params: { vmId: vm?.id ?? "", vmName: vm?.name ?? "", path: image.path }, subject: vm?.name ?? "" })}
    >
      <Field label="Virtual machine">
        <Select aria-label="Virtual machine" value={id} onChange={(e) => setId(e.target.value)}>
          <option value="">Choose a machine</option>
          {choices.map((v) => (
            <option key={v.id} value={v.id}>
              {v.name}
            </option>
          ))}
        </Select>
      </Field>
      {elsewhere.length > 0 && (
        <Alert tone="warn">
          This image is in a drive of {elsewhere.map((m) => m.vmName).join(", ")}. Take it out there first; an image is in one machine at a time.
        </Alert>
      )}
    </RunDialog>
  );
}

/** Takes an image out of one machine's DVD drive. The file stays on the host. */
export function EjectImageDialog({ device, image, vm, onClose }: { device: Device; image: IsoRow; vm: { vmId: string; vmName: string }; onClose: () => void }) {
  const offline = useOffline(device);
  return (
    <RunDialog
      title={`Take ${image.name} out of ${vm.vmName}`}
      description="The machine's DVD drive is emptied. The image file stays on the host."
      label="Eject"
      device={device}
      offline={offline}
      onClose={onClose}
      build={() => ({ action: "hyperv.iso_eject", params: { vmId: vm.vmId, vmName: vm.vmName }, subject: vm.vmName })}
    />
  );
}

/** Deletes an image file from the host. Refused while any machine, or a checkpoint of one, has it in a drive. */
export function DeleteImageDialog({ device, image, onClose }: { device: Device; image: IsoRow; onClose: () => void }) {
  const offline = useOffline(device);
  const used = image.mountedOn.length > 0;
  return (
    <RunDialog
      title={`Delete ${image.name}`}
      description="The file is deleted from the host. It can be downloaded again."
      label="Delete"
      danger
      device={device}
      offline={offline}
      valid={!used}
      onClose={onClose}
      build={() => ({ action: "hyperv.iso_delete", params: { path: image.path }, subject: image.path })}
    >
      {used && <Alert tone="warn">A machine, or a checkpoint of one, has this image in a drive. Take it out first.</Alert>}
    </RunDialog>
  );
}
