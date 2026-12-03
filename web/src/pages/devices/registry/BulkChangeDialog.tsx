import { useEffect, useMemo, useState, type ChangeEvent, type FormEvent } from "react";
import { Link } from "react-router";
import { ApiError } from "../../../api/client";
import type { RegistryBulkRun, RegistryChangeItem, RegistryHive, RegistryView, TargetPreview } from "../../../api/types";
import { Dialog } from "../../../components/Dialog";
import { Alert, Button, InlineError, SelectField, Spinner, TextField } from "../../../components/ui";
import { plural } from "../../../lib/format";
import { ValueInputs } from "./EditDialog";
import { EDITABLE_TYPES, EMPTY_FORM, valueOfForm, type ValueForm } from "./registryEdit";
import { HIVE_NAMES } from "./registryText";
import { previewTargets, startBulkChange, type JobTarget } from "./runQuery";
import { UndoAllDialog } from "./UndoAllDialog";

type Op = "set_value" | "delete_value" | "create_key" | "delete_key" | "import";

const MAX_BYTES = 256 * 1024;

function toBase64(buf: ArrayBuffer): string {
  const bytes = new Uint8Array(buf);
  let bin = "";
  for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(bin);
}

const OPS: { value: Op; label: string }[] = [
  { value: "set_value", label: "Set a value" },
  { value: "delete_value", label: "Delete a value" },
  { value: "create_key", label: "Create a key" },
  { value: "delete_key", label: "Delete a key (and what is under it)" },
  { value: "import", label: "Import a .reg file" },
];

/** A key typed as Registry Editor writes it, with or without the hive's name: the hive and the names of the key. */
export function parseKey(text: string, hive: RegistryHive): { hive: RegistryHive; path: string[] } {
  const parts = text.split("\\").filter((p) => p !== "");
  const first = parts[0]?.toUpperCase();
  for (const h of Object.keys(HIVE_NAMES) as RegistryHive[]) {
    if (first === h || first === HIVE_NAMES[h]) return { hive: h, path: parts.slice(1) };
  }
  return { hive, path: parts };
}

const targetText = (t: JobTarget) => (t.kind === "devices" ? plural(t.devices.length, "chosen device") : t.label);

/**
 * One registry change on many devices (ADR-0067, Bulk changes; ADR-0064, Targets). The targets are devices chosen one by
 * one, or an organization, a site or a device group: those show what they resolve to before anything runs, with the
 * devices that are left out and why. Running asks for the second factor and for the number of devices typed. Nothing
 * is prepared per device: each device backs up first, makes the change, reads it back and reports, and "Undo on all"
 * reverses it. A masked value is set on one device at a time.
 */
export function BulkChangeDialog({ open, onClose, targets, initial }: { open: boolean; onClose: () => void; targets: JobTarget[]; initial?: { hive: RegistryHive; path: string[] } }) {
  const [which, setWhich] = useState(0);
  const target = targets[Math.min(which, targets.length - 1)]!;
  const [op, setOp] = useState<Op>("set_value");
  const [hive, setHive] = useState<RegistryHive>(initial?.hive ?? "HKLM");
  const [view, setView] = useState<RegistryView>("64");
  const [key, setKey] = useState(initial ? initial.path.join("\\") : "");
  const [name, setName] = useState("");
  const [form, setForm] = useState<ValueForm>(EMPTY_FORM);
  const [typed, setTyped] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const [started, setStarted] = useState<RegistryBulkRun | null>(null);
  const [undoing, setUndoing] = useState(false);
  const [counts, setCounts] = useState<{ for: string; counts: TargetPreview | null; error: unknown } | null>(null);
  // A .reg file for an import, read as base64; the server says what it does.
  const [file, setFile] = useState<{ name: string; b64: string } | null>(null);
  const [fileError, setFileError] = useState<string | null>(null);
  const [reload, setReload] = useState(0);

  const selection = target.kind === "devices" ? null : { kind: target.kind, id: target.id };
  const importing = op === "import" && file !== null;
  const selKey = `${selection ? `${selection.kind}:${selection.id}` : "devices"}:${reload}:${importing ? file.b64.length : 0}`;
  // What the selection resolves to now, and what the file does. A device chosen one by one counts as itself.
  useEffect(() => {
    if (!open || (!selection && !importing)) return;
    let live = true;
    previewTargets(selection, importing ? file.b64 : undefined).then(
      (c) => live && setCounts({ for: selKey, counts: c, error: null }),
      (e: unknown) => live && setCounts({ for: selKey, counts: null, error: e }),
    );
    return () => {
      live = false;
    };
    // The selection is read from its key.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open, selKey]);
  const current = counts?.for === selKey ? counts : null;
  const reading = (selection !== null || importing) && current === null;
  const willRun = target.kind === "devices" ? target.devices.length : (current?.counts?.willRun ?? 0);
  const summary = importing ? current?.counts?.import : undefined;

  async function pick(e: ChangeEvent<HTMLInputElement>) {
    const f = e.target.files?.[0];
    if (!f) return;
    setFileError(null);
    if (f.size > MAX_BYTES) return setFileError("The file is larger than 256 KiB. Split it.");
    setFile({ name: f.name, b64: toBase64(await f.arrayBuffer()) });
    setTyped("");
  }

  const built = useMemo((): { hive?: RegistryHive; items?: RegistryChangeItem[]; file?: string } | { error: string } => {
    if (op === "import") return file ? { file: file.b64 } : { error: "Choose a .reg file." };
    const k = parseKey(key, hive);
    if (op === "create_key" || op === "delete_key") {
      if (k.path.length === 0) return { error: "Name a key under a hive." };
      return { hive: k.hive, items: [{ action: op, path: k.path }] };
    }
    if (k.path.length === 0) return { error: "Name the key that holds the value." };
    if (name.length > 16383) return { error: "A value name has at most 16,383 characters." };
    if (op === "delete_value") return { hive: k.hive, items: [{ action: "delete_value", path: k.path, name }] };
    const v = valueOfForm(form);
    if ("error" in v) return v;
    return { hive: k.hive, items: [{ action: "set_value", path: k.path, name, type: form.type, value: v.value }] };
  }, [op, key, hive, name, form, file]);

  const typedOk = typed.trim() === String(willRun) && willRun > 0;
  const canRun = !("error" in built) && typedOk && !busy && !reading && willRun > 0 && (op !== "import" || (summary !== undefined && current?.error == null));

  const close = () => {
    setStarted(null);
    setTyped("");
    setError(null);
    onClose();
  };

  async function submit(e: FormEvent) {
    e.preventDefault();
    if ("error" in built || !canRun) return;
    setBusy(true);
    setError(null);
    try {
      setStarted(await startBulkChange(target, { ...built, view, confirmCount: Number(typed.trim()) }));
    } catch (e2) {
      setError(e2);
      // The selection changed meanwhile: show the new counts and ask again.
      if (e2 instanceof ApiError && e2.code === "selection_changed") {
        setTyped("");
        setReload((n) => n + 1);
      }
    } finally {
      setBusy(false);
    }
  }

  return (
    <>
      <Dialog
        open={open && !undoing}
        onClose={close}
        title="Change the registry on many devices"
        description="One change on every device below. Each device backs up first, makes the change, reads it back and reports. You can undo it on all of them."
        size="lg"
        footer={
          started ? (
            <>
              <Button onClick={() => setUndoing(true)}>Undo on all</Button>
              <Button variant="primary" onClick={close}>
                Close
              </Button>
            </>
          ) : (
            <>
              <Button onClick={close} disabled={busy}>
                Cancel
              </Button>
              <Button type="submit" form="registry-bulk-form" variant="primary" disabled={!canRun} loading={busy}>
                Change {plural(willRun, "device")}
              </Button>
            </>
          )
        }
      >
        {started ? (
          <div className="flex flex-col gap-3">
            <Alert tone="ok" title={`Started on ${plural(started.devices, "device")}`}>
              {started.protected && <p>A protected key is changed.</p>}
              <p>
                A device that is offline gets it when it comes back, for up to an hour.{" "}
                <Link to={`/jobs/${started.jobId}`} className="underline">
                  Follow it on the job’s page
                </Link>
                .
              </p>
            </Alert>
          </div>
        ) : (
          <form id="registry-bulk-form" className="flex flex-col gap-3" onSubmit={(e) => void submit(e)}>
            {targets.length > 1 ? (
              <SelectField
                label="Devices"
                value={String(which)}
                onChange={(e) => {
                  setWhich(Number(e.target.value));
                  setTyped("");
                }}
              >
                {targets.map((t, i) => (
                  <option key={i} value={i}>
                    {targetText(t)}
                  </option>
                ))}
              </SelectField>
            ) : (
              <p className="text-sm">
                <span className="text-muted">Devices </span>
                <strong>{targetText(target)}</strong>
              </p>
            )}
            {reading && <Spinner label="Counting the devices…" />}
            {current?.error != null && <InlineError error={current.error} />}
            {current?.counts?.summary !== undefined && (
              <Alert tone={(current.counts.willRun ?? 0) > 0 ? "info" : "warn"} title={`${plural(current.counts.selected ?? 0, "device")} in ${current.counts.label ?? "the selection"}`}>
                {current.counts.summary}
              </Alert>
            )}
            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
              <SelectField label="What to do" value={op} onChange={(e) => setOp(e.target.value as Op)}>
                {OPS.map((o) => (
                  <option key={o.value} value={o.value}>
                    {o.label}
                  </option>
                ))}
              </SelectField>
              <SelectField label="View" value={view} onChange={(e) => setView(e.target.value as RegistryView)}>
                <option value="64">64-bit</option>
                <option value="32">32-bit</option>
              </SelectField>
            </div>
            {op === "import" && (
              <div className="flex flex-col gap-2">
                <label className="flex flex-col gap-1 text-sm">
                  <span className="font-medium">.reg file</span>
                  <input type="file" accept=".reg,text/plain" onChange={(e) => void pick(e)} aria-label=".reg file" />
                  <span className="text-xs text-muted">Version 5.00, up to 256 KiB, one hive. It is made on every device in order and stops at the first operation that is not made, putting back what it made.</span>
                </label>
                {fileError && <p className="text-sm text-danger">{fileError}</p>}
                {summary && (
                  <Alert tone="info" title={`${file?.name ?? "The file"}: ${plural(summary.operations, "operation")}`}>
                    {summary.keysEnsured} keys made if missing, {summary.keysDeleted} deleted, {summary.valuesSet} values set, {summary.valuesDeleted} deleted.
                    {summary.protected.length > 0 && <span className="block">Protected keys: {summary.protected.join("; ")}. The number typed below confirms them.</span>}
                  </Alert>
                )}
              </div>
            )}
            <div className={op === "import" ? "hidden" : "grid grid-cols-1 gap-3 sm:grid-cols-3"}>
              <SelectField label="Hive" value={hive} onChange={(e) => setHive(e.target.value as RegistryHive)}>
                {(Object.keys(HIVE_NAMES) as RegistryHive[]).map((h) => (
                  <option key={h} value={h}>
                    {HIVE_NAMES[h]}
                  </option>
                ))}
              </SelectField>
              <TextField
                label="Key"
                className="sm:col-span-2"
                value={key}
                onChange={(e) => setKey(e.target.value)}
                placeholder="SOFTWARE\Vendor\App"
                autoComplete="off"
                spellCheck={false}
                hint="Under the hive, with backslashes. Starting with the hive’s name also works."
              />
            </div>
            {(op === "set_value" || op === "delete_value") && <TextField label="Value name" hint="Leave empty for the key’s (Default) value." value={name} onChange={(e) => setName(e.target.value)} autoComplete="off" spellCheck={false} />}
            {op === "set_value" && (
              <>
                <SelectField label="Type" value={String(form.type)} onChange={(e) => setForm({ ...EMPTY_FORM, type: Number(e.target.value) })}>
                  {EDITABLE_TYPES.map((t) => (
                    <option key={t.type} value={t.type}>
                      {t.name}
                    </option>
                  ))}
                </SelectField>
                <ValueInputs form={form} setForm={setForm} disabled={false} />
              </>
            )}
            {"error" in built && key !== "" && <p className="text-xs text-danger">{built.error}</p>}
            <Alert tone="warn" title="Type the number of devices to confirm">
              This changes {plural(willRun, "device")} at once, and asks for your second factor. A protected key is changed too if you name one. A masked value (a password or key) is set on one device at a
              time.
            </Alert>
            <TextField label={`Type ${willRun}, the number of devices, to confirm`} value={typed} onChange={(e) => setTyped(e.target.value)} inputMode="numeric" autoComplete="off" disabled={reading || willRun === 0} />
            <InlineError error={error} />
          </form>
        )}
      </Dialog>
      {started && <UndoAllDialog open={open && undoing} jobId={started.jobId} devices={started.devices} onClose={() => setUndoing(false)} />}
    </>
  );
}
