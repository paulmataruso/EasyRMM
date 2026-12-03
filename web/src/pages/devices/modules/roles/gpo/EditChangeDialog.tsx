import { useEffect, useState } from "react";
import { api } from "../../../../../api/client";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Button, InlineError, Skeleton } from "../../../../../components/ui";
import { GpoChangeDialog } from "./GpoChange";
import { stagePlan, type EditPlan, type EditRequest } from "./editing";
import type { Gpo } from "./types";

/**
 * A typed change to a GPO's Security Settings, audit policy or scripts. The server plans it (it reads the GPO's files, changes them
 * and keeps the result); this shows what lines change, then sends the plan to the controller in pieces and runs it as one change: a
 * backup is taken, the GPO's files are replaced in a copy, the GPO is checked not to have moved, and Microsoft's Import-GPO puts the copy
 * in. Afterwards the controller reads the GPO back and says whether the files are the ones meant.
 */
export function EditChangeDialog({ device, gpo, request, title, onClose }: { device: Device; gpo: Gpo; request: EditRequest; title: string; onClose: () => void }) {
  const [plan, setPlan] = useState<EditPlan | null>(null);
  const [error, setError] = useState<unknown>(null);
  useEffect(() => {
    let live = true;
    api.post<EditPlan>(`/devices/${device.id}/gpo/edit/plan`, request).then(
      (p) => live && setPlan(p),
      (e) => live && setError(e),
    );
    return () => {
      live = false;
    };
    // The request is fixed for the life of the dialog.
  }, []);

  if (!plan) {
    return (
      <Dialog open onClose={onClose} title={title} description={gpo.name}>
        <InlineError error={error} />
        {!error && <Skeleton className="h-24 w-full" />}
        <div className="flex justify-end pt-3"><Button onClick={onClose}>Close</Button></div>
      </Dialog>
    );
  }
  return (
    <GpoChangeDialog
      device={device}
      title={title}
      description={gpo.name}
      label="Save"
      onClose={onClose}
      prepare={() => stagePlan(device.id, plan.transferId, plan.parts)}
      op={{
        action: "backup_edit",
        params: {
          id: gpo.id, area: plan.area, transferId: plan.transferId, parts: plan.parts, zipSha256: plan.zipSha256,
          expectComputerVersion: plan.versions.computer.directory, expectUserVersion: plan.versions.user.directory,
        },
        subject: `${gpo.name}: ${title}`,
      }}
      defaultName={gpo.default ? gpo.name : undefined}
    >
      <p className="text-sm">These lines change in the GPO&apos;s files:</p>
      <ul className="max-h-60 overflow-auto rounded border border-line p-2 font-mono text-xs">
        {plan.diff.map((d, i) => (
          <li key={i} className={d.op === "+" ? "text-ok" : d.op === "-" ? "text-danger" : "text-muted"}>
            <span className="select-none">{d.op} </span>
            <span className="break-all whitespace-pre-wrap">{d.text}</span>
            {d.file && <span className="ml-2 text-muted">({d.file.split("/").pop()})</span>}
          </li>
        ))}
      </ul>
      <Alert tone="info">
        The GPO&apos;s files are changed by Microsoft&apos;s backup and import, never directly. If the domain does not keep the change as written
        the answer says so, and the backup taken first restores it.
      </Alert>
    </GpoChangeDialog>
  );
}
