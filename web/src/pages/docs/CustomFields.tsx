// Custom fields (ADR-0066, slice 6): the values a record holds, edited in place, and the definitions an organization
// manages. Shared definitions apply in every organization and are changed by those who manage platform settings.

import { useEffect, useState, type FormEvent } from "react";
import { Pencil, Plus, Trash2 } from "lucide-react";
import { api, fieldError, request } from "../../api/client";
import { useApiMutation, useApi } from "../../api/hooks";
import type { FieldDef, FieldDefInput, FieldSubject, FieldType, FieldValue } from "../../api/customFieldTypes";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Badge, Button, Card, EmptyState, ErrorState, IconButton, InlineError, SelectField, Spinner, TableWrap, TextareaField, TextField } from "../../components/ui";
import { formatDate } from "../../lib/format";

const TYPE_LABELS: Record<FieldType, string> = { text: "Text", number: "Number", date: "Date", boolean: "Yes or no", choice: "Choice from a list", url: "Web address" };
const SUBJECT_LABELS: Record<FieldSubject, string> = { organization: "Organization", site: "Sites", contact: "Contacts", asset: "Assets" };

/** Where each kind of record lives in the API; its PATCH takes `customFields`. */
const SUBJECT_PATHS: Record<FieldSubject, string> = { organization: "/organizations", site: "/sites", contact: "/contacts", asset: "/assets" };

/** A stored value as people read it. */
export function showFieldValue(f: { type: FieldType }, value: string | null): string {
  if (value === null) return "—";
  if (f.type === "boolean") return value === "true" ? "Yes" : "No";
  if (f.type === "date") return formatDate(value);
  return value;
}

function FieldInput({ f, value, onChange, error }: { f: FieldValue; value: string; onChange: (v: string) => void; error: string | null }) {
  const label = (
    <>
      {f.label}
      {f.required ? " *" : ""}
    </>
  );
  if (f.type === "choice")
    return (
      <SelectField label={label} value={value} onChange={(e) => onChange(e.target.value)} error={error}>
        {!f.required && <option value="">Not set</option>}
        {f.required && value === "" && <option value="">Choose…</option>}
        {f.choices.map((c) => (
          <option key={c} value={c}>
            {c}
          </option>
        ))}
        {value && !f.choices.includes(value) && <option value={value}>{value} (no longer offered)</option>}
      </SelectField>
    );
  if (f.type === "boolean")
    return (
      <SelectField label={label} value={value} onChange={(e) => onChange(e.target.value)} error={error}>
        <option value="">Not set</option>
        <option value="true">Yes</option>
        <option value="false">No</option>
      </SelectField>
    );
  return <TextField label={label} type={f.type === "date" ? "date" : f.type === "url" ? "url" : "text"} inputMode={f.type === "number" ? "decimal" : undefined} value={value} onChange={(e) => onChange(e.target.value)} error={error} maxLength={500} />;
}

/**
 * The custom fields that apply to a record, with the values it holds. Shows nothing when none apply, so a record
 * of an organization that uses none looks as it always did.
 */
export function CustomFieldsEditor({ subject, id, canManage, bare = false, className }: { subject: FieldSubject; id: string; canManage: boolean; bare?: boolean; className?: string }) {
  const toast = useToast();
  const key = { subject: `${subject}:${id}` };
  const list = useApi<{ items: FieldValue[] }>("/custom-field-values", key);
  const [draft, setDraft] = useState<Record<string, string>>({});
  const items = list.data?.items ?? [];
  useEffect(() => {
    setDraft(Object.fromEntries(items.map((f) => [f.key, f.value ?? ""])));
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [list.data]);
  const save = useApiMutation(
    () => {
      const values: Record<string, string | null> = {};
      for (const f of items) if ((draft[f.key] ?? "") !== (f.value ?? "")) values[f.key] = draft[f.key] ? draft[f.key]! : null;
      // Values are set through the record's own PATCH (ADR-0066, slice 6).
      return request<unknown>("PATCH", `${SUBJECT_PATHS[subject]}/${id}`, { body: { customFields: values } });
    },
    { invalidate: ["/custom-field-values", `${SUBJECT_PATHS[subject]}/${id}`, "/audit"], onSuccess: () => toast.success("Custom fields saved.") },
  );
  if (list.isPending || list.isError || items.length === 0) return null;
  const changed = items.some((f) => (draft[f.key] ?? "") !== (f.value ?? ""));
  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate();
  };
  const body = canManage ? (
    <form onSubmit={submit} className="grid grid-cols-1 gap-3 md:grid-cols-2">
      {items.map((f) => (
        <FieldInput key={f.id} f={f} value={draft[f.key] ?? ""} onChange={(v) => setDraft((d) => ({ ...d, [f.key]: v }))} error={fieldError(save.error, f.key)} />
      ))}
      <div className="md:col-span-2">
        <InlineError error={save.error} fields={items.map((f) => f.key)} />
        <Button type="submit" variant="primary" size="sm" loading={save.isPending} disabled={!changed}>
          Save custom fields
        </Button>
      </div>
    </form>
  ) : (
    <dl className="grid grid-cols-1 gap-x-8 gap-y-3 md:grid-cols-2">
      {items.map((f) => (
        <div key={f.id}>
          <dt className="text-xs font-medium uppercase tracking-wide text-muted">{f.label}</dt>
          <dd className="break-words">{showFieldValue(f, f.value)}</dd>
        </div>
      ))}
    </dl>
  );
  if (bare)
    return (
      <section aria-label="Custom fields" className={className}>
        <h3 className="mb-2 text-sm font-medium">Custom fields</h3>
        {body}
      </section>
    );
  return (
    <Card title="Custom fields" className={className}>
      {body}
    </Card>
  );
}

// --- Definitions ----------------------------------------------------------------------------------------------

const KINDS = ["workstation", "laptop", "server", "virtual_machine", "virtualization_host", "firewall", "router", "switch", "wireless_access_point", "network_device", "printer", "ups", "storage", "mobile_device", "internet_connection", "licence", "other"];

function keyFromLabel(label: string): string {
  const k = label.toLowerCase().replace(/[^a-z0-9]+/g, "_").replace(/^_+|_+$/g, "");
  return /^[a-z]/.test(k) ? k.slice(0, 50) : k ? `f_${k}`.slice(0, 50) : "";
}

function DefinitionDialog({ organizationId, def, shared, onClose }: { organizationId: string; def: FieldDef | null | undefined; shared: boolean; onClose: () => void }) {
  const toast = useToast();
  const [subject, setSubject] = useState<FieldSubject>(def?.subject ?? "asset");
  const [label, setLabel] = useState(def?.label ?? "");
  const [key, setKey] = useState(def?.key ?? "");
  const [keyTouched, setKeyTouched] = useState(false);
  const [type, setType] = useState<FieldType>(def?.type ?? "text");
  const [choices, setChoices] = useState((def?.choices ?? []).join("\n"));
  const [kinds, setKinds] = useState<string[]>(def?.assetKinds ?? []);
  const [required, setRequired] = useState(def?.required ?? false);
  const [position, setPosition] = useState(String(def?.position ?? 0));
  const save = useApiMutation(
    () => {
      const body: FieldDefInput = { subject, label, key, type, choices: type === "choice" ? choices.split("\n") : [], assetKinds: subject === "asset" ? kinds : [], required, position: Number(position) || 0 };
      if (def) return api.put(`/custom-fields/${def.id}`, body);
      return shared ? api.post("/custom-fields", body) : api.post(`/organizations/${organizationId}/custom-fields`, body);
    },
    { invalidate: ["/custom-fields", `/organizations/${organizationId}/custom-fields`, "/custom-field-values", "/audit"], onSuccess: () => { toast.success("Custom field saved."); onClose(); } },
  );
  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate();
  };
  const err = (f: string) => fieldError(save.error, f);
  return (
    <Dialog open onClose={onClose} size="lg" title={def ? "Edit custom field" : shared ? "Add a shared custom field" : "Add a custom field"} footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" type="submit" form="field-form" loading={save.isPending}>Save</Button></>}>
      <form id="field-form" onSubmit={submit} className="grid grid-cols-1 gap-3 md:grid-cols-2">
        <SelectField label="Kept on" value={subject} onChange={(e) => setSubject(e.target.value as FieldSubject)} disabled={!!def} error={err("subject")}>
          {(Object.keys(SUBJECT_LABELS) as FieldSubject[]).map((s) => <option key={s} value={s}>{SUBJECT_LABELS[s]}</option>)}
        </SelectField>
        <SelectField label="Type" value={type} onChange={(e) => setType(e.target.value as FieldType)} disabled={!!def} error={err("type")}>
          {(Object.keys(TYPE_LABELS) as FieldType[]).map((t) => <option key={t} value={t}>{TYPE_LABELS[t]}</option>)}
        </SelectField>
        <TextField label="Label" required value={label} onChange={(e) => { setLabel(e.target.value); if (!def && !keyTouched) setKey(keyFromLabel(e.target.value)); }} error={err("label")} />
        <TextField label="Key" required value={key} disabled={!!def} onChange={(e) => { setKey(e.target.value); setKeyTouched(true); }} hint="Used in CSV files. Lower-case letters, digits and underscores." error={err("key")} />
        {type === "choice" && <TextareaField className="md:col-span-2" label="Choices" rows={4} value={choices} onChange={(e) => setChoices(e.target.value)} hint="One to a line." error={err("choices")} />}
        {subject === "asset" && (
          <fieldset className="md:col-span-2">
            <legend className="mb-1 text-sm font-medium">Only for these kinds of asset</legend>
            <p className="mb-1 text-xs text-muted">Leave all unticked for every kind.</p>
            <div className="flex flex-wrap gap-x-4 gap-y-1">
              {KINDS.map((k) => (
                <label key={k} className="flex items-center gap-1.5 text-sm">
                  <input type="checkbox" className="size-4 accent-accent" checked={kinds.includes(k)} onChange={(e) => setKinds((cur) => (e.target.checked ? [...cur, k] : cur.filter((x) => x !== k)))} />
                  {k.replace(/_/g, " ")}
                </label>
              ))}
            </div>
            {err("assetKinds") && <p className="text-xs text-danger">{err("assetKinds")}</p>}
          </fieldset>
        )}
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" className="size-4 accent-accent" checked={required} onChange={(e) => setRequired(e.target.checked)} />
          Required: it cannot be cleared once set
        </label>
        <TextField label="Position" inputMode="numeric" value={position} onChange={(e) => setPosition(e.target.value)} hint="Lower numbers come first." error={err("position")} />
        <div className="md:col-span-2"><InlineError error={save.error} fields={["subject", "type", "label", "key", "choices", "assetKinds", "position"]} /></div>
      </form>
    </Dialog>
  );
}

function DefinitionTable({ title, organizationId, shared, canAdd }: { title: string; organizationId: string; shared: boolean; canAdd: boolean }) {
  const toast = useToast();
  const path = shared ? "/custom-fields" : `/organizations/${organizationId}/custom-fields`;
  const list = useApi<{ items: FieldDef[] }>(path);
  const [form, setForm] = useState<FieldDef | null | undefined>(undefined);
  const [deleting, setDeleting] = useState<FieldDef | null>(null);
  const remove = useApiMutation((d: FieldDef) => api.del(`/custom-fields/${d.id}`), {
    invalidate: ["/custom-fields", `/organizations/${organizationId}/custom-fields`, "/custom-field-values", "/audit"],
    onSuccess: () => { toast.success("Custom field deleted."); setDeleting(null); },
  });
  // The organization's list holds the shared ones too; its own are shown here.
  const items = (list.data?.items ?? []).filter((d) => d.shared === shared);
  return (
    <Card title={title} actions={canAdd && <Button size="sm" variant="primary" icon={<Plus className="size-3.5" aria-hidden />} onClick={() => setForm(null)}>Add a field</Button>}>
      {list.isPending ? <Spinner /> : list.isError ? <ErrorState error={list.error} onRetry={() => void list.refetch()} compact /> : items.length === 0 ? (
        <EmptyState compact title="No custom fields">{shared ? "A shared field appears for every organization." : "Add fields for what you keep about this customer that the record has no place for."}</EmptyState>
      ) : (
        <TableWrap>
          <table className="w-full text-sm" aria-label={title}>
            <thead><tr>{["Label", "Key", "Kept on", "Type", ""].map((h, i) => <th key={i} className="px-3 py-2 text-left text-xs font-medium uppercase tracking-wide text-muted">{h || <span className="sr-only">Actions</span>}</th>)}</tr></thead>
            <tbody className="divide-y divide-line">
              {items.map((d) => (
                <tr key={d.id}>
                  <td className="px-3 py-2">{d.label} {d.required && <Badge tone="warn">Required</Badge>}</td>
                  <td className="px-3 py-2 font-mono">{d.key}</td>
                  <td className="px-3 py-2">{SUBJECT_LABELS[d.subject]}{d.assetKinds.length > 0 && <span className="block text-xs text-muted">{d.assetKinds.map((k) => k.replace(/_/g, " ")).join(", ")}</span>}</td>
                  <td className="px-3 py-2">{TYPE_LABELS[d.type]}{d.type === "choice" && <span className="block text-xs text-muted">{d.choices.join(", ")}</span>}</td>
                  <td className="px-3 py-2">
                    {d.canManage && (
                      <span className="flex justify-end gap-1">
                        <IconButton label={`Edit ${d.label}`} onClick={() => setForm(d)}><Pencil className="size-4" aria-hidden /></IconButton>
                        <IconButton label={`Delete ${d.label}`} onClick={() => setDeleting(d)}><Trash2 className="size-4" aria-hidden /></IconButton>
                      </span>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {form !== undefined && <DefinitionDialog organizationId={organizationId} def={form} shared={shared} onClose={() => setForm(undefined)} />}
      <ConfirmDialog open={deleting !== null} onClose={() => { setDeleting(null); remove.reset(); }} onConfirm={() => deleting && remove.mutate(deleting)} title="Delete custom field" confirmLabel="Delete field" tone="danger" loading={remove.isPending} error={remove.error}>
        <p>Delete {deleting?.label} and every value kept in it{deleting?.shared ? ", in every organization" : ""}? This cannot be undone.</p>
      </ConfirmDialog>
    </Card>
  );
}

/** The organization's custom field definitions, and the shared ones that apply to it. */
export function CustomFieldDefinitions({ organizationId, canManage, canManageShared }: { organizationId: string; canManage: boolean; canManageShared: boolean }) {
  return (
    <div className="flex flex-col gap-4">
      <DefinitionTable title="This organization's custom fields" organizationId={organizationId} shared={false} canAdd={canManage} />
      <DefinitionTable title="Shared custom fields" organizationId={organizationId} shared canAdd={canManageShared} />
    </div>
  );
}
