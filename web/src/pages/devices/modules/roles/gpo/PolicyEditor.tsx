import { useState } from "react";
import { api } from "../../../../../api/client";
import { useApi } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Badge, Button, InlineError, SelectField, Skeleton, TextField, TextareaField } from "../../../../../components/ui";
import { GpoChangeDialog } from "./GpoChange";
import {
  elementError, initialValues, scopeFor, STATE_LABEL, wireValues,
  type Element, type Plan, type PolicyDetail, type PolicyState, type Scope,
} from "./admx";
import type { Gpo } from "./types";

const expect = (g: Gpo) => ({ expectComputerVersion: g.computer.directory, expectUserVersion: g.user.directory });
const lines = (v: unknown): string => (Array.isArray(v) ? (v as string[]).join("\n") : "");
const fromLines = (s: string): string[] => s.split(/\r?\n/).filter((l) => l !== "");

function ElementField({ e, value, onChange }: { e: Element; value: unknown; onChange: (v: unknown) => void }) {
  const label = e.label || e.id;
  const err = elementError(e, value);
  switch (e.type) {
    case "boolean":
      return (
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" checked={value === true} onChange={(ev) => onChange(ev.target.checked)} /> {label}
        </label>
      );
    case "enum":
      return (
        <SelectField label={label} value={String(value ?? 0)} onChange={(ev) => onChange(Number(ev.target.value))}>
          {(Array.isArray(e.items) ? e.items : []).map((it, i) => (
            <option key={`${i}-${it.display}`} value={i}>{it.display || `Choice ${i + 1}`}</option>
          ))}
        </SelectField>
      );
    case "list":
      return (
        <TextareaField
          label={label}
          rows={4}
          value={lines(value)}
          onChange={(ev) => onChange(fromLines(ev.target.value))}
          hint={e.explicitValue ? "One item per line, written name=value." : "One item per line."}
          error={err || undefined}
        />
      );
    case "multiText":
      return <TextareaField label={label} rows={3} value={lines(value)} onChange={(ev) => onChange(fromLines(ev.target.value))} hint="One line of text per line." error={err || undefined} />;
    case "decimal":
    case "longDecimal":
      return (
        <TextField
          label={label}
          inputMode="numeric"
          value={String(value ?? "")}
          onChange={(ev) => onChange(ev.target.value)}
          hint={e.min !== undefined && e.max !== undefined ? `From ${e.min} to ${e.max}.` : undefined}
          error={err || undefined}
        />
      );
    default:
      return <TextField label={label} value={String(value ?? "")} onChange={(ev) => onChange(ev.target.value)} error={err || undefined} />;
  }
}

/**
 * One administrative-template setting, as the Group Policy Management Editor shows it: what it does, Not configured, Enabled with
 * its options or Disabled. Saving asks the server for the registry operations the choice means (from the template's own rules),
 * shows them, and sends them as one change that keeps a backup of the GPO, needs a reason and a second factor, and goes to a
 * second person where the GPO reaches many computers.
 */
export function PolicyEditor({ device, gpo, policyId, defaultScope, canEdit, onClose, local = false }: {
  device: Device;
  gpo: Gpo;
  policyId: string;
  defaultScope: Scope;
  canEdit: boolean;
  onClose: () => void;
  /** The computer's own policy: changed through its local policy object, with no GPO versions or default-policy confirmation. */
  local?: boolean;
}) {
  const detail = useApi<PolicyDetail>(`/devices/${device.id}/gpo/admx/policy`, { id: policyId, gpoId: gpo.id });
  const d = detail.data ?? null;
  const [scopeChoice, setScopeChoice] = useState<Scope>(defaultScope);
  const [state, setState] = useState<PolicyState | null>(null);
  const [values, setValues] = useState<Record<string, unknown> | null>(null);
  const [plan, setPlan] = useState<Plan | null>(null);
  const [planning, setPlanning] = useState(false);
  const [planError, setPlanError] = useState<unknown>(null);
  if (!d) {
    return (
      <Dialog open onClose={onClose} title="Setting" size="lg">
        <InlineError error={detail.error} />
        {!detail.error && <Skeleton className="h-40 w-full" />}
      </Dialog>
    );
  }
  const p = d.policy;
  const scope = scopeFor(p, scopeChoice);
  const have = scope === "computer" ? d.computer : d.user;
  const cur = state ?? have?.state ?? "notConfigured";
  const vals = values ?? initialValues(p, have?.values);
  const errors = cur === "enabled" ? (p.elements ?? []).map((e) => elementError(e, vals[e.id])).filter(Boolean) : [];
  const unchanged = state === null && values === null;

  async function review() {
    setPlanning(true);
    setPlanError(null);
    try {
      setPlan(await api.post<Plan>(`/devices/${device.id}/gpo/admx/plan`, { policyId, scope, choice: { state: cur, values: cur === "enabled" ? wireValues(p, vals) : undefined } }));
    } catch (err) {
      setPlanError(err);
    } finally {
      setPlanning(false);
    }
  }

  if (plan) {
    return (
      <GpoChangeDialog
        device={device}
        title={`${STATE_LABEL[cur]}: ${p.display || p.id}`}
        description={gpo.name}
        label="Save"
        onClose={() => setPlan(null)}
        op={local
          ? { action: "local_policy_apply", params: { scope, ops: plan.opsText, setting: plan.setting }, subject: `${device.name}: ${p.display || p.id}` }
          : { action: "policy_apply", params: { id: gpo.id, scope, ops: plan.opsText, setting: plan.setting, ...expect(gpo) }, subject: `${gpo.name}: ${p.display || p.id}` }}
        defaultName={gpo.default ? gpo.name : undefined}
      >
        <p className="text-sm">{local ? "These registry changes are made in this computer's local policy, through Microsoft's local policy object:" : "These registry changes are made in the GPO, by Microsoft's Group Policy commands:"}</p>
        <ul className="max-h-48 overflow-auto rounded border border-line p-2 text-xs">
          {plan.ops.map((o, i) => (
            <li key={i} className="break-all">
              <strong>{OP_TEXT[o.op] ?? o.op}</strong> {o.key}
              {o.valueName ? `\\${o.valueName}` : ""}
              {o.op === "set" ? ` = ${o.value ?? ""} (${o.type})` : ""}
            </li>
          ))}
        </ul>
      </GpoChangeDialog>
    );
  }

  return (
    <Dialog
      open
      onClose={onClose}
      title={p.display || p.id}
      description={d.path || undefined}
      size="lg"
      footer={
        <>
          <Button onClick={onClose}>Close</Button>
          {canEdit && (
            <Button variant="primary" loading={planning} disabled={unchanged || errors.length > 0} onClick={() => void review()}>
              Review and save…
            </Button>
          )}
        </>
      }
    >
      <div className="flex flex-col gap-3">
        <div className="flex flex-wrap items-center gap-2 text-xs text-muted">
          <Badge>{p.class === "Machine" ? "Computer setting" : p.class === "User" ? "User setting" : "Computer or user setting"}</Badge>
          {have && <Badge tone={have.state === "notConfigured" ? "neutral" : "info"}>Now: {STATE_LABEL[have.state]}</Badge>}
          {!have && <span>This GPO&apos;s registry policy has not been read, so the current state is not shown.</span>}
          {p.supportedOn && <span>Supported on: {p.supportedOn}</span>}
        </div>
        {p.class === "Both" && (
          <SelectField label="Configuration" value={scopeChoice} onChange={(e) => { setScopeChoice(e.target.value as Scope); setState(null); setValues(null); }}>
            <option value="computer">Computer</option>
            <option value="user">User</option>
          </SelectField>
        )}
        <fieldset className="flex flex-wrap gap-4" disabled={!canEdit}>
          <legend className="sr-only">State</legend>
          {(["notConfigured", "enabled", "disabled"] as PolicyState[]).map((s) => (
            <label key={s} className="flex items-center gap-1.5 text-sm">
              <input type="radio" name="state" checked={cur === s} onChange={() => setState(s)} /> {STATE_LABEL[s]}
            </label>
          ))}
        </fieldset>
        {cur === "enabled" && (p.elements ?? []).length > 0 && (
          <div className="flex flex-col gap-3 rounded border border-line p-3">
            {(p.elements ?? []).map((e) => (
              <ElementField key={e.id} e={e} value={vals[e.id]} onChange={(v) => setValues({ ...vals, [e.id]: v })} />
            ))}
          </div>
        )}
        {cur === "notConfigured" && have && have.state !== "notConfigured" && (
          <Alert tone="info">Not configured removes this setting&apos;s registry values from the GPO. Computers stop receiving it.</Alert>
        )}
        <InlineError error={planError} />
        {typeof p.explain === "string" && p.explain !== "" && (
          <div>
            <h4 className="mb-1 text-xs font-semibold uppercase text-muted">Explanation</h4>
            <div className="max-h-56 overflow-auto whitespace-pre-wrap rounded border border-line bg-surface-2 p-2 text-sm">{p.explain.replace(/\n[ \t]+/g, "\n")}</div>
          </div>
        )}
        <p className="break-all text-xs text-muted">
          Registry: {scope === "computer" ? "HKLM" : "HKCU"}\{p.key}
          {p.valueName ? `\\${p.valueName}` : ""}
        </p>
      </div>
    </Dialog>
  );
}

const OP_TEXT: Record<string, string> = { set: "Set", disable: "Delete on clients:", remove: "Remove", removeKey: "Remove the key" };
