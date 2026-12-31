import { useState } from "react";
import { ConfirmDialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { TextField } from "../../../../../components/ui";
import type { VmDialogProps } from "../vmRegistry";
import { useSettingsRun } from "./useSettings";

/** What the server refuses in a new name, said before the request (hvlib.CheckNewName), or null. */
export function nameProblem(name: string): string | null {
  if (name === "") return "The name cannot be empty.";
  if (/[*?[\]`\\/:"<>|]/.test(name)) return 'The name must not contain * ? [ ] ` \\ / : " < > |.';
  if (/\p{Cc}/u.test(name)) return "The name must not contain control characters.";
  return null;
}

/** Rename: tier 2, a change of the general settings that names only the new name. The current name is typed to confirm. */
export function RenameVmDialog({ device, vm, onClose }: VmDialogProps) {
  const run = useSettingsRun(device);
  const toast = useToast();
  const [value, setValue] = useState(vm.name);
  const name = value.trim();
  const problem = nameProblem(name);
  const replicated = vm.replicationHealth !== "not_applicable" && vm.replicationHealth !== "";
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`Rename ${vm.name}?`}
      confirmLabel="Rename"
      confirmText={vm.name}
      disabled={problem !== null || name === vm.name}
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          { action: "hyperv.vm_set_general", vm, params: { newName: name }, tier: 2 },
          {
            onSuccess: () => {
              toast.success(`${vm.name} is now ${name}.`);
              onClose();
            },
          },
        )
      }
    >
      <div className="flex flex-col gap-3">
        <TextField label="New name" value={value} maxLength={100} autoComplete="off" onChange={(e) => setValue(e.target.value)} />
        {problem && <p className="text-xs text-danger">{problem}</p>}
        <p>Only the virtual machine is renamed. Its folders and files keep their names.</p>
        {replicated && <p>This virtual machine is replicated. Its replica keeps its own name.</p>}
      </div>
    </ConfirmDialog>
  );
}
