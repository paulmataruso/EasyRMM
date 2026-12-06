import { useEffect, useRef, useState, type FormEvent } from "react";
import { Flame, MoreHorizontal, Plus, RefreshCw } from "lucide-react";
import { useQueryClient } from "@tanstack/react-query";
import { api, fieldError } from "../../api/client";
import { keyFor, useApi, useApiMutation, useList } from "../../api/hooks";
import type {
  Device,
  Job,
  JobRun,
  LinuxFirewallDrift,
  LinuxFirewallRule,
  LinuxFirewallRuleEntry,
  LinuxFirewallRules,
  LinuxFirewallState,
  LinuxFirewallTemplate,
} from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { Dialog } from "../../components/Dialog";
import { BLANK_LINUX, LinuxRuleForm, linuxRuleFromLibrary, linuxRuleToSend, type LinuxHost } from "../../components/firewall/LinuxRuleForm";
import { LibraryPicker } from "../../components/firewall/LibraryPicker";
import { RevertBanner } from "../../components/RevertBanner";
import { RowMenu, type RowMenuItem } from "../../nav/RowMenu";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, EmptyState, ErrorState, IconButton, InlineError, SelectField, Spinner, TableWrap, TextField } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";
import { isOpen } from "../scripts/scriptText";

/** How the backends are named. */
export const BACKEND_NAMES: Record<string, string> = {
  nftables: "nftables",
  iptables: "iptables",
  ufw: "ufw",
  firewalld: "firewalld",
  none: "None found",
  unknown: "Not read yet",
};

/** A rule in a few words: "Allow inbound tcp 443 from 10.0.0.0/8". */
export function ruleText(r: LinuxFirewallRule): string {
  const verb = { allow: "Allow", deny: "Deny", reject: "Reject", limit: "Limit" }[r.action];
  const what = r.service ? `service ${r.service}` : r.protocol === "any" ? "any traffic" : `${r.protocol} ${r.port ?? r.icmpType ?? ""}`.trim();
  const dir = r.direction === "out" ? "outbound" : "inbound";
  const end = r.address ? ` ${r.direction === "out" ? "to" : "from"} ${r.address}` : "";
  return `${verb} ${dir} ${what}${end}${r.zone ? ` in zone ${r.zone}` : ""}`;
}

/** What the computer refused to change, in words, by the code its script reported (the run's error carries it). */
const REFUSAL_TITLES: Record<string, string> = {
  would_cut_agent: "Not changed: this would cut the computer off from EasyRMM",
  would_cut_ssh: "Not changed: this would block SSH",
  needed_rule: "Not removed: the computer needs this rule",
  rule_changed: "Not removed: the rule is not the one you saw",
  changed_meanwhile: "Not changed: the rule changed since the list was read",
  runtime_differs: "Not changed: the running and saved rules differ",
  not_found: "Not changed: the rule is no longer there",
};

/**
 * The refusal the newest firewall run ended with, or null. A run the computer's script refused (it knows the live rules)
 * fails with "... refused the change (code): reason."; the reason is the script's own text.
 */
export function refusalOf(run: JobRun | undefined): { code: string; title: string; reason: string } | null {
  if (run?.status !== "failed") return null;
  const m = /refused the change \(([a-z_]+)\): (.*)$/s.exec(run.error);
  const code = m?.[1];
  const reason = m?.[2];
  if (code === undefined || reason === undefined) return null;
  return { code, title: REFUSAL_TITLES[code] ?? "Not changed: the computer refused", reason: reason.replace(/\.$/, "") + "." };
}

const RULE_FIELDS = ["action", "direction", "protocol", "port", "address", "zone", "comment", "family", "interface", "service", "icmpType", "confirm"].flatMap((f) => [f, `rule.${f}`]).concat("rule");

const BLANK: LinuxFirewallRule = { action: "allow", direction: "in", protocol: "tcp", port: "", address: "", zone: "", comment: "" };

/**
 * A Linux device's firewall (ADR-0090): the backend the last job found, its rules, and the organization's template
 * assigned to it with how far the device is from it. Everything shown is what the last job reported; a job reads the
 * device again. Viewing needs device.view, reading again script.run (canCheckHardening), changing device.harden.
 */
export function LinuxFirewallPanel({ device }: { device: Device }) {
  const { can } = useAuth();
  const viewJobs = can("job.view");
  const runs = useList<JobRun>(viewJobs ? "/job-runs" : null, { deviceId: device.id, kind: "linux_firewall" }, {
    refetchInterval: (data) => (data?.items.some((r) => isOpen(r.status)) ? 4_000 : 60_000),
  });
  const running = runs.items.some((r) => isOpen(r.status));
  const base = `/devices/${device.id}/firewall/linux`;
  const state = useApi<LinuxFirewallState>(`${base}/status`, undefined, { refetchInterval: 60_000 });
  const rules = useApi<LinuxFirewallRules>(`${base}/rules`, undefined, { refetchInterval: 60_000 });
  useReadAgainWhenDone(running, base);

  const refusal = refusalOf(runs.items[0]);

  if (state.isPending || rules.isPending) return <Spinner />;
  if (state.isError) return <ErrorState error={state.error} onRetry={() => void state.refetch()} />;
  if (rules.isError) return <ErrorState error={rules.error} onRetry={() => void rules.refetch()} />;
  const s = state.data;
  const canChange = s.canChange && device.canHarden;

  return (
    <div className="grid grid-cols-1 items-start gap-5 xl:grid-cols-3">
      <div className="xl:col-span-3 empty:hidden">
        <RevertBanner deviceId={device.id} />
      </div>
      {refusal && (
        <div className="xl:col-span-3">
          <Alert tone="warn" title={refusal.title}>
            {refusal.reason}
            {refusal.code === "rule_changed" && " Read the rules again, then try again."}
          </Alert>
        </div>
      )}
      <div className="flex min-w-0 flex-col gap-5 xl:col-span-2">
        <BackendCard device={device} state={s} running={running} />
        {s.known && s.backend !== "none" ? (
          <RulesCard device={device} state={s} rules={rules.data} canChange={canChange} running={running} />
        ) : (
          <Card>
            <EmptyState title={running ? "Reading the firewall" : s.known ? "No firewall to manage" : "Not read yet"} icon={<Flame className="size-8" aria-hidden />}>
              {running
                ? "The EasyRMM agent is reading the firewall. What it finds shows here when it reports."
                : s.known
                  ? "This computer has no nftables, iptables, ufw or firewalld that EasyRMM can manage."
                  : "Read the firewall to see which one this computer uses and its rules."}
            </EmptyState>
          </Card>
        )}
      </div>
      <div className="flex min-w-0 flex-col gap-5">
        <TemplateCard device={device} state={s} canChange={canChange} canRead={device.canCheckHardening} running={running} />
        {s.known && rules.data.appProfiles.length > 0 && (
          <Card title="Application profiles">
            <p className="mb-2 text-xs text-muted">ufw's profiles: named sets of ports an application needs.</p>
            <ul className="flex flex-wrap gap-1.5">
              {rules.data.appProfiles.map((p) => (
                <li key={p}>
                  <Badge>{p}</Badge>
                </li>
              ))}
            </ul>
          </Card>
        )}
      </div>
    </div>
  );
}

/** What a job reports is recorded with its result: once the device's last run ends, it is read again. */
function useReadAgainWhenDone(running: boolean, base: string) {
  const client = useQueryClient();
  const was = useRef(running);
  useEffect(() => {
    if (was.current && !running) void client.invalidateQueries({ queryKey: keyFor(base) });
    was.current = running;
  }, [running, base, client]);
}

function When({ at }: { at: string }) {
  return <span title={formatDateTime(at)}>{formatRelative(at)}</span>;
}

function BackendCard({ device, state: s, running }: { device: Device; state: LinuxFirewallState; running: boolean }) {
  const toast = useToast();
  const refresh = useApiMutation((action: "status" | "rules") => api.post<Job>(`/devices/${device.id}/firewall/linux/refresh`, { action }), {
    invalidate: ["/jobs", "/job-runs"],
    onSuccess: () => toast.success(`Reading the firewall on ${device.name}. It shows here when the agent reports.`),
  });
  return (
    <Card
      title="Firewall"
      actions={
        device.canCheckHardening && (
          <Button
            icon={<RefreshCw className="size-4" aria-hidden />}
            loading={refresh.isPending || running}
            onClick={() => refresh.mutate("rules")}
          >
            Read firewall
          </Button>
        )
      }
    >
      <InlineError error={refresh.error} />
      {!s.known ? (
        <p className="text-sm text-muted">The firewall has not been read yet.</p>
      ) : (
        <dl className="grid grid-cols-1 gap-x-6 gap-y-2 text-sm sm:grid-cols-2">
          <div>
            <dt className="text-xs font-medium text-muted">Backend</dt>
            <dd className="mt-0.5 flex flex-wrap items-center gap-2">
              <Badge tone={s.backend === "none" ? "warn" : "accent"}>{BACKEND_NAMES[s.backend] ?? s.backend}</Badge>
              {s.layer && s.layer !== s.backend && <span className="text-muted">through {s.layer}</span>}
            </dd>
          </div>
          <div>
            <dt className="text-xs font-medium text-muted">Version</dt>
            <dd className="mt-0.5 break-words">{s.version || "Not reported"}</dd>
          </div>
          <div>
            <dt className="text-xs font-medium text-muted">Also installed</dt>
            <dd className="mt-0.5">{s.available.filter((a) => a !== s.backend).join(", ") || "None"}</dd>
          </div>
          <div>
            <dt className="text-xs font-medium text-muted">Read</dt>
            <dd className="mt-0.5">{s.checkedAt ? <When at={s.checkedAt} /> : "Never"}</dd>
          </div>
        </dl>
      )}
      {s.known && s.persistent === false && (
        <Alert tone="warn" title="A change is not kept across a restart" className="mt-3">
          The last change was applied but this computer has nothing to restore it at boot.
        </Alert>
      )}
    </Card>
  );
}

function RulesCard({
  device,
  state,
  rules,
  canChange,
  running,
}: {
  device: Device;
  state: LinuxFirewallState;
  rules: LinuxFirewallRules;
  canChange: boolean;
  running: boolean;
}) {
  const [adding, setAdding] = useState<LinuxFirewallRule | boolean>(false);
  const [editing, setEditing] = useState<LinuxFirewallRuleEntry | null>(null);
  const [removing, setRemoving] = useState<string | null>(null);
  const [menu, setMenu] = useState<{ entry: LinuxFirewallRuleEntry; anchor: HTMLElement } | null>(null);
  const removeEntry = rules.rules.find((r) => r.id === removing);
  const items = (r: LinuxFirewallRuleEntry): RowMenuItem[] => {
    const editable = r.editable !== false && !!r.fields;
    return [
      editable
        ? { key: "edit", label: "Edit…", onSelect: () => setEditing(r) }
        : { key: "why", label: r.why || "The form cannot show this rule", disabled: true },
      ...(editable && r.fields ? [{ key: "copy", label: "Duplicate…", onSelect: () => setAdding(r.fields as LinuxFirewallRule) }] : []),
      { key: "remove", label: "Remove…", tone: "danger" as const, onSelect: () => setRemoving(r.id) },
    ];
  };
  return (
    <Card
      title="Rules"
      padded={false}
      actions={
        canChange && (
          <Button variant="primary" icon={<Plus className="size-4" aria-hidden />} onClick={() => setAdding(true)} disabled={running}>
            Add rule…
          </Button>
        )
      }
    >
      {rules.chains.length > 0 && (
        <p className="border-b border-line px-4 py-2.5 text-xs text-muted">
          Default policy: {rules.chains.map((c) => `${c.name} ${c.policy || "—"}`).join(" · ")}
        </p>
      )}
      {rules.rules.length === 0 ? (
        <EmptyState title={rules.listedAt ? "No rules" : "Rules not listed yet"} compact>
          {rules.listedAt ? "The firewall holds no rules." : "Read the firewall to list its rules."}
        </EmptyState>
      ) : (
        <TableWrap className="rounded-none border-0">
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Where</th>
                <th scope="col">Rule</th>
                {canChange && (
                  <th scope="col">
                    <span className="sr-only">Actions</span>
                  </th>
                )}
              </tr>
            </thead>
            <tbody>
              {rules.rules.map((r) => (
                <tr
                  key={r.id}
                  onContextMenu={
                    canChange && !running
                      ? (e) => {
                          e.preventDefault();
                          setMenu({ entry: r, anchor: e.currentTarget });
                        }
                      : undefined
                  }
                >
                  <td className="text-muted">{r.section}</td>
                  <td className="font-mono text-xs break-words">
                    {r.raw}
                    {r.owner === "policy" && <Badge className="ml-2">Set by the policy</Badge>}
                  </td>
                  {canChange && (
                    <td className="text-right">
                      <IconButton label={`Actions for ${r.raw}`} disabled={running} onClick={(e) => setMenu({ entry: r, anchor: e.currentTarget })}>
                        <MoreHorizontal className="size-4" aria-hidden />
                      </IconButton>
                    </td>
                  )}
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {rules.listedAt && (
        <p className="border-t border-line px-4 py-2.5 text-xs text-muted">
          Listed <When at={rules.listedAt} />
        </p>
      )}
      {menu && <RowMenu anchor={menu.anchor} label={menu.entry.raw} items={items(menu.entry)} onClose={() => setMenu(null)} />}
      {canChange && <AddRuleDialog open={adding !== false} start={typeof adding === "object" ? adding : undefined} onClose={() => setAdding(false)} device={device} backend={state.backend} rules={rules} />}
      {canChange && editing && <EditRuleDialog onClose={() => setEditing(null)} device={device} backend={state.backend} entry={editing} rules={rules} />}
      {canChange && <RemoveRuleDialog open={removing !== null} onClose={() => setRemoving(null)} device={device} rule={removeEntry} />}
    </Card>
  );
}

/** What the computer offers for the form's drop-downs, from its last listing. */
function hostOf(rules: LinuxFirewallRules): LinuxHost {
  const networks = (rules.interfaces ?? []).flatMap((i) => i.addresses);
  return { zones: rules.zones, services: rules.services, interfaces: rules.interfaces, appProfiles: rules.appProfiles, networks };
}

/** Adds a rule. The form adapts to the backend: firewalld has zones and only inbound rules; the others have directions. */
export function AddRuleDialog({
  open,
  onClose,
  device,
  backend,
  rules,
  start,
}: {
  open: boolean;
  onClose: () => void;
  device: Device;
  backend: string;
  rules?: LinuxFirewallRules;
  start?: LinuxFirewallRule;
}) {
  return (
    <Dialog open={open} onClose={onClose} title="Add a firewall rule" description={`On ${device.name}, through ${BACKEND_NAMES[backend] ?? backend}. The agent adds it the next time it polls.`}>
      <AddRuleForm onClose={onClose} device={device} backend={backend} rules={rules} start={start} />
    </Dialog>
  );
}

function AddRuleForm({ onClose, device, backend, rules, start }: { onClose: () => void; device: Device; backend: string; rules?: LinuxFirewallRules; start?: LinuxFirewallRule }) {
  const toast = useToast();
  const [rule, setRule] = useState<LinuxFirewallRule>(start ?? BLANK_LINUX);
  // The other rules of a library entry (Remote Desktop-like entries have TCP and UDP rules).
  const [more, setMore] = useState<LinuxFirewallRule[]>([]);
  const add = useApiMutation(
    async (rs: LinuxFirewallRule[]) => {
      let last: Job | undefined;
      for (const r of rs) last = await api.post<Job>(`/devices/${device.id}/firewall/linux/rules`, linuxRuleToSend(r, backend));
      return last as Job;
    },
    {
      invalidate: ["/jobs", "/job-runs"],
      onSuccess: () => {
        toast.success(`Adding the rule on ${device.name}. The rules show here when the agent reports.`);
        onClose();
      },
    },
  );
  function submit(e: FormEvent) {
    e.preventDefault();
    add.mutate([rule, ...more]);
  }
  const err = (field: string) => fieldError(add.error, `${field}`) ?? fieldError(add.error, `rule.${field}`);
  const errors = Object.fromEntries(["action", "direction", "protocol", "port", "address", "zone", "comment", "family", "interface", "service", "icmpType"].map((f) => [f, err(f)]));
  return (
    <form onSubmit={submit} noValidate className="flex flex-col gap-3.5">
      {!start && (
        <div>
          <LibraryPicker
            platform="linux"
            ports={{ ssh: rules?.sshPorts }}
            onPick={(entry, lib) => {
              const [first, ...rest] = lib.map((r) => linuxRuleFromLibrary(r, entry, backend));
              if (first) setRule(first);
              setMore(first?.service ? [] : rest);
            }}
          />
          {more.length > 0 && <p className="mt-1 text-xs text-muted">This also adds {more.length} more rule{more.length === 1 ? "" : "s"}.</p>}
        </div>
      )}
      <LinuxRuleForm rule={rule} onChange={setRule} backend={backend} host={rules ? hostOf(rules) : undefined} errors={errors} />
      <InlineError error={add.error} fields={RULE_FIELDS} />
      <div className="flex flex-wrap items-center justify-end gap-2 border-t border-line pt-3">
        <Button onClick={onClose} disabled={add.isPending}>
          Cancel
        </Button>
        <Button type="submit" variant="primary" loading={add.isPending} icon={<Plus className="size-4" aria-hidden />}>
          Add rule
        </Button>
      </div>
    </form>
  );
}

/**
 * Changes a rule that is there: the new rule goes in the old one's place, after a second factor and the computer's name.
 * The agent changes it only if it is still the rule that was listed, and a rule EasyRMM did not add goes back by itself
 * unless the change is kept (the banner above the page).
 */
function EditRuleDialog({ onClose, device, backend, entry, rules }: { onClose: () => void; device: Device; backend: string; entry: LinuxFirewallRuleEntry; rules: LinuxFirewallRules }) {
  const toast = useToast();
  const [rule, setRule] = useState<LinuxFirewallRule>({ ...BLANK_LINUX, ...entry.fields });
  const [typed, setTyped] = useState("");
  const [opId] = useState(() => crypto.randomUUID());
  const replace = useApiMutation(
    () => api.put<Job>(`/devices/${device.id}/firewall/linux/rules/${encodeURIComponent(entry.id)}`, { confirm: typed, opId, rule: linuxRuleToSend(rule, backend) }),
    {
      invalidate: ["/jobs", "/job-runs"],
      onSuccess: () => {
        toast.success(`Changing the rule on ${device.name}. The rules show here when the agent reports.`);
        onClose();
      },
    },
  );
  const err = (field: string) => fieldError(replace.error, `rule.${field}`) ?? fieldError(replace.error, field);
  const errors = Object.fromEntries(["action", "direction", "protocol", "port", "address", "zone", "comment", "family", "interface", "service", "icmpType"].map((f) => [f, err(f)]));
  return (
    <Dialog
      open
      onClose={onClose}
      title="Change this firewall rule"
      description={`On ${device.name}. The rule now reads: ${entry.raw}`}
      footer={
        <>
          <Button onClick={onClose} disabled={replace.isPending}>
            Cancel
          </Button>
          <Button variant="primary" loading={replace.isPending} disabled={typed.trim().toLowerCase() !== device.name.toLowerCase()} onClick={() => replace.mutate(undefined)}>
            Save changes
          </Button>
        </>
      }
    >
      <LinuxRuleForm rule={rule} onChange={setRule} backend={backend} host={hostOf(rules)} errors={errors} />
      <TextField className="mt-3" label={`Type ${device.name} to confirm`} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
      <p className="mt-2 text-xs text-muted">This asks for a second factor.</p>
      <InlineError error={replace.error} fields={RULE_FIELDS} />
    </Dialog>
  );
}

function RemoveRuleDialog({ open, onClose, device, rule }: { open: boolean; onClose: () => void; device: Device; rule?: { id: string; raw: string } }) {
  const toast = useToast();
  const [typed, setTyped] = useState("");
  // Each removal has its own operation ID, so a rule EasyRMM did not add is removed under a change that can be kept.
  const remove = useApiMutation(
    (id: string) => api.del<Job>(`/devices/${device.id}/firewall/linux/rules/${encodeURIComponent(id)}`, { confirm: typed, opId: crypto.randomUUID() }),
    {
      invalidate: ["/jobs", "/job-runs"],
      onSuccess: () => {
        toast.success(`Removing the rule on ${device.name}. The rules show here when the agent reports.`);
        setTyped("");
        onClose();
      },
    },
  );
  return (
    <Dialog
      open={open}
      onClose={onClose}
      title="Remove this rule?"
      description={`From ${device.name}. The agent removes it the next time it polls. If the rule changed since the list was read, nothing is removed.`}
      footer={
        <>
          <Button onClick={onClose} disabled={remove.isPending}>
            Cancel
          </Button>
          <Button
            variant="danger"
            loading={remove.isPending}
            disabled={typed.trim().toLowerCase() !== device.name.toLowerCase()}
            onClick={() => rule && remove.mutate(rule.id)}
          >
            Remove rule
          </Button>
        </>
      }
    >
      <p className="font-mono text-xs break-words">{rule?.raw}</p>
      <TextField className="mt-3" label={`Type ${device.name} to confirm`} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
      <p className="mt-2 text-xs text-muted">This asks for a second factor.</p>
      <InlineError error={remove.error} fields={RULE_FIELDS} />
    </Dialog>
  );
}

function TemplateCard({
  device,
  state: s,
  canChange,
  canRead,
  running,
}: {
  device: Device;
  state: LinuxFirewallState;
  canChange: boolean;
  canRead: boolean;
  running: boolean;
}) {
  const toast = useToast();
  const base = `/devices/${device.id}/firewall/linux`;
  const templates = useList<LinuxFirewallTemplate>("/firewall/linux/templates", { organizationId: device.organizationId }, { staleTime: 30_000 });
  const assign = useApiMutation((templateId: string | null) => api.put<LinuxFirewallState>(`${base}/template`, { templateId }), {
    invalidate: [base],
    onSuccess: (r) => toast.success(r.template ? `Assigned ${r.template.name}.` : "Removed the template."),
  });
  const job = (verb: string, path: string) =>
    useApiMutation(() => api.post<Job>(`${base}/${path}`), {
      invalidate: ["/jobs", "/job-runs"],
      onSuccess: () => toast.success(`${verb} on ${device.name}. The result shows here when the agent reports.`),
    });
  const check = job("Checking the template", "drift-check");
  const apply = job("Applying the template", "template/apply");
  const preview = job("Reading the extra rules", "template/preview");
  const keep = job("Keeping the change", "template/keep");
  const [pruning, setPruning] = useState(false);
  const usable = templates.items.filter((t) => s.backend === "unknown" || s.backend === "none" || t.backend === s.backend);
  const t = s.template;

  return (
    <Card title="Template">
      {canChange && (
        <SelectField
          label="Assigned template"
          value={t?.id ?? ""}
          onChange={(e) => assign.mutate(e.target.value || null)}
          disabled={assign.isPending}
          error={fieldError(assign.error, "templateId")}
          hint="An organization's rules for one backend. A device follows one template."
        >
          <option value="">None</option>
          {usable.map((x) => (
            <option key={x.id} value={x.id}>
              {x.name} ({BACKEND_NAMES[x.backend]})
            </option>
          ))}
        </SelectField>
      )}
      <InlineError error={assign.error} fields={["templateId"]} />
      {!t ? (
        <p className="text-sm text-muted">{canChange ? (usable.length === 0 ? "This organization has no template for this firewall." : "No template is assigned.") : "No template is assigned."}</p>
      ) : (
        <div className="mt-3 flex flex-col gap-3">
          <p className="flex flex-wrap items-center gap-2 text-sm">
            <span className="font-medium">{t.name}</span>
            <DriftBadge state={s} />
          </p>
          <ul className="flex flex-col gap-1 text-sm">
            {t.rules.map((r, i) => {
              const item = s.drift?.items.find((x) => x.index === i);
              return (
                <li key={i} className="flex items-start justify-between gap-2">
                  <span className="min-w-0 break-words">{ruleText(r)}</span>
                  {item && <Badge tone={item.present ? "ok" : "danger"}>{item.present ? "Present" : "Missing"}</Badge>}
                </li>
              );
            })}
            {t.rules.length === 0 && <li className="text-muted">The template has no rules.</li>}
          </ul>
          {s.drift && s.drift.extras.length > 0 && (
            <p className="text-xs text-muted">
              {s.drift.extras.length} {s.drift.extras.length === 1 ? "rule" : "rules"} added by EasyRMM {s.drift.extras.length === 1 ? "is" : "are"} not in the template.
            </p>
          )}
          {s.drift && (
            <p className="text-xs text-muted">
              Checked <When at={s.drift.checkedAt} />
            </p>
          )}
          <InlineError error={check.error ?? apply.error ?? preview.error ?? keep.error} />
          <div className="flex flex-wrap gap-2">
            {canRead && (
              <Button loading={check.isPending || running} onClick={() => check.mutate(undefined)}>
                Check drift
              </Button>
            )}
            {canChange && (
              <Button variant="primary" loading={apply.isPending} disabled={running} onClick={() => apply.mutate(undefined)}>
                Apply template
              </Button>
            )}
            {canChange && s.drift && s.drift.extras.length > 0 && (
              <Button variant="danger" loading={preview.isPending} disabled={running} onClick={() => preview.mutate(undefined, { onSuccess: () => setPruning(true) })}>
                Preview extra rules
              </Button>
            )}
          </div>
          {canChange && s.drift && s.drift.revertDeadline && new Date(s.drift.revertDeadline).getTime() > Date.now() && (
            <Alert tone="warn">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <span>Extra rules were removed. They come back by themselves at {formatDateTime(s.drift.revertDeadline)} unless you keep the change.</span>
                <Button size="sm" variant="primary" loading={keep.isPending} onClick={() => keep.mutate(undefined)}>
                  Keep the change
                </Button>
              </div>
            </Alert>
          )}
          {canChange && s.drift && (
            <PruneDialog open={pruning} onClose={() => setPruning(false)} device={device} drift={s.drift} />
          )}
        </div>
      )}
    </Card>
  );
}

function DriftBadge({ state: s }: { state: LinuxFirewallState }) {
  if (!s.drift) return <Badge>Not checked</Badge>;
  if (s.drift.status === "in_sync") return <Badge tone="ok">In step</Badge>;
  const n = s.drift.missing;
  return <Badge tone="warn">{n > 0 ? `${n} ${n === 1 ? "rule" : "rules"} missing` : "Extra rules"}</Badge>;
}

/**
 * Removing the rules a template no longer holds (ADR-0090, amended). The list is the last preview: nothing is removed
 * that it does not show, a rule that must stay is shown with the reason and cannot be picked, and the computer's name
 * is typed. The server asks for a second factor, and the rules come back by themselves unless the change is kept.
 */
function PruneDialog({ open, onClose, device, drift }: { open: boolean; onClose: () => void; device: Device; drift: LinuxFirewallDrift }) {
  const toast = useToast();
  const [typed, setTyped] = useState("");
  const fresh = (drift.previewedAt ?? null) !== null;
  const extraRules = drift.extraRules ?? [];
  const removable = extraRules.filter((r) => r.kept === "");
  const prune = useApiMutation(() => api.post<Job>(`/devices/${device.id}/firewall/linux/template/prune`, { confirm: typed, keys: removable.map((r) => r.key) }), {
    invalidate: ["/jobs", "/job-runs", `/devices/${device.id}/firewall/linux`],
    onSuccess: () => {
      toast.success(`Removing ${removable.length} ${removable.length === 1 ? "rule" : "rules"} on ${device.name}. Keep the change when the card asks, or they come back.`);
      setTyped("");
      onClose();
    },
  });
  return (
    <Dialog
      open={open}
      onClose={onClose}
      title="Remove the extra rules?"
      description={`On ${device.name}. These are rules EasyRMM added earlier that the template no longer holds. Rules added by hand are not touched. The agent saves the rules first, removes these, and puts them back after 90 seconds unless you keep the change.`}
      footer={
        <>
          <Button onClick={onClose} disabled={prune.isPending}>
            Cancel
          </Button>
          <Button variant="danger" loading={prune.isPending} disabled={!fresh || removable.length === 0 || typed.trim().toLowerCase() !== device.name.toLowerCase()} onClick={() => prune.mutate(undefined)}>
            Remove {removable.length} {removable.length === 1 ? "rule" : "rules"}
          </Button>
        </>
      }
    >
      {!fresh ? (
        <p className="text-sm text-muted">The list is being read from the computer. It shows here when the agent reports.</p>
      ) : (
        <>
          <ul className="flex flex-col gap-2 text-sm">
            {extraRules.map((r) => (
              <li key={r.key} className="flex flex-col gap-0.5">
                <span className="font-mono text-xs break-words">{r.raw}</span>
                {r.kept ? <Badge tone="info">Stays: {r.kept}</Badge> : <Badge tone="warn">Will be removed</Badge>}
              </li>
            ))}
          </ul>
          <TextField className="mt-3" label={`Type ${device.name} to confirm`} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
          <p className="mt-2 text-xs text-muted">This asks for a second factor.</p>
        </>
      )}
      <InlineError error={prune.error} fields={["confirm"]} />
    </Dialog>
  );
}
