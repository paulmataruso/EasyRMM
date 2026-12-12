import { useState, type ReactNode } from "react";
import type { Device } from "../../../../../api/types";
import { Button, Card } from "../../../../../components/ui";
import type { VmDetail } from "../types";
import { ChangeDialog } from "./useSettings";

/** The shape of every settings form: its fields, a note when something cannot be saved, and one Save that asks for the VM's name. */
export function FormCard({ device, vm, title, action, what, changes, invalid, blocked, onSaved, children, after }: {
  device: Device;
  vm: VmDetail;
  title: string;
  /** The tier 2 action that saves the form, such as `hyperv.vm_set_memory`. */
  action: string;
  /** What the dialog says it changes, such as "the memory". */
  what: string;
  /** The fields that differ from the VM now, as the action's parameters; null or empty when nothing was edited. */
  changes: Record<string, unknown> | null;
  /** A problem with the edited values that stops the save, in a sentence. */
  invalid?: string | null;
  /** Why the card cannot be saved at all (the person's rights, the VM, an offline computer). */
  blocked: string | null;
  onSaved: () => void;
  children: ReactNode;
  /** More of the card, outside its form (buttons with dialogs of their own). */
  after?: ReactNode;
}) {
  const [asking, setAsking] = useState(false);
  const edited = changes !== null && Object.keys(changes).length > 0;
  const why = blocked ?? invalid ?? (edited ? null : "Nothing is changed yet.");
  return (
    <Card title={title}>
      <form
        className="flex flex-col gap-4"
        onSubmit={(e) => {
          e.preventDefault();
          if (!why) setAsking(true);
        }}
      >
        {children}
        <div className="flex flex-wrap items-center gap-3">
          <Button type="submit" variant="primary" disabled={why !== null} title={why ?? undefined}>
            Save
          </Button>
          {invalid && !blocked && <span className="text-xs text-danger">{invalid}</span>}
        </div>
      </form>
      {after}
      {asking && changes && (
        <ChangeDialog
          device={device}
          vm={vm}
          action={action}
          tier={2}
          params={changes}
          title={`Change ${what} of ${vm.name}?`}
          confirmLabel="Save"
          onClose={() => setAsking(false)}
          onDone={onSaved}
        >
          <p>This changes {what} of the virtual machine. Hyper-V refuses anything it does not allow while the virtual machine runs, and nothing is changed then.</p>
        </ChangeDialog>
      )}
    </Card>
  );
}

/** A read-only line under a field: what Hyper-V allows while the VM runs. */
export function FieldNote({ children }: { children: ReactNode }) {
  return <p className="-mt-2 text-xs text-muted">{children}</p>;
}
