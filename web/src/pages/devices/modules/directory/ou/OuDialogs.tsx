import { useState } from "react";
import { Alert, Button, TextField } from "../../../../../components/ui";
import { ActionDialog, Done } from "../ActionDialog";
import { OuPicker } from "../OuPicker";
import { confirmFor, useWinmod, type Finished } from "../useWinmod";
import type { OuDetail, OuPlaced } from "./types";

// The changes to organizational units. Each is mounted only while open, so its fields start afresh. `onClose` is
// given the unit's new place when the change moved it.

interface Props {
  deviceId: string;
  unit: OuDetail;
  onClose: (changed: boolean, dn?: string) => void;
}

/** Remembers where a successful change left the unit, for the caller to select it. */
function usePlaced(onClose: Props["onClose"]) {
  const [dn, setDn] = useState<string>();
  return {
    keep: <T extends OuPlaced>(r: Finished<T>) => {
      if (r.ok) setDn(r.data?.dn);
      return r;
    },
    close: (changed: boolean) => onClose(changed, dn),
  };
}

function Tick({ label, checked, onChange }: { label: string; checked: boolean; onChange: (v: boolean) => void }) {
  return (
    <label className="flex items-start gap-2 text-sm">
      <input type="checkbox" className="mt-1" checked={checked} onChange={(e) => onChange(e.target.checked)} />
      <span>{label}</span>
    </label>
  );
}

export function CreateOuDialog({ deviceId, parent, onClose }: { deviceId: string; parent: string; onClose: Props["onClose"] }) {
  const run = useWinmod(deviceId);
  const [at, setAt] = useState(parent);
  const [elsewhere, setElsewhere] = useState(false);
  const [name, setName] = useState("");
  const [description, setDescription] = useState("");
  const [protect, setProtect] = useState(true);
  const placed = usePlaced(onClose);
  const n = name.trim();
  return (
    <ActionDialog
      open
      title="New organizational unit"
      verb="Create"
      ready={at !== "" && n !== ""}
      submit={async () =>
        placed.keep(await run<OuPlaced>("ou_create", { parent: at, name: n, protect, ...(description.trim() ? { description: description.trim() } : {}) }, confirmFor("ou_create", n)))
      }
      done={() => <Done>The organizational unit was created.</Done>}
      onClose={placed.close}
    >
      {elsewhere ? (
        <OuPicker deviceId={deviceId} value={at} onChange={setAt} />
      ) : (
        <div className="text-sm">
          <span className="text-xs text-muted">Created in: </span>
          <span className="font-mono text-xs break-all">{at}</span>{" "}
          <Button variant="ghost" size="sm" className="!h-auto !px-0 text-accent hover:underline" onClick={() => setElsewhere(true)}>
            Choose another place
          </Button>
        </div>
      )}
      <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={64} autoComplete="off" />
      <TextField label="Description" value={description} onChange={(e) => setDescription(e.target.value)} maxLength={200} autoComplete="off" />
      <Tick label="Protect from accidental deletion" checked={protect} onChange={setProtect} />
    </ActionDialog>
  );
}

export function RenameOuDialog({ deviceId, unit, onClose }: Props) {
  const run = useWinmod(deviceId);
  const [name, setName] = useState(unit.name);
  const placed = usePlaced(onClose);
  const n = name.trim();
  return (
    <ActionDialog
      open
      title={`Rename ${unit.name}`}
      description="Scripts and settings that name this unit by its path must be updated by hand."
      verb="Rename"
      ready={n !== "" && n !== unit.name}
      submit={async () => placed.keep(await run<OuPlaced>("ou_rename", { dn: unit.dn, name: n }, confirmFor("ou_rename", unit.dn)))}
      done={() => <Done>The organizational unit was renamed.</Done>}
      onClose={placed.close}
    >
      <TextField label="New name" value={name} onChange={(e) => setName(e.target.value)} maxLength={64} autoComplete="off" />
    </ActionDialog>
  );
}

export function EditOuDialog({ deviceId, unit, onClose }: Props) {
  const run = useWinmod(deviceId);
  const [description, setDescription] = useState(unit.description);
  const [protect, setProtect] = useState(unit.protectedFromDelete);
  const d = description.trim();
  const params = {
    ...(d !== unit.description ? { description: d } : {}),
    ...(protect !== unit.protectedFromDelete ? { protect } : {}),
  };
  return (
    <ActionDialog
      open
      title={`Edit ${unit.name}`}
      verb="Save"
      ready={Object.keys(params).length > 0}
      submit={() => run("ou_set", { dn: unit.dn, ...params }, confirmFor("ou_set", unit.dn))}
      done={() => <Done>The organizational unit was changed.</Done>}
      onClose={(changed) => onClose(changed)}
    >
      <TextField label="Description" value={description} onChange={(e) => setDescription(e.target.value)} maxLength={200} autoComplete="off" />
      <Tick label="Protect from accidental deletion" checked={protect} onChange={setProtect} />
      {unit.protectedFromDelete && !protect && <Alert tone="warn">Without protection this unit can be deleted or moved by mistake.</Alert>}
    </ActionDialog>
  );
}

export function MoveOuDialog({ deviceId, unit, onClose }: Props) {
  const run = useWinmod(deviceId);
  const [target, setTarget] = useState("");
  const [unprotect, setUnprotect] = useState(false);
  const placed = usePlaced(onClose);
  const lower = target.toLowerCase();
  const own = lower === unit.dn.toLowerCase() || lower.endsWith(`,${unit.dn.toLowerCase()}`);
  return (
    <ActionDialog
      open
      title={`Move ${unit.name}`}
      description="Everything inside moves with it, and the group policies that apply to it can change."
      verb="Move"
      danger
      ready={target !== "" && !own && lower !== unit.parent.toLowerCase() && (!unit.protectedFromDelete || unprotect)}
      submit={async () =>
        placed.keep(
          await run<OuPlaced>("ou_move", { dn: unit.dn, targetOu: target, ...(unit.protectedFromDelete ? { removeProtection: true } : {}) }, confirmFor("ou_move", unit.dn)),
        )
      }
      done={() => <Done>The organizational unit was moved.</Done>}
      onClose={placed.close}
    >
      <OuPicker deviceId={deviceId} value={target} onChange={setTarget} />
      {own && <p className="text-xs text-danger">A unit cannot be moved into itself or into one inside it.</p>}
      {unit.protectedFromDelete && (
        <Tick label="This unit is protected from accidental deletion. Turn protection off for the move and on again afterwards." checked={unprotect} onChange={setUnprotect} />
      )}
    </ActionDialog>
  );
}

export function DeleteOuDialog({ deviceId, unit, recycleBin, onClose }: Props & { recycleBin: boolean }) {
  const run = useWinmod(deviceId);
  const [unprotect, setUnprotect] = useState(false);
  return (
    <ActionDialog
      open
      title={`Delete ${unit.name}`}
      description={recycleBin ? "It can be restored from the Active Directory Recycle Bin." : "The Recycle Bin is off: it is gone for good."}
      verb="Delete"
      danger
      confirmWord={unit.inside === 0 ? unit.name : undefined}
      ready={unit.inside === 0 && (!unit.protectedFromDelete || unprotect)}
      submit={() => run("ou_delete", { dn: unit.dn, ...(unit.protectedFromDelete ? { removeProtection: true } : {}) }, confirmFor("ou_delete", unit.dn))}
      done={() => <Done>The organizational unit was deleted.</Done>}
      onClose={(changed) => onClose(changed)}
    >
      {unit.inside > 0 ? (
        <Alert tone="warn">
          It is not empty: {unit.inside === 1 ? "1 object is" : `${unit.inside} objects are`} inside it. Move or delete them first.
        </Alert>
      ) : (
        <p className="text-sm">It is empty.</p>
      )}
      {unit.gpos.length > 0 && (
        <p className="text-sm">
          Group policy links removed with it: {unit.gpos.map((g) => g.name || g.id).join(", ")}. The policies themselves stay.
        </p>
      )}
      {unit.inside === 0 && unit.protectedFromDelete && (
        <Tick label="This unit is protected from accidental deletion. Turn protection off and delete it." checked={unprotect} onChange={setUnprotect} />
      )}
    </ActionDialog>
  );
}
