import { useId, useMemo } from "react";
import { Trash2 } from "lucide-react";
import { useList, useSites } from "../../api/hooks";
import type { DeviceGroup, Script } from "../../api/types";
import { Alert, Button, Field, Select, TextareaField, TextField } from "../../components/ui";
import { ScriptPicker } from "../scripts/ScriptPicker";
import {
  ACTION_KINDS,
  CONDITION_KINDS,
  DEVICE_TRIGGER_HINTS,
  NODE_LABEL,
  PLATFORMS,
  TRIGGER_KINDS,
  describe,
  type WorkflowEdge,
  type WorkflowNode,
} from "./model";

const ALERT_KINDS = ["offline", "cpu", "memory", "disk", "disk_health", "battery", "hardware_errors", "raid_degraded", "server_hardware", "warranty", "os_support", "battery_falling", "disk_wear_rising", "disk_errors_rising", "remote_down", "agent_silent", "repair_failed"];

const str = (v: unknown) => (typeof v === "string" ? v : "");

/** The side panel for one node: its settings, where it leads, and removing it. */
export function NodePanel({ node, organizationId, nodes, edges, onConfig, onDelete, onRemoveEdge, readOnly }: {
  node: WorkflowNode;
  organizationId: string;
  nodes: WorkflowNode[];
  edges: WorkflowEdge[];
  onConfig: (config: Record<string, unknown>) => void;
  onDelete: () => void;
  onRemoveEdge: (edge: WorkflowEdge) => void;
  readOnly: boolean;
}) {
  const c = node.config;
  const set = (patch: Record<string, unknown>) => onConfig({ ...c, ...patch });
  const leads = edges.filter((e) => e.source === node.id);
  return (
    <div className="flex flex-col gap-3" aria-label={`${NODE_LABEL[node.type]} settings`} role="group">
      <div>
        <h3 className="text-sm font-semibold text-fg">{NODE_LABEL[node.type]}</h3>
        <p className="text-xs text-muted">{describe(node)}</p>
      </div>
      <fieldset disabled={readOnly} className="flex flex-col gap-3">
        {node.type === "trigger" && <TriggerFields c={c} set={set} onConfig={onConfig} />}
        {node.type === "condition" && <ConditionFields c={c} set={set} onConfig={onConfig} organizationId={organizationId} />}
        {node.type === "action" && <ActionFields c={c} set={set} onConfig={onConfig} organizationId={organizationId} />}
        {node.type === "delay" && (
          <TextField
            label="Wait (minutes)"
            type="number"
            min={1}
            max={60}
            value={typeof c.minutes === "number" ? c.minutes : ""}
            hint="1 to 60. All the delays of one workflow together may not pass 120."
            onChange={(e) => set({ minutes: e.target.value === "" ? 0 : Number(e.target.value) })}
          />
        )}
      </fieldset>
      {leads.length > 0 && (
        <div>
          <h4 className="mb-1 text-xs font-medium text-muted">Leads to</h4>
          <ul className="flex flex-col gap-1">
            {leads.map((e) => {
              const target = nodes.find((n) => n.id === e.target);
              return (
                <li key={`${e.target}:${e.label ?? ""}`} className="flex items-center justify-between gap-2 text-sm">
                  <span className="min-w-0 truncate">
                    {e.label ? `${e.label}: ` : ""}
                    {target ? `${NODE_LABEL[target.type]} ${target.id}` : e.target}
                  </span>
                  {!readOnly && (
                    <Button size="sm" variant="ghost" onClick={() => onRemoveEdge(e)} aria-label={`Remove the connection to ${e.target}`}>
                      Remove
                    </Button>
                  )}
                </li>
              );
            })}
          </ul>
        </div>
      )}
      {!readOnly && (
        <Button variant="danger-ghost" icon={<Trash2 className="size-4" aria-hidden />} onClick={onDelete}>
          Delete this node
        </Button>
      )}
    </div>
  );
}

type Fields = { c: Record<string, unknown>; set: (p: Record<string, unknown>) => void; onConfig: (c: Record<string, unknown>) => void };

function KindSelect({ label, kinds, value, onChange }: { label: string; kinds: [string, string][]; value: unknown; onChange: (kind: string) => void }) {
  const id = useId();
  return (
    <Field label={label} htmlFor={id}>
      <Select id={id} value={str(value)} onChange={(e) => onChange(e.target.value)}>
        <option value="" disabled>
          Choose…
        </option>
        {kinds.map(([k, l]) => (
          <option key={k} value={k}>
            {l}
          </option>
        ))}
      </Select>
    </Field>
  );
}

function TriggerFields({ c, set, onConfig }: Fields) {
  const kind = str(c.kind);
  const id = useId();
  return (
    <>
      <KindSelect label="Starts when" kinds={TRIGGER_KINDS} value={kind} onChange={(k) => onConfig({ kind: k })} />
      {kind === "alert" && (
        <Field label="Only for this alert kind" htmlFor={id}>
          <Select id={id} value={str(c.alertKind)} onChange={(e) => set({ alertKind: e.target.value })}>
            <option value="">Any alert</option>
            {ALERT_KINDS.map((k) => (
              <option key={k} value={k}>
                {k}
              </option>
            ))}
          </Select>
        </Field>
      )}
      {kind === "schedule" && (
        <TextField
          label="Schedule (cron, UTC)"
          value={str(c.cron)}
          placeholder="30 2 * * *"
          hint="Minute, hour, day of month, month, day of week. */15 * * * * runs every 15 minutes. The run has no device, so its actions cannot act on one."
          onChange={(e) => set({ cron: e.target.value })}
        />
      )}
      {kind === "manual" && <p className="text-xs text-muted">Started with Run now, optionally against one device.</p>}
      {DEVICE_TRIGGER_HINTS[kind] && <p className="text-xs text-muted">{DEVICE_TRIGGER_HINTS[kind]}</p>}
    </>
  );
}

function ConditionFields({ c, set, onConfig, organizationId }: Fields & { organizationId: string }) {
  const kind = str(c.kind);
  const id = useId();
  return (
    <>
      <KindSelect label="Check that" kinds={CONDITION_KINDS} value={kind} onChange={(k) => onConfig(k === "platform" ? { kind: k, value: "windows" } : { kind: k })} />
      {kind === "platform" && (
        <Field label="Platform" htmlFor={id}>
          <Select id={id} value={str(c.value)} onChange={(e) => set({ value: e.target.value })}>
            {PLATFORMS.map((p) => (
              <option key={p} value={p}>
                {p}
              </option>
            ))}
          </Select>
        </Field>
      )}
      {kind === "group" && <GroupPicker organizationId={organizationId} c={c} onPick={(groupId, siteId) => set({ value: groupId, siteId })} valueKey="value" />}
      {kind === "tag" && <TextField label="Tag" maxLength={64} value={str(c.value)} onChange={(e) => set({ value: e.target.value })} />}
      {kind === "alert_kind" && (
        <Field label="Alert kind" htmlFor={id}>
          <Select id={id} value={str(c.value)} onChange={(e) => set({ value: e.target.value })}>
            <option value="">Choose…</option>
            {ALERT_KINDS.map((k) => (
              <option key={k} value={k}>
                {k}
              </option>
            ))}
          </Select>
        </Field>
      )}
      {kind === "expression" && (
        <TextField
          label="Expression"
          value={str(c.expression)}
          placeholder={'platform == "windows" && tag != vip'}
          hint="Terms joined with &&, each field == value or field != value. Fields: platform, groupId, tag, alertKind, severity."
          onChange={(e) => set({ expression: e.target.value })}
        />
      )}
      <p className="text-xs text-muted">Connect the true and false outputs to what happens next.</p>
    </>
  );
}

function ActionFields({ c, set, onConfig, organizationId }: Fields & { organizationId: string }) {
  const kind = str(c.kind);
  // The scripts a workflow of this organization can run: the shared ones (the built-in library among them) and the
  // organization's own, with its sites'. The job is made for the device that started the workflow, and the server
  // refuses a script that does not cover that device or is for another platform.
  const library = useList<Script>(kind === "run_script" ? "/scripts" : null, undefined, { staleTime: 30_000 });
  const scripts = useMemo(() => library.items.filter((s) => s.level === "shared" || s.organizationId === organizationId), [library.items, organizationId]);
  const id = useId();
  const args = Array.isArray(c.args) ? (c.args as string[]).join("\n") : "";
  const to = Array.isArray(c.to) ? (c.to as string[]).join(", ") : "";
  return (
    <>
      <KindSelect label="Do this" kinds={ACTION_KINDS} value={kind} onChange={(k) => onConfig({ kind: k })} />
      {kind === "run_script" && (
        <>
          <ScriptPicker
            id={id}
            scripts={scripts}
            value={str(c.scriptId)}
            onChange={(scriptId) => set({ scriptId })}
            withPlatform
            placeholder="Choose a script"
            hint="Runs as a job on the device that started the workflow, where the script is for that device's platform."
          />
          <TextareaField
            label="Arguments"
            hint="One per line."
            value={args}
            onChange={(e) => set({ args: e.target.value === "" ? [] : e.target.value.split("\n") })}
          />
        </>
      )}
      {kind === "send_email" && (
        <>
          <TextField label="To" value={to} hint="Addresses separated by commas." onChange={(e) => set({ to: e.target.value.split(",").map((a) => a.trim()).filter(Boolean) })} />
          <TextField label="Subject" value={str(c.subject)} onChange={(e) => set({ subject: e.target.value })} />
          <TextareaField
            label="Message"
            value={str(c.body)}
            hint="{{deviceName}}, {{alertName}}, {{alertKind}}, {{severity}} and {{workflowName}} are filled in."
            onChange={(e) => set({ body: e.target.value })}
          />
        </>
      )}
      {kind === "suppress_alert" && <p className="text-xs text-muted">Acknowledges the alert that started the workflow. It stays on record and resolves when its condition clears.</p>}
      {(kind === "add_tag" || kind === "remove_tag") && <TextField label="Tag" maxLength={64} value={str(c.tag)} onChange={(e) => set({ tag: e.target.value })} />}
      {kind === "move_group" && <GroupPicker organizationId={organizationId} c={c} onPick={(groupId, siteId) => set({ groupId, siteId })} valueKey="groupId" />}
    </>
  );
}

/** A device group, picked by its site first. The site is kept in the node only so the picker can show the choice again. */
function GroupPicker({ organizationId, c, onPick, valueKey }: {
  organizationId: string;
  c: Record<string, unknown>;
  onPick: (groupId: string, siteId: string) => void;
  valueKey: "value" | "groupId";
}) {
  const siteId = str(c.siteId);
  const sites = useSites(organizationId || null);
  const groups = useList<DeviceGroup>(siteId ? `/sites/${siteId}/device-groups` : null, undefined, { staleTime: 30_000 });
  const siteField = useId();
  const groupField = useId();
  return (
    <>
      <Field label="Site" htmlFor={siteField}>
        <Select id={siteField} value={siteId} onChange={(e) => onPick("", e.target.value)}>
          <option value="">Choose a site</option>
          {sites.items.map((s) => (
            <option key={s.id} value={s.id}>
              {s.name}
            </option>
          ))}
        </Select>
      </Field>
      <Field label="Device group" htmlFor={groupField}>
        <Select id={groupField} value={str(c[valueKey])} onChange={(e) => onPick(e.target.value, siteId)} disabled={!siteId}>
          <option value="">Choose a group</option>
          {groups.items.map((g) => (
            <option key={g.id} value={g.id}>
              {g.name}
            </option>
          ))}
        </Select>
      </Field>
    </>
  );
}
