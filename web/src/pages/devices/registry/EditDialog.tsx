import { useEffect, useMemo, useRef, useState, type FormEvent } from "react";
import { ApiError, errorMessage } from "../../../api/client";
import type { Device, RegistryChangeItem, RegistryExpect, RegistryPrep, RegistryResult, RegistryValue, RegistryView } from "../../../api/types";
import { Dialog } from "../../../components/Dialog";
import { Alert, Badge, Button, InlineError, SelectField, Spinner, TextareaField, TextField } from "../../../components/ui";
import { formatRelative } from "../../../lib/format";
import { EDITABLE_TYPES, EMPTY_FORM, formOf, isEditableType, outcomeText, rawValue, valueOfForm, type ValueForm } from "./registryEdit";
import { locationText, typeName, valueData, valueName, viewName, type Location } from "./registryText";
import { PrepWarnings } from "./PrepWarnings";
import { startChange, startQuery } from "./runQuery";

/** What a dialog changes. A value is added (no `value`) or edited; a key is created under `loc`, or `loc` is deleted. */
export type EditAction =
  | { kind: "value"; loc: Location; value?: RegistryValue }
  | { kind: "deleteValue"; loc: Location; value: RegistryValue }
  | { kind: "newKey"; loc: Location }
  | { kind: "deleteKey"; loc: Location };

const TITLES: Record<EditAction["kind"], string> = {
  value: "Value",
  deleteValue: "Delete value",
  newKey: "New key",
  deleteKey: "Delete key",
};

type Phase = { kind: "preparing" } | { kind: "form" } | { kind: "running"; text: string } | { kind: "done"; result: RegistryResult };

/**
 * One registry change (ADR-0067, Writes): the dialog reads what is there (a prepare), says what will happen and on which
 * computer, warns about protected keys, and sends the change only when the person confirms. Deletes say what goes with
 * them. The agent checks again that nothing changed since the prepare, and keeps a backup, so the Changes list can undo it.
 */
export function EditDialog({ device, view, action, onClose }: { device: Device; view: RegistryView; action: EditAction; onClose: (changed: boolean) => void }) {
  const [phase, setPhase] = useState<Phase>({ kind: "preparing" });
  const [prep, setPrep] = useState<RegistryPrep | null>(null);
  /** The same prepare with the owner and hardening warnings, which the ownership reader takes seconds to give. */
  const [warned, setWarned] = useState<{ pending: boolean; prep: RegistryPrep | null }>({ pending: true, prep: null });
  const [error, setError] = useState<unknown>(null);
  const [full, setFull] = useState<RegistryValue | null>(action.kind === "value" ? (action.value ?? null) : null);
  const [name, setName] = useState(action.kind === "value" ? (action.value?.name ?? "") : "");
  const [form, setForm] = useState<ValueForm>(action.kind === "value" && action.value ? formOf(action.value) : EMPTY_FORM);
  const [keyName, setKeyName] = useState("");
  const [typed, setTyped] = useState("");
  const [needName, setNeedName] = useState(false);
  const [nameError, setNameError] = useState<string | null>(null);
  const gone = useRef(false);
  const editing = action.kind === "value" && action.value !== undefined;
  const existing = action.kind === "value" || action.kind === "deleteValue" ? (action.value ?? null) : null;

  // Read what is there: the value, or the key (and its subtree for a delete), and whether the key is protected.
  useEffect(() => {
    gone.current = false;
    void (async () => {
      try {
        const q = { op: "prepare" as const, view, hive: action.loc.hive, path: action.loc.path, ...(existing ? { valueName: existing.name } : {}) };
        const p = await (await startQuery(device.id, { ...q, skipWarnings: true })).result;
        if (gone.current) return;
        if (p.state !== "reported" || !p.prep) {
          setError(new Error(p.reason || "The registry could not be read."));
          setWarned({ pending: false, prep: null });
          setPhase({ kind: "form" });
          return;
        }
        setPrep(p.prep);
        // Who else sets the value is asked for while the form is open: the form does not wait for it.
        void (async () => {
          try {
            const w = await (await startQuery(device.id, q)).result;
            if (!gone.current) setWarned({ pending: false, prep: w.state === "reported" ? (w.prep ?? null) : null });
          } catch {
            if (!gone.current) setWarned({ pending: false, prep: null });
          }
        })();
        // A value too large for a list is read whole before it is edited.
        if (action.kind === "value" && action.value && (action.value.noData || action.value.cut)) {
          const r = await (await startQuery(device.id, { op: "value", view, hive: action.loc.hive, path: action.loc.path, valueName: action.value.name })).result;
          const one = r.values?.[0];
          if (one && !gone.current) {
            setFull(one);
            setForm(formOf(one));
          }
        }
        setPhase({ kind: "form" });
      } catch (e) {
        if (gone.current) return;
        setError(e);
        setWarned({ pending: false, prep: null });
        setPhase({ kind: "form" });
      }
    })();
    return () => {
      gone.current = true;
    };
    // The action does not change while the dialog is open.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  const protectedKey = prep?.protected === true;
  const mustType = protectedKey || needName;
  const nameMatches = typed.trim().toLowerCase() === device.name.trim().toLowerCase() && typed.trim() !== "";

  const typeFixed = editing && existing !== null && !isEditableType(existing.type);
  const tooBig = editing && (full?.noData === true || full?.cut === true);
  const odd = editing && full?.odd === true;
  const blockedEdit = typeFixed ? "This value’s type is not one the editor changes." : odd ? "This value’s data cannot be shown as text or a number, so it is not edited here." : tooBig ? "This value is too large to edit here." : null;

  const built = useMemo((): { items: RegistryChangeItem[] } | { error: string } => {
    const path = action.loc.path;
    switch (action.kind) {
      case "value": {
        const n = name;
        if (n.length > 16383) return { error: "A value name has at most 16,383 characters." };
        const v = valueOfForm(form);
        if ("error" in v) return v;
        let expect: RegistryExpect | undefined;
        if (editing && prep?.exists) expect = prep.masked ? { lastWrite: prep.lastWrite } : { type: prep.type, sha256: prep.sha256 };
        else expect = { absent: true };
        return { items: [{ action: "set_value", path, name: n, type: form.type, value: v.value, expect }] };
      }
      case "deleteValue":
        return {
          items: [{ action: "delete_value", path, name: action.value.name, expect: prep?.masked ? { lastWrite: prep.lastWrite } : { type: prep?.type, sha256: prep?.sha256 } }],
        };
      case "newKey": {
        const k = keyName;
        if (k === "" || k.includes("\\") || k.length > 255) return { error: "A key name has 1 to 255 characters and no backslash." };
        return { items: [{ action: "create_key", path: [...path, k] }] };
      }
      case "deleteKey":
        return { items: [{ action: "delete_key", path, expect: { lastWrite: prep?.lastWrite } }] };
    }
  }, [action, editing, form, keyName, name, prep]);

  async function submit(e: FormEvent) {
    e.preventDefault();
    if ("error" in built || phase.kind !== "form") return;
    setError(null);
    setNameError(null);
    setPhase({ kind: "running", text: "Sending the change…" });
    try {
      const { run, result } = await startChange(device.id, { hive: action.loc.hive, view, items: built.items, confirmName: mustType ? typed.trim() : undefined });
      setPhase({ kind: "running", text: run.protected ? "Waiting for the computer. This key is protected." : "Waiting for the computer…" });
      const r = await result;
      if (gone.current) return;
      setPhase({ kind: "done", result: r });
    } catch (e2) {
      if (gone.current) return;
      if (e2 instanceof ApiError && e2.field("confirmName")) {
        setNeedName(true);
        setNameError(e2.field("confirmName"));
      } else setError(e2);
      setPhase({ kind: "form" });
    }
  }

  const where = (
    <div className="flex flex-wrap items-center gap-2 text-sm">
      <span className="font-medium">{device.name}</span>
      <span className="text-muted">
        {device.organizationName} / {device.siteName}
      </span>
      <Badge tone={device.online ? "ok" : "warn"}>{device.online ? "Online" : "Offline"}</Badge>
      <Badge tone="info">{viewName(view)}</Badge>
      {device.lastSeenAt && <span className="text-xs text-muted">Last seen {formatRelative(device.lastSeenAt)}</span>}
    </div>
  );

  const isDelete = action.kind === "deleteKey" || action.kind === "deleteValue";
  const title = action.kind === "value" ? (editing ? "Edit value" : "New value") : TITLES[action.kind];
  const target = action.kind === "newKey" ? locationText({ hive: action.loc.hive, path: [...action.loc.path, keyName || "…"] }) : locationText(action.loc);
  const canSend = phase.kind === "form" && !("error" in built) && !blockedEdit && !(mustType && !nameMatches) && !(action.kind === "deleteKey" && prep?.undeletable) && !(editing && prep && !prep.exists);

  return (
    <Dialog
      open
      onClose={() => {
        gone.current = true;
        onClose(phase.kind === "done");
      }}
      title={title}
      description={where}
      size="lg"
      footer={
        phase.kind === "done" ? (
          <Button variant="primary" onClick={() => onClose(true)}>
            Close
          </Button>
        ) : (
          <>
            <Button onClick={() => onClose(false)} disabled={phase.kind === "running"}>
              Cancel
            </Button>
            <Button type="submit" form="registry-edit-form" variant={isDelete ? "danger" : "primary"} disabled={!canSend} loading={phase.kind === "running"}>
              {isDelete ? "Delete" : action.kind === "newKey" ? "Create key" : "Save"}
            </Button>
          </>
        )
      }
    >
      <form id="registry-edit-form" className="flex flex-col gap-3" onSubmit={(e) => void submit(e)}>
        <p className="text-sm">
          <span className="text-muted">Key </span>
          <code className="break-all">{target}</code>
        </p>
        {phase.kind === "preparing" && <Spinner label="Reading what is there…" />}
        {phase.kind === "done" ? (
          <Outcome result={phase.result} />
        ) : (
          phase.kind !== "preparing" && (
            <>
              {device.online === false && (
                <Alert tone="warn" title="This device is offline">
                  A change waits up to 15 minutes for it to come back, then expires and nothing changes.
                </Alert>
              )}
              {protectedKey && (
                <Alert tone="warn" title="This key is protected">
                  {prep?.why}. Changes here can stop the computer starting, or let programs run at start-up, so you confirm with your second factor and type the computer’s name.
                </Alert>
              )}
              {warned.pending && <p className="text-xs text-muted" role="status">Checking who else sets this…</p>}
              <PrepWarnings prep={warned.prep} />
              {prep?.undeletable && (
                <Alert tone="danger" title="This key cannot be deleted here">
                  It is {prep.undeletable}. EasyRMM deletes only a key it can back up whole, so that it can be put back.
                </Alert>
              )}
              {blockedEdit && <Alert tone="info">{blockedEdit}</Alert>}
              {editing && prep && !prep.exists && <Alert tone="warn" title="The value is gone">It was removed since you looked. Close this and read the key again.</Alert>}
              <Body action={action} prep={prep} existing={full ?? existing} form={form} setForm={setForm} name={name} setName={setName} keyName={keyName} setKeyName={setKeyName} editing={editing} blocked={blockedEdit !== null} />
              {"error" in built && (action.kind !== "newKey" || keyName !== "") && <p className="text-xs text-danger">{built.error}</p>}
              {mustType && (
                <TextField
                  label={`Type the computer’s name, ${device.name}, to confirm`}
                  value={typed}
                  onChange={(e) => setTyped(e.target.value)}
                  autoComplete="off"
                  error={nameError}
                  hint="You will be asked for your second factor when you save."
                />
              )}
              <p className="text-xs text-muted">
                {isDelete
                  ? "The agent keeps a backup first, so this can be undone from the Changes list for as long as the result is kept."
                  : "The agent keeps a backup first and checks that nothing changed since you looked. This is recorded in the audit log."}
              </p>
              <InlineError error={error} fields={["confirmName"]} />
              {error instanceof Error && !(error instanceof ApiError) && <p className="text-sm text-danger">{errorMessage(error)}</p>}
            </>
          )
        )}
      </form>
    </Dialog>
  );
}

function Body({ action, prep, existing, form, setForm, name, setName, keyName, setKeyName, editing, blocked }: {
  action: EditAction;
  prep: RegistryPrep | null;
  existing: RegistryValue | null;
  form: ValueForm;
  setForm: (f: ValueForm) => void;
  name: string;
  setName: (s: string) => void;
  keyName: string;
  setKeyName: (s: string) => void;
  editing: boolean;
  blocked: boolean;
}) {
  switch (action.kind) {
    case "newKey":
      return <TextField label="Name of the new key" value={keyName} onChange={(e) => setKeyName(e.target.value)} maxLength={255} autoFocus placeholder="MyKey" hint="Created inside the key above." />;
    case "deleteValue":
      return (
        <Alert tone="danger" title={`Delete the value ${valueName(action.value)}?`}>
          {typeName(action.value.type)}, {action.value.masked ? "masked" : valueData(action.value)}.
        </Alert>
      );
    case "deleteKey":
      return (
        <Alert tone="danger" title="Delete this key and everything in it?">
          {prep
            ? `${(prep.keys ?? 1).toLocaleString("en-US")} ${prep.keys === 1 ? "key" : "keys"} (this one and its subkeys) with ${(prep.values ?? 0).toLocaleString("en-US")} values will be deleted.`
            : "Everything under it will be deleted."}
        </Alert>
      );
    case "value":
      return (
        <>
          <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} disabled={editing} hint={editing ? undefined : "Leave it empty for the key’s (Default) value."} autoFocus={!editing} />
          <SelectField label="Type" value={form.type} onChange={(e) => setForm({ ...form, type: Number(e.target.value) })} disabled={blocked}>
            {EDITABLE_TYPES.map((t) => (
              <option key={t.type} value={t.type}>
                {t.name}
              </option>
            ))}
          </SelectField>
          {editing && prep?.masked && <Alert tone="info" title="This value is masked">Its data is not shown. What you type replaces it.</Alert>}
          <ValueInputs form={form} setForm={setForm} disabled={blocked} />
          {editing && existing && !existing.masked && (
            <p className="text-xs text-muted">
              Now: {typeName(existing.type)}, <span className="font-mono break-all">{valueData(existing)}</span>
            </p>
          )}
        </>
      );
  }
}

export function ValueInputs({ form, setForm, disabled }: { form: ValueForm; setForm: (f: ValueForm) => void; disabled: boolean }) {
  switch (form.type) {
    case 1:
    case 2:
      return <TextareaField label="Data" value={form.text} rows={3} onChange={(e) => setForm({ ...form, text: e.target.value })} disabled={disabled} className="font-mono" />;
    case 7:
      return <TextareaField label="Data" hint="One item per line." value={form.items} rows={4} onChange={(e) => setForm({ ...form, items: e.target.value })} disabled={disabled} className="font-mono" />;
    case 4:
      return <TextField label="Data" hint="A whole number from 0 to 4294967295, or hex such as 0x1F." value={form.number} onChange={(e) => setForm({ ...form, number: e.target.value })} disabled={disabled} className="font-mono" />;
    case 11:
      return <TextField label="Data" hint="A whole number up to 18446744073709551615, or hex such as 0x1F." value={form.number} onChange={(e) => setForm({ ...form, number: e.target.value })} disabled={disabled} className="font-mono" />;
    default:
      return <TextareaField label="Data" hint="Bytes as hex, such as 0A FF 10." value={form.hex} rows={3} onChange={(e) => setForm({ ...form, hex: e.target.value })} disabled={disabled} className="font-mono" />;
  }
}

/** What the agent did: each item's outcome, with the value before and after. */
export function Outcome({ result }: { result: RegistryResult }) {
  if (result.state !== "reported" && result.state !== "unknown") {
    return <Alert tone="danger" title="The change was not made">{result.reason}</Alert>;
  }
  const outs = result.outcomes ?? [];
  if (outs.length === 0) {
    return (
      <Alert tone="warn" title="No answer yet">
        {result.reason || "The agent stopped before it said what happened. Look at the Changes list."}
      </Alert>
    );
  }
  return (
    <div className="flex flex-col gap-2" aria-label="Outcome">
      {outs.map((o) => {
        const b = result.backups?.find((x) => x.i === o.i);
        const before = b?.existed && b.name !== undefined ? rawValue(b.name, b.type ?? 0, b.data, b.size ?? 0, b.masked) : null;
        const after = o.after?.existed && b?.name !== undefined ? rawValue(b.name, o.after.type ?? 0, o.after.data, o.after.size ?? 0, o.after.masked) : null;
        return (
          <Alert key={o.i} tone={o.ok ? "ok" : "danger"} title={o.ok ? "Done" : "Not made"}>
            {o.ok ? "" : outcomeText(o)}
            {o.ok && o.message && <span> {o.message}</span>}
            {before && (
              <p className="font-mono text-xs break-all">
                Before: {typeName(before.type)}, {valueData(before)}
              </p>
            )}
            {after && (
              <p className="font-mono text-xs break-all">
                After: {typeName(after.type)}, {valueData(after)}
              </p>
            )}
          </Alert>
        );
      })}
    </div>
  );
}
