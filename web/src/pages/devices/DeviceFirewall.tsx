import { useMemo, useState, type FormEvent } from "react";
import { MoreHorizontal } from "lucide-react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, errorMessage } from "../../api/client";
import type { Device, FirewallBrowse, FirewallChoices, FirewallDrift, FirewallProfile, FirewallProgramFiles, FirewallPrograms, FirewallRule, FirewallRules, FirewallStatus, FirewallTemplate, List } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { Dialog } from "../../components/Dialog";
import { hostPortsFrom, useHostPorts } from "../../api/fwPolicy";
import { FirewallPolicyWizard } from "../../components/firewall/wizard/FirewallPolicyWizard";
import { LibraryPicker } from "../../components/firewall/LibraryPicker";
import type { WinHost } from "../../components/firewall/ProgramPicker";
import { WindowsRuleForm } from "../../components/firewall/WindowsRuleForm";
import { BLANK_WIN, duplicateOf, winParams, winProblems, winValuesFrom, winValuesFromLibrary, type WinRuleValues } from "../../components/firewall/windowsRule";
import { RevertBanner } from "../../components/RevertBanner";
import { RowMenu, type RowMenuItem } from "../../nav/RowMenu";
import { useToast } from "../../components/Toast";
import { Badge, Button, Card, Field, IconButton, InlineError, Input, Select, TableWrap, type Tone } from "../../components/ui";
import { formatRelative } from "../../lib/format";
import { ModuleTab } from "./modules/ModuleTab";
import { Loading, SkeletonKeyValue, SkeletonTable } from "./modules/skeletons";
import { failureText, readModule, useWinmodChange, useWinmodRead } from "./modules/winmod";

// The Firewall tab (ADR-0089): the three profiles, the rules with filters, create, edit and delete, and the drift of the
// computer from an organization template. Reads and writes are the windows_firewall.* actions.

const MODULE = "windows_firewall";
const PROFILES = ["Domain", "Private", "Public"] as const;
const ACTION_TONE: Record<string, Tone> = { Allow: "ok", Block: "danger" };
const DRIFT_TONE: Record<string, Tone> = { compliant: "ok", drifted: "warn", unchecked: "neutral" };
const DRIFT_TEXT: Record<string, string> = { compliant: "Matches the template", drifted: "Drifted from the template", unchecked: "Not checked" };

interface Filters {
  direction: string;
  action: string;
  enabled: string;
  search: string;
}
const NO_FILTERS: Filters = { direction: "", action: "", enabled: "", search: "" };

/** The read's parameters: only the filters that are set. */
function filterParams(f: Filters): Record<string, unknown> {
  const p: Record<string, unknown> = {};
  if (f.direction) p.direction = f.direction;
  if (f.action) p.action = f.action;
  if (f.enabled) p.enabled = f.enabled === "true";
  if (f.search.trim()) p.search = f.search.trim();
  return p;
}

type ActiveDialog = null | { kind: "create" } | { kind: "copy"; rule: FirewallRule } | { kind: "edit"; rule: FirewallRule } | { kind: "delete"; rule: FirewallRule } | { kind: "profile"; profile: FirewallProfile };

export function DeviceFirewall({ device }: { device: Device }) {
  const { canAt } = useAuth();
  const toast = useToast();
  const configure = canAt("device.configure", { organizationId: device.organizationId, siteId: device.siteId });
  const [filters, setFilters] = useState<Filters>(NO_FILTERS);
  const [searchText, setSearchText] = useState("");
  const [dialog, setDialog] = useState<ActiveDialog>(null);
  const [wizard, setWizard] = useState(false);
  const harden = device.canHarden;
  const [menu, setMenu] = useState<{ rule: FirewallRule; anchor: HTMLElement } | null>(null);

  const status = useWinmodRead<FirewallStatus>(device.id, `${MODULE}.status`, {});
  const rules = useWinmodRead<FirewallRules>(device.id, `${MODULE}.rules`, filterParams(filters));
  const change = useWinmodChange(device.id, MODULE);

  const st = status.data?.data ?? null;
  const rl = rules.data?.data ?? null;
  const failure = status.data?.failure ?? null;
  const lost = status.data?.lost ?? null;
  const loading = !st && !failure && !lost && !status.error;

  const open = (d: ActiveDialog) => {
    change.reset();
    setDialog(d);
  };
  const close = () => setDialog(null);
  const done = (msg: string) => {
    close();
    toast.success(msg);
  };
  const filtered = Object.values(filters).some((v) => v !== "");

  const toggle = async (r: FirewallRule) => {
    try {
      // A rule EasyRMM did not add is changed behind the revert window: the computer arms it first, then the change is made.
      const foreign = !!r.viaChange;
      const action = `${MODULE}.${foreign ? "foreign_enable" : "rule_enable"}`;
      const params: Record<string, unknown> = { displayName: r.displayName, ruleId: r.name, enabled: !r.enabled };
      if (foreign) params.opId = crypto.randomUUID();
      await change.mutateAsync({ action, params, confirm: `${action}:${r.displayName}` });
      const what = r.enabled ? "Firewall rule turned off." : "Firewall rule turned on.";
      toast.success(foreign ? `${what} It goes back in 3 minutes unless you keep the change.` : what);
    } catch (e) {
      toast.error(e instanceof Error ? e.message : "The rule was not changed.");
    }
  };
  const menuItems = (r: FirewallRule): RowMenuItem[] =>
    r.editable === false
      ? [
          { key: "why", label: r.why || (r.store === "GroupPolicy" ? "Set by Group Policy" : "The form cannot show this rule"), disabled: true },
          { key: "copy", label: "Copy as a new rule…", onSelect: () => open({ kind: "copy", rule: r }) },
        ]
      : [
          { key: "edit", label: "Edit…", onSelect: () => open({ kind: "edit", rule: r }) },
          { key: "copy", label: "Duplicate…", onSelect: () => open({ kind: "copy", rule: r }) },
          { key: "toggle", label: r.enabled ? "Disable" : "Enable", onSelect: () => void toggle(r) },
          { key: "delete", label: "Delete…", tone: "danger", onSelect: () => open({ kind: "delete", rule: r }) },
        ];

  return (
    <>
    <RevertBanner deviceId={device.id} />
    {harden && <FirewallPolicyWizard open={wizard} onClose={() => setWizard(false)} device={device} />}
    <ModuleTab
      name="Firewall"
      asOf={st ? (status.data?.finishedAt ?? null) : null}
      refreshing={status.isFetching || rules.isFetching}
      loading={loading}
      skeleton={
        <Loading name="Firewall">
          <SkeletonKeyValue title="Profiles" rows={3} />
          <SkeletonTable title="Rules" columns={5} rows={5} />
        </Loading>
      }
      offline={status.data?.offline}
      unavailable={failure ? failureText(failure) : (lost ?? undefined)}
    >
      <RevertBanner deviceId={device.id} />
      <InlineError error={status.error} />
      {st && (
        <>
          <div className="grid grid-cols-1 gap-4 md:grid-cols-3">
            {PROFILES.map((name) => {
              const p = st.profiles.find((x) => x.name === name);
              return p ? <ProfileCard key={name} profile={p} canEdit={configure} onEdit={() => open({ kind: "profile", profile: p })} /> : null;
            })}
          </div>

          <DriftCard device={device} canCheck={configure} />

          <Card
            title="Rules"
            padded={false}
            actions={
              <div className="flex items-center gap-2">
                {harden && <Button size="sm" onClick={() => setWizard(true)}>Policy wizard</Button>}
                {configure && <Button size="sm" variant="primary" onClick={() => open({ kind: "create" })}>Create rule</Button>}
              </div>
            }
          >
            <form
              className="flex flex-wrap items-end gap-3 border-b border-line p-3"
              onSubmit={(e: FormEvent) => {
                e.preventDefault();
                setFilters((f) => ({ ...f, search: searchText }));
              }}
            >
              <Field label="Search" htmlFor="fw-search">
                <Input id="fw-search" value={searchText} onChange={(e) => setSearchText(e.target.value)} placeholder="Rule name" />
              </Field>
              <Field label="Direction" htmlFor="fw-direction">
                <Select id="fw-direction" value={filters.direction} onChange={(e) => setFilters({ ...filters, direction: e.target.value })}>
                  <option value="">Any</option>
                  <option value="Inbound">Inbound</option>
                  <option value="Outbound">Outbound</option>
                </Select>
              </Field>
              <Field label="Action" htmlFor="fw-action">
                <Select id="fw-action" value={filters.action} onChange={(e) => setFilters({ ...filters, action: e.target.value })}>
                  <option value="">Any</option>
                  <option value="Allow">Allow</option>
                  <option value="Block">Block</option>
                </Select>
              </Field>
              <Field label="State" htmlFor="fw-enabled">
                <Select id="fw-enabled" value={filters.enabled} onChange={(e) => setFilters({ ...filters, enabled: e.target.value })}>
                  <option value="">Any</option>
                  <option value="true">Enabled</option>
                  <option value="false">Disabled</option>
                </Select>
              </Field>
              <Button type="submit" size="sm">Search</Button>
              {filtered && (
                <Button
                  type="button"
                  size="sm"
                  variant="ghost"
                  onClick={() => {
                    setFilters(NO_FILTERS);
                    setSearchText("");
                  }}
                >
                  Clear filters
                </Button>
              )}
            </form>
            <InlineError error={rules.error} />
            {rules.data?.failure && <p className="p-3 text-sm text-danger">{failureText(rules.data.failure)}</p>}
            {!rl && !rules.data?.failure && !rules.error && <p className="p-3 text-sm text-muted">Reading the rules…</p>}
            {rl && (
              <>
                <TableWrap className="rounded-none border-0">
                  <table className="table-base">
                    <thead>
                      <tr>
                        <th scope="col">Name</th>
                        <th scope="col">Direction</th>
                        <th scope="col">Action</th>
                        <th scope="col" className="hidden md:table-cell">Profile</th>
                        <th scope="col" className="hidden md:table-cell">Protocol / ports</th>
                        <th scope="col" className="hidden lg:table-cell">Program</th>
                        <th scope="col">Enabled</th>
                        {configure && <th scope="col"><span className="sr-only">Actions</span></th>}
                      </tr>
                    </thead>
                    <tbody>
                      {rl.rules.map((r) => (
                        <tr
                          key={r.name}
                          onContextMenu={
                            configure
                              ? (e) => {
                                  e.preventDefault();
                                  setMenu({ rule: r, anchor: e.currentTarget });
                                }
                              : undefined
                          }
                        >
                          <td className="font-medium">{r.displayName}</td>
                          <td>{r.direction}</td>
                          <td><Badge tone={ACTION_TONE[r.action] ?? "neutral"}>{r.action}</Badge></td>
                          <td className="hidden md:table-cell">{r.profile}</td>
                          <td className="hidden md:table-cell">{portsText(r)}</td>
                          <td className="hidden max-w-[16rem] truncate lg:table-cell" title={r.program}>{r.program}</td>
                          <td><Badge tone={r.enabled ? "ok" : "neutral"}>{r.enabled ? "Yes" : "No"}</Badge></td>
                          {configure && (
                            <td className="whitespace-nowrap text-right">
                              <IconButton label={`Actions for ${r.displayName}`} onClick={(e) => setMenu({ rule: r, anchor: e.currentTarget })}>
                                <MoreHorizontal className="size-4" aria-hidden />
                              </IconButton>
                            </td>
                          )}
                        </tr>
                      ))}
                      {rl.rules.length === 0 && (
                        <tr>
                          <td colSpan={configure ? 8 : 7} className="text-center text-muted">No rules match{filtered ? " these filters" : ""}.</td>
                        </tr>
                      )}
                    </tbody>
                  </table>
                </TableWrap>
                <p className="border-t border-line p-3 text-xs text-muted">
                  {rl.truncated ? `Showing ${rl.returned} of ${rl.total} rules; narrow the list with the filters.` : `${rl.total} rule${rl.total === 1 ? "" : "s"}.`}
                  {st && ` The computer has ${st.rules.total} in all, ${st.rules.enabled} enabled.`}
                </p>
              </>
            )}
          </Card>
        </>
      )}
      {menu && <RowMenu anchor={menu.anchor} label={menu.rule.displayName} items={menuItems(menu.rule)} onClose={() => setMenu(null)} />}
      {dialog?.kind === "create" && <RuleDialog device={device} change={change} onClose={close} onDone={done} />}
      {dialog?.kind === "copy" && <RuleDialog device={device} start={duplicateOf(dialog.rule)} change={change} onClose={close} onDone={done} />}
      {dialog?.kind === "edit" && <RuleDialog device={device} rule={dialog.rule} change={change} onClose={close} onDone={done} />}
      {dialog?.kind === "delete" && <DeleteDialog device={device} rule={dialog.rule} change={change} onClose={close} onDone={done} />}
      {dialog?.kind === "profile" && <ProfileDialog device={device} profile={dialog.profile} change={change} onClose={close} onDone={done} />}
    </ModuleTab>
    </>
  );
}

function portsText(r: FirewallRule): string {
  const parts = [r.protocol];
  if (r.localPort && r.localPort !== "Any") parts.push(`local ${r.localPort}`);
  if (r.remotePort && r.remotePort !== "Any") parts.push(`remote ${r.remotePort}`);
  return parts.join(", ");
}

function ProfileCard({ profile: p, canEdit, onEdit }: { profile: FirewallProfile; canEdit: boolean; onEdit: () => void }) {
  return (
    <Card title={`${p.name} profile`} actions={canEdit && <Button size="sm" aria-label={`Change the ${p.name} profile`} onClick={onEdit}>Change</Button>}>
      <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-sm">
        <dt className="text-muted">Firewall</dt>
        <dd><Badge tone={p.enabled ? "ok" : "danger"}>{p.enabled ? "On" : "Off"}</Badge></dd>
        <dt className="text-muted">Inbound default</dt>
        <dd>{p.defaultInboundAction}</dd>
        <dt className="text-muted">Outbound default</dt>
        <dd>{p.defaultOutboundAction}</dd>
        <dt className="text-muted">Logging</dt>
        <dd>{p.logAllowed || p.logBlocked ? [p.logAllowed && "allowed", p.logBlocked && "blocked"].filter(Boolean).join(" and ") : "Off"}</dd>
      </dl>
    </Card>
  );
}

function DriftCard({ device, canCheck }: { device: Device; canCheck: boolean }) {
  const client = useQueryClient();
  const driftKey = ["firewall-drift", device.id];
  const drift = useQuery({ queryKey: driftKey, queryFn: () => api.get<FirewallDrift>(`/devices/${device.id}/firewall/drift`) });
  const templates = useQuery({
    queryKey: ["firewall-templates", device.organizationId],
    queryFn: () => api.get<List<FirewallTemplate>>("/firewall/templates", { organizationId: device.organizationId }),
  });
  const [chosen, setChosen] = useState("");
  const list = templates.data?.items ?? [];
  const templateId = chosen || drift.data?.templateId || list[0]?.id || "";

  const check = useMutation<FirewallDrift, Error, string>({
    mutationFn: async (id) => {
      // Read the profiles and the enabled rules just now, then compare the stored results.
      await readModule(device.id, `${MODULE}.status`, {}, { maxAgeSeconds: 30 });
      await readModule(device.id, `${MODULE}.rules`, { enabled: true }, { maxAgeSeconds: 30 });
      return api.post<FirewallDrift>(`/devices/${device.id}/firewall/drift`, { templateId: id });
    },
    onSuccess: (d) => client.setQueryData(driftKey, d),
  });

  const d = check.data ?? drift.data;
  const status = d?.status ?? "unchecked";
  return (
    <Card
      title="Policy drift"
      actions={
        canCheck &&
        list.length > 0 && (
          <div className="flex items-center gap-2">
            <label htmlFor="fw-template" className="sr-only">Template</label>
            <Select id="fw-template" value={templateId} onChange={(e) => setChosen(e.target.value)}>
              {list.map((t) => (
                <option key={t.id} value={t.id}>{t.name}</option>
              ))}
            </Select>
            <Button size="sm" loading={check.isPending} disabled={!templateId} onClick={() => check.mutate(templateId)}>Check now</Button>
          </div>
        )
      }
    >
      <div className="flex flex-col gap-3">
        <div className="flex flex-wrap items-center gap-3 text-sm">
          <Badge tone={DRIFT_TONE[status] ?? "neutral"}>{DRIFT_TEXT[status] ?? status}</Badge>
          {d?.templateName && status !== "unchecked" && <span className="text-muted">Template: {d.templateName}</span>}
          {d?.checkedAt && <span className="text-muted">Checked {formatRelative(d.checkedAt)}</span>}
        </div>
        {check.error && <p role="alert" className="text-sm text-danger">{errorMessage(check.error)}</p>}
        {d?.incomplete && <p className="text-xs text-muted">The rule list was cut off, so a rule reported missing may exist.</p>}
        {d && d.findings.length > 0 && (
          <ul className="flex flex-col gap-1 text-sm">
            {d.findings.map((f, i) => (
              <li key={i}>
                <Badge tone={f.kind === "forbidden" || f.kind === "missing" ? "danger" : "warn"}>{f.kind}</Badge> <strong>{f.subject}</strong>
                <span className="text-muted"> — {f.detail}</span>
              </li>
            ))}
          </ul>
        )}
        {templates.isSuccess && list.length === 0 && (
          <p className="text-sm text-muted">This organization has no firewall templates yet, so there is nothing to compare this computer with.</p>
        )}
      </div>
    </Card>
  );
}

type Change = ReturnType<typeof useWinmodChange>;
interface DialogProps {
  device: Device;
  change: Change;
  onClose: () => void;
  onDone: (msg: string) => void;
}

async function readOrThrow<T>(deviceId: string, action: string, params: Record<string, unknown>): Promise<T> {
  const out = await readModule<T>(deviceId, action, params, { maxAgeSeconds: 60 });
  if (out.failure) throw new Error(failureText(out.failure));
  if (!out.data) throw new Error(out.lost ?? "The computer did not answer.");
  return out.data;
}

/** What the computer offers for a rule's Program, Service and adapter fields; read when the form opens. */
function useWinHost(device: Device) {
  const choices = useWinmodRead<FirewallChoices>(device.id, `${MODULE}.choices`, {});
  const programs = useWinmodRead<FirewallPrograms>(device.id, `${MODULE}.programs`, { limit: 500 });
  const list = programs.data?.data?.programs;
  const waiting = !programs.data?.data && !programs.data?.failure && !programs.error;
  const host = useMemo<WinHost>(
    () => ({
      programs: list ?? [],
      programsLoading: waiting,
      programFiles: (folder) => readOrThrow<FirewallProgramFiles>(device.id, `${MODULE}.program_files`, { folder }),
      browse: (path) => readOrThrow<FirewallBrowse>(device.id, `${MODULE}.browse`, path ? { path } : {}),
    }),
    [device.id, list, waiting],
  );
  return { host, choices: choices.data?.data ?? null };
}

function RuleDialog({ device, rule, start, change, onClose, onDone }: DialogProps & { rule?: FirewallRule; start?: WinRuleValues }) {
  const editing = !!rule;
  const [f, setF] = useState<WinRuleValues>(rule ? winValuesFrom(rule) : (start ?? BLANK_WIN));
  // The other rules of a library entry (an entry such as Remote Desktop has a TCP and a UDP rule).
  const [more, setMore] = useState<WinRuleValues[]>([]);
  const { host, choices } = useWinHost(device);
  const hostPorts = useHostPorts(device.id);
  const problems = winProblems(f);

  const submit = async () => {
    // A rule EasyRMM did not add is changed behind the revert window: the computer arms it first, then the change is made.
    const foreign = !!rule?.viaChange;
    const action = rule ? `${MODULE}.${foreign ? "foreign_update" : "rule_update"}` : `${MODULE}.rule_create`;
    try {
      for (const v of [f, ...more]) {
        const params: Record<string, unknown> = { ...winParams(v, rule) };
        if (foreign && rule) {
          params.ruleId = rule.name;
          params.opId = crypto.randomUUID();
        }
        await change.mutateAsync({ action, params, confirm: `${action}:${rule?.displayName ?? params.displayName}` });
      }
      onDone(foreign ? "Firewall rule changed. It goes back in 3 minutes unless you keep it." : rule ? "Firewall rule updated." : more.length ? `${more.length + 1} firewall rules created.` : "Firewall rule created.");
    } catch {
      // shown inline
    }
  };

  return (
    <Dialog
      open
      onClose={onClose}
      size="lg"
      title={editing ? "Change firewall rule" : "Create firewall rule"}
      description={`${editing ? "Change a rule" : "Add a rule"} on ${device.name}. A rule that Group Policy owns cannot be changed here.`}
    >
      {!editing && (
        <div className="mb-3">
          <LibraryPicker
            platform="windows"
            ports={hostPortsFrom({ ssh: choices?.sshPorts, rdp: choices?.rdpPorts }, hostPorts)}
            onPick={(entry, rules) => {
              const [first, ...rest] = rules.map((r) => winValuesFromLibrary(entry.label, r));
              if (first) setF(first);
              setMore(rest);
            }}
          />
          {more.length > 0 && <p className="mt-1 text-xs text-muted">This also creates {more.length} more rule{more.length === 1 ? "" : "s"}: {more.map((m) => m.displayName).join(", ")}.</p>}
        </div>
      )}
      <WindowsRuleForm values={f} onChange={setF} choices={choices} host={host} editing={editing} />
      {problems.map((p) => (
        <p key={p} role="alert" className="mt-2 text-sm text-danger">{p}</p>
      ))}
      <InlineError error={change.error} />
      <div className="mt-4 flex justify-end gap-2 border-t border-line pt-3">
        <Button onClick={onClose} disabled={change.isPending}>Cancel</Button>
        <Button variant="primary" loading={change.isPending} disabled={!f.displayName.trim() || problems.length > 0} onClick={submit}>
          {editing ? "Save changes" : "Create rule"}
        </Button>
      </div>
    </Dialog>
  );
}

function DeleteDialog({ device, rule, change, onClose, onDone }: DialogProps & { rule: FirewallRule }) {
  const submit = async () => {
    try {
      const foreign = !!rule.viaChange;
      const action = `${MODULE}.${foreign ? "foreign_delete" : "rule_delete"}`;
      const params: Record<string, unknown> = { displayName: rule.displayName, ruleId: rule.name };
      if (foreign) params.opId = crypto.randomUUID();
      await change.mutateAsync({ action, params, confirm: `${action}:${rule.displayName}` });
      onDone(foreign ? "Firewall rule deleted. It comes back in 3 minutes unless you keep the change." : "Firewall rule deleted.");
    } catch {
      // shown inline
    }
  };
  return (
    <Dialog open onClose={onClose} title="Delete firewall rule" description={`This removes “${rule.displayName}” from ${device.name}.`}>
      <p className="text-sm text-muted">Traffic that this rule allowed or blocked is then handled by the other rules and the profile defaults.</p>
      <InlineError error={change.error} />
      <div className="mt-4 flex justify-end gap-2 border-t border-line pt-3">
        <Button onClick={onClose} disabled={change.isPending}>Cancel</Button>
        <Button variant="danger" loading={change.isPending} onClick={submit}>Delete rule</Button>
      </div>
    </Dialog>
  );
}

function ProfileDialog({ device, profile, change, onClose, onDone }: DialogProps & { profile: FirewallProfile }) {
  const [enabled, setEnabled] = useState(profile.enabled);
  const [inbound, setInbound] = useState(profile.defaultInboundAction);
  const [outbound, setOutbound] = useState(profile.defaultOutboundAction);
  const params: Record<string, unknown> = { profile: profile.name };
  if (enabled !== profile.enabled) params.enabled = enabled;
  if (inbound !== profile.defaultInboundAction) params.defaultInboundAction = inbound;
  if (outbound !== profile.defaultOutboundAction) params.defaultOutboundAction = outbound;
  const changed = Object.keys(params).length > 1;
  const weakens = (profile.enabled && !enabled) || (profile.defaultInboundAction !== "Allow" && inbound === "Allow");

  const submit = async () => {
    try {
      await change.mutateAsync({ action: `${MODULE}.profile_set`, params, confirm: `${MODULE}.profile_set:${profile.name}` });
      onDone(`${profile.name} profile updated.`);
    } catch {
      // shown inline
    }
  };
  return (
    <Dialog open onClose={onClose} title={`Change the ${profile.name} profile`} description={`The ${profile.name} firewall profile on ${device.name}.`}>
      <div className="space-y-3">
        <label className="inline-flex items-center gap-2 text-sm">
          <input type="checkbox" checked={enabled} onChange={(e) => setEnabled(e.target.checked)} /> Firewall is on
        </label>
        <Field label="Inbound default" htmlFor="fwp-in">
          <Select id="fwp-in" value={inbound} onChange={(e) => setInbound(e.target.value)}>
            <option value="Block">Block</option>
            <option value="Allow">Allow</option>
          </Select>
        </Field>
        <Field label="Outbound default" htmlFor="fwp-out">
          <Select id="fwp-out" value={outbound} onChange={(e) => setOutbound(e.target.value)}>
            <option value="Allow">Allow</option>
            <option value="Block">Block</option>
          </Select>
        </Field>
        {weakens && <p role="alert" className="text-sm text-warn">This makes the computer more exposed: it turns the firewall off or allows inbound traffic by default.</p>}
      </div>
      <InlineError error={change.error} />
      <div className="mt-4 flex justify-end gap-2 border-t border-line pt-3">
        <Button onClick={onClose} disabled={change.isPending}>Cancel</Button>
        <Button variant="primary" loading={change.isPending} disabled={!changed} onClick={submit}>Apply</Button>
      </div>
    </Dialog>
  );
}
