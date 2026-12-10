import { useMemo, useRef, useState } from "react";
import { Pencil, Undo2 } from "lucide-react";
import { Dialog } from "../../../components/Dialog";
import { useToast } from "../../../components/Toast";
import { Alert, Badge, Button, Card, InlineError, Mono, SelectField, TableWrap, TextField } from "../../../components/ui";
import type { RowMenuItem } from "../../../nav/RowMenu";
import type { SshPanelProps } from "./SshTab";
import { REMOVE, changedSettings, currentValues, settingError, sources, useSshRun } from "./sshApi";
import { newOpId, useRowMenu, whyNot } from "./parts";
import { GUARD_TITLES, READ_ONLY, SETTINGS, type SettingDef, type SshApplied, type SshPreview } from "./sshTypes";

const DROPIN = "10-easyrmm-ssh.conf";

/** sshd's effective settings with the file each comes from. A change is previewed, then applied behind keep-or-revert. */
export function SettingsPanel({ device, status, canChange }: SshPanelProps) {
  const initial = useMemo(() => currentValues(status.settings), [status.settings]);
  const from = useMemo(() => sources(status.settings), [status.settings]);
  const [editing, setEditing] = useState<{ only: string | null; remove?: string } | null>(null);
  const hardened = new Set(status.hardeningKeys.map((k) => k.toLowerCase()));
  const blocked = whyNot({ canChange, needsRevert: true, canRevert: status.canRevert });

  const items = (d: SettingDef): RowMenuItem[] => {
    const managed = hardened.has(d.sshd.toLowerCase());
    return [
      { key: "change", label: "Change…", icon: <Pencil className="size-4" aria-hidden />, disabled: blocked !== null || managed, onSelect: () => setEditing({ only: d.name }) },
      {
        key: "remove",
        label: "Remove EasyRMM's setting",
        icon: <Undo2 className="size-4" aria-hidden />,
        disabled: blocked !== null || managed || !from[d.name]?.includes(DROPIN),
        onSelect: () => setEditing({ only: d.name, remove: d.name }),
      },
    ];
  };
  const menu = useRowMenu<SettingDef>((d) => d.label, items);
  const readOnly = status.settings.filter((x) => READ_ONLY.some((r) => r.toLowerCase() === x.name.toLowerCase()));

  return (
    <div className="flex flex-col gap-5">
      <Card
        title="Settings"
        actions={
          <Button size="sm" variant="primary" icon={<Pencil className="size-4" aria-hidden />} onClick={() => setEditing({ only: null })} disabled={blocked !== null} title={blocked ?? undefined}>
            Change settings
          </Button>
        }
        padded={false}
      >
        <TableWrap className="rounded-none border-0">
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Setting</th>
                <th scope="col">Value</th>
                <th scope="col">Set by</th>
                <th scope="col" className="w-10">
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {SETTINGS.map((d) => (
                <tr key={d.name} {...menu.rowProps(d)}>
                  <td>{d.label}</td>
                  <td className="break-words">{initial[d.name] || <span className="text-muted">sshd's default</span>}</td>
                  <td className="text-xs text-muted">
                    {hardened.has(d.sshd.toLowerCase()) ? <Badge tone="info">Hardening</Badge> : from[d.name] ? <Mono>{from[d.name]}</Mono> : "sshd's default"}
                  </td>
                  <td>{menu.trigger(d, d.label)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      </Card>
      {status.matches.length > 0 && (
        <Card title="Match blocks">
          <p className="mb-2 text-xs text-muted">These apply to the connections that match. They are read here and not changed.</p>
          <ul className="flex flex-col gap-2 text-sm">
            {status.matches.map((m, i) => (
              <li key={`${m.criteria}-${i}`}>
                <Mono>Match {m.criteria}</Mono>
                {m.source && <span className="ml-2 text-xs text-muted">{m.source}</span>}
                <ul className="mt-1 ml-4 list-disc text-xs text-muted">
                  {m.settings.map((x) => (
                    <li key={x.name}>
                      {x.name} {x.value}
                    </li>
                  ))}
                </ul>
              </li>
            ))}
          </ul>
        </Card>
      )}
      {readOnly.length > 0 && (
        <Card title="Read only">
          <p className="mb-2 text-xs text-muted">Ciphers, key exchange, MACs, host key lines, subsystems and empty passwords are shown and never changed here.</p>
          <dl className="grid grid-cols-1 gap-x-6 gap-y-1.5 text-sm sm:grid-cols-[max-content_1fr]">
            {readOnly.map((x, i) => (
              <div key={`${x.name}-${i}`} className="contents">
                <dt className="text-xs font-medium text-muted">{x.name}</dt>
                <dd className="min-w-0 break-words">{x.value}</dd>
              </div>
            ))}
          </dl>
        </Card>
      )}
      {menu.menu}
      {editing && <ChangeDialog key={`${editing.only}-${editing.remove ?? ""}`} deviceId={device.id} deviceName={device.name} status={status} initial={initial} from={from} only={editing.only} remove={editing.remove} onClose={() => setEditing(null)} />}
    </div>
  );
}

type Step = "edit" | "preview";

/** Edit, preview with a real `sshd -t` on a private copy, then apply with the computer's revert armed first. */
function ChangeDialog({ deviceId, deviceName, status, initial, from, only, remove, onClose }: {
  deviceId: string;
  deviceName: string;
  status: SshPanelProps["status"];
  initial: Record<string, string>;
  from: Record<string, string>;
  only: string | null;
  remove?: string;
  onClose: () => void;
}) {
  const toast = useToast();
  const run = useSshRun(deviceId);
  const [form, setForm] = useState<Record<string, string>>(() => (remove ? { ...initial, [remove]: REMOVE } : { ...initial }));
  const [step, setStep] = useState<Step>("edit");
  const [preview, setPreview] = useState<SshPreview | null>(null);
  const [typed, setTyped] = useState("");
  const opId = useRef(newOpId());
  const hardened = new Set(status.hardeningKeys.map((k) => k.toLowerCase()));
  const shown = SETTINGS.filter((d) => (only === null || d.name === only) && !hardened.has(d.sshd.toLowerCase()));
  const changes = changedSettings(initial, form);
  const invalid = shown.some((d) => (form[d.name] ?? "") !== (initial[d.name] ?? "") && settingError(d, form[d.name] ?? "") !== null);
  const set = (name: string, v: string) => setForm((f) => ({ ...f, [name]: v }));

  const doPreview = () => {
    opId.current = newOpId();
    run.mutate(
      { action: "config_preview", params: { opId: opId.current, ...changes } },
      {
        onSuccess: (data) => {
          setPreview(data as SshPreview);
          setStep("preview");
        },
      },
    );
  };
  const doApply = () =>
    run.mutate(
      { action: "config_apply", params: { opId: opId.current, computer: deviceName, ...changes }, confirm: deviceName },
      {
        onSuccess: (data) => {
          toast.success((data as SshApplied | null)?.summary ?? "The change is armed. Test your sign-in, then keep it.");
          onClose();
        },
      },
    );
  const refused = preview?.guards.filter((g) => !g.ok) ?? [];
  const noChange = Object.keys(changes).length === 0;

  return (
    <Dialog
      open
      onClose={onClose}
      size="lg"
      title={step === "edit" ? (only ? "Change a setting" : "Change sshd settings") : "Check the change"}
      description={step === "edit" ? "Nothing changes until you have seen the preview. The computer puts the change back by itself unless you keep it." : undefined}
    >
      {step === "edit" ? (
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (!noChange && !invalid) doPreview();
          }}
          className="flex flex-col gap-3"
        >
          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            {shown.map((d) => (
              <SettingField key={d.name} def={d} value={form[d.name] ?? ""} original={initial[d.name] ?? ""} source={from[d.name] ?? ""} onChange={(v) => set(d.name, v)} />
            ))}
          </div>
          <InlineError error={run.error} />
          <div className="flex justify-end gap-2">
            <Button onClick={onClose}>Cancel</Button>
            <Button type="submit" variant="primary" loading={run.isPending} disabled={noChange || invalid}>
              Preview
            </Button>
          </div>
        </form>
      ) : (
        preview && (
          <div className="flex flex-col gap-3">
            {refused.map((g) => (
              <Alert key={g.code} tone="danger" title={GUARD_TITLES[g.code] ?? g.code}>
                {g.message}
              </Alert>
            ))}
            {preview.guards.filter((g) => g.ok && g.message).map((g) => (
              <Alert key={g.code} tone="info" title={GUARD_TITLES[g.code] ?? g.code}>
                {g.message}
              </Alert>
            ))}
            {preview.installsPackage && <Alert tone="info">Applying installs {preview.installsPackage} first, to label port {preview.selinuxPort} for SELinux.</Alert>}
            {(preview.warnings ?? []).map((w) => (
              <Alert key={w} tone="warn">
                {w}
              </Alert>
            ))}
            <div>
              <p className="mb-1 text-xs font-medium text-muted">What changes in sshd's own configuration</p>
              <pre aria-label="Difference" className="max-h-64 overflow-auto rounded border border-line bg-raised p-2 font-mono text-xs whitespace-pre-wrap">
                {preview.diff || "No difference."}
              </pre>
            </div>
            <ChangedSettings before={preview.before} after={preview.after} />
            {preview.allowed ? (
              <TextField label={<>Type <strong className="font-mono text-fg">{deviceName}</strong> to confirm</>} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
            ) : (
              <Alert tone="warn">This change is not allowed. Go back and change it.</Alert>
            )}
            <InlineError error={run.error} />
            <div className="flex justify-end gap-2">
              <Button
                onClick={() => {
                  setStep("edit");
                  run.reset();
                }}
              >
                Back
              </Button>
              <Button variant="danger" onClick={doApply} loading={run.isPending} disabled={!preview.allowed || typed.trim() !== deviceName}>
                Apply and arm the revert
              </Button>
            </div>
          </div>
        )
      )}
    </Dialog>
  );
}

function ChangedSettings({ before, after }: { before: { name: string; value: string }[]; after: { name: string; value: string }[] }) {
  const was = new Map(before.map((x) => [x.name.toLowerCase(), x.value]));
  const rows = after.filter((x) => was.get(x.name.toLowerCase()) !== x.value);
  if (rows.length === 0) return null;
  return (
    <div>
      <p className="mb-1 text-xs font-medium text-muted">Effective after the change</p>
      <TableWrap>
        <table className="table-base">
          <thead>
            <tr>
              <th scope="col">Setting</th>
              <th scope="col">Before</th>
              <th scope="col">After</th>
            </tr>
          </thead>
          <tbody>
            {rows.map((x) => (
              <tr key={x.name}>
                <td>{x.name}</td>
                <td className="text-muted">{was.get(x.name.toLowerCase()) ?? "—"}</td>
                <td>{x.value}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </TableWrap>
    </div>
  );
}

/** One setting's control: a drop-down for a choice, a box for a number or a list; "Remove EasyRMM's setting" for sshd's default. */
function SettingField({ def, value, original, source, onChange }: { def: SettingDef; value: string; original: string; source: string; onChange: (v: string) => void }) {
  const hint = [def.help, source ? `Now set by ${source}.` : "Now sshd's default."].filter(Boolean).join(" ");
  if (def.kind === "enum") {
    const options = [...new Set([original, ...(def.options ?? [])].filter(Boolean))];
    return (
      <SelectField label={def.label} hint={hint} value={value} onChange={(e) => onChange(e.target.value)}>
        {original === "" && <option value="">Not set (sshd's default)</option>}
        {options.map((o) => (
          <option key={o} value={o}>
            {o}
          </option>
        ))}
        <option value={REMOVE}>Remove EasyRMM's setting</option>
      </SelectField>
    );
  }
  const err = value === original ? null : settingError(def, value);
  return (
    <TextField
      label={def.label}
      hint={hint}
      error={err ?? undefined}
      value={value === REMOVE ? "" : value}
      placeholder={value === REMOVE ? "EasyRMM's setting is removed" : undefined}
      inputMode={def.kind === "int" ? "numeric" : undefined}
      onChange={(e) => onChange(e.target.value)}
    />
  );
}
