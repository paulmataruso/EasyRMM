import { useState } from "react";
import { useApi } from "../../../api/hooks";
import { api } from "../../../api/client";
import type { Device } from "../../../api/types";
import { useAuth } from "../../../auth/AuthContext";
import { Dialog } from "../../../components/Dialog";
import { Alert, Badge, Button, Card, InlineError, KeyValueList, SelectField, TableWrap, TextField, TextareaField } from "../../../components/ui";
import { ModuleTab } from "./ModuleTab";
import { RsopCard } from "./RsopCard";
import { SkeletonKeyValue, SkeletonTable } from "./skeletons";
import { failureText, useWinmodRead } from "./winmod";
import { GpoChangeDialog } from "./roles/gpo/GpoChange";
import { TemplatesPanel } from "./roles/gpo/TemplatesPanel";
import { MODULE } from "./roles/gpo/gpoText";
import { valueText, type DiffLine, type SecuritySetting } from "./roles/gpo/editing";
import type { Gpo } from "./roles/gpo/types";

interface LocalStatus {
  computer: string; domainJoined: boolean; domain: string; domainRole: number; productType: number; machinePolicyFile: boolean; userPolicyFile: boolean; secedit: boolean;
}
interface LocalSecurity { domainJoined: boolean; settings: SecuritySetting[]; wellKnown: { sid: string; name: string }[] }
interface LocalPlan { inf: string; infSha256: string; diff: DiffLine[] }

/** What the template pages call the computer's own policy where they take a GPO. */
const LOCAL: Gpo = {
  id: "local", name: "This computer's local policy", status: "AllSettingsEnabled", description: "", owner: "", created: null, modified: null,
  computer: { directory: 0, sysvol: 0 }, user: { directory: 0, sysvol: 0 }, wmiFilter: "", default: false, linkCount: 0, links: [],
};

const SID = /^\*?S-1-\d{1,3}(-\d{1,10}){1,15}$/;
const lines = (s: string) => s.split(/\r?\n/).map((l) => l.trim()).filter(Boolean);

function SettingDialog({ device, setting, onClose }: { device: Device; setting: SecuritySetting; onClose: () => void }) {
  const [value, setValue] = useState(() => (setting.kind === "principals" ? ((setting.value as string[] | null) ?? []).map((p) => p.replace(/^\*/, "")).join("\n") : setting.present && setting.value !== null ? String(setting.value) : setting.kind === "enum" ? String(setting.options?.[0]?.value ?? 0) : ""));
  const [plan, setPlan] = useState<LocalPlan | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const n = Number(value);
  const err =
    setting.kind === "principals" ? (lines(value).find((p) => !SID.test(p)) ? "Each line is a security identifier (SID), such as S-1-5-32-544." : undefined)
    : setting.kind === "text" ? (setting.max && value.length > setting.max ? `At most ${setting.max} characters.` : undefined)
    : setting.kind === "enum" ? undefined
    : value.trim() === "" || !Number.isInteger(n) ? "Give a whole number." : setting.min !== undefined && n < setting.min ? `At least ${setting.min}.` : setting.max !== undefined && n > setting.max ? `At most ${setting.max}.` : undefined;
  const wire = setting.kind === "principals" ? lines(value) : setting.kind === "text" ? value : n;
  async function review() {
    setBusy(true);
    setError(null);
    try {
      setPlan(await api.post<LocalPlan>(`/devices/${device.id}/gpo/local/security/plan`, { settings: [{ id: setting.id, value: wire }] }));
    } catch (e) {
      setError(e);
    } finally {
      setBusy(false);
    }
  }
  if (plan) {
    return (
      <GpoChangeDialog device={device} title={setting.label} description="This computer's local security policy" label="Apply" onClose={onClose}
        op={{ action: "local_secedit_apply", params: { inf: plan.inf, infSha256: plan.infSha256 }, subject: `${device.name}: ${setting.label}` }}>
        <p className="text-sm">These settings change in the computer&apos;s local security policy, through Microsoft&apos;s secedit:</p>
        <ul className="rounded border border-line p-2 font-mono text-xs">
          {plan.diff.map((d, i) => <li key={i} className={d.op === "+" ? "text-ok" : "text-danger"}>{d.op} {d.text}</li>)}
        </ul>
        <Alert tone="info">This changes the computer&apos;s local security database. It shows in the local security policy tool but is not a Group Policy object. The new setting is read back afterwards.</Alert>
      </GpoChangeDialog>
    );
  }
  return (
    <Dialog open onClose={onClose} title={setting.label} description={setting.group}
      footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" loading={busy} disabled={Boolean(err)} onClick={() => void review()}>Review and apply…</Button></>}>
      <div className="flex flex-col gap-3">
        {setting.help && <p className="text-sm text-muted">{setting.help}</p>}
        {setting.kind === "enum" && <SelectField label="Value" value={value} onChange={(e) => setValue(e.target.value)}>{(setting.options ?? []).map((o) => <option key={o.value} value={o.value}>{o.label}</option>)}</SelectField>}
        {setting.kind === "bool" && <SelectField label="Value" value={value === "" ? "0" : value} onChange={(e) => setValue(e.target.value)}><option value="1">Enabled</option><option value="0">Disabled</option></SelectField>}
        {(setting.kind === "int" || setting.kind === "text") && <TextField label={setting.unit ? `Value (${setting.unit})` : "Value"} value={value} onChange={(e) => setValue(e.target.value)} error={value !== "" ? err : undefined} />}
        {setting.kind === "principals" && <TextareaField label="Who has this right (one SID per line)" rows={4} value={value} onChange={(e) => setValue(e.target.value)} error={value !== "" ? err : undefined} hint="Leave empty for no one." />}
        <InlineError error={error} />
      </div>
    </Dialog>
  );
}

/**
 * The local policy editor (ADR-0083 section 6): a computer's own policy. It is offered to change only on a computer that is not joined to
 * a domain (a domain's GPO would override it). The Security Settings are read with Microsoft's secedit and changed with it; the computer's
 * own administrative templates are shown with the state of its local policy files, read only.
 */
export function LocalPolicyTab({ device }: { device: Device }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const canEdit = canAt("gpo.manage", at);
  const status = useWinmodRead<LocalStatus>(device.id, `${MODULE}.local_status`, {});
  const read = useWinmodRead<unknown>(device.id, `${MODULE}.local_secedit_read`, {});
  const st = status.data?.data ?? null;
  const ready = Boolean(read.data?.data);
  const model = useApi<LocalSecurity>(ready ? `/devices/${device.id}/gpo/local/security` : null, { at: read.data?.finishedAt ?? "" });
  const [open, setOpen] = useState<SecuritySetting | null>(null);
  const [match, setMatch] = useState("");
  const names = Object.fromEntries((model.data?.wellKnown ?? []).map((w) => [w.sid, w.name]));
  const joined = st?.domainJoined === true;
  const shown = (model.data?.settings ?? []).filter((s) => match.trim() === "" || `${s.label} ${s.group}`.toLowerCase().includes(match.trim().toLowerCase()));
  const groups = Array.from(new Set(shown.map((s) => s.group)));
  return (
    <ModuleTab
      name="Local policy"
      asOf={st ? (status.data?.finishedAt ?? null) : null}
      refreshing={status.isFetching}
      loading={!st && !status.data?.failure && !status.data?.lost && !status.error}
      skeleton={<><SkeletonKeyValue title="This computer" rows={4} /><SkeletonTable title="Security settings" columns={3} rows={5} /></>}
      offline={status.data?.offline}
      unavailable={status.data?.failure ? failureText(status.data.failure) : (status.data?.lost ?? undefined)}
    >
      <InlineError error={status.error} />
      {st && (
        <>
          <Card title="This computer's own policy">
            <KeyValueList items={[
              ["Computer", st.computer],
              ["Joined to a domain", <Badge key="j" tone={joined ? "warn" : "ok"}>{joined ? `Yes, ${st.domain}` : "No"}</Badge>],
              ["Local registry policy files", `${st.machinePolicyFile ? "computer" : ""}${st.machinePolicyFile && st.userPolicyFile ? ", " : ""}${st.userPolicyFile ? "user" : st.machinePolicyFile ? "" : "none"}`],
            ]} />
            {joined ? (
              <Alert tone="warn" className="mt-3" title="This view only reads">
                This computer is joined to a domain, whose Group Policy overrides its local policy where they differ. Change the domain&apos;s GPO instead (from the domain controller), or
                make the setting here only on a computer outside a domain. Only the computer&apos;s own policy is shown. The local policies for Administrators, for non-Administrators and for one user are not offered.
              </Alert>
            ) : (
              <p className="mt-3 text-xs text-muted">Only the computer-wide local policy is offered; the local policies for Administrators, for non-Administrators and for one user are not.</p>
            )}
          </Card>
          <RsopCard device={device} />
          <Card title="Security settings" padded={false}>
            <InlineError error={read.error ?? model.error} />
            {read.data?.failure && <Alert tone="warn" className="m-3">{failureText(read.data.failure)}</Alert>}
            {!model.data && !read.data?.failure && <SkeletonTable columns={3} rows={5} />}
            {model.data && (
              <div className="flex flex-col gap-3 p-4">
                <TextField label="Find a setting" value={match} onChange={(e) => setMatch(e.target.value)} />
                {groups.map((g) => (
                  <section key={g} aria-label={g}>
                    <h4 className="mb-1 text-sm font-semibold">{g}</h4>
                    <TableWrap><table className="table-base"><tbody>
                      {shown.filter((s) => s.group === g).map((s) => (
                        <tr key={s.id}>
                          <td className="w-1/2">{s.label}</td>
                          <td className="break-words">{s.present ? valueText(s, names) : <Badge>Not set</Badge>}</td>
                          <td className="text-right">{canEdit && !joined && <Button size="sm" variant="ghost" onClick={() => setOpen(s)}>Change</Button>}</td>
                        </tr>
                      ))}
                    </tbody></table></TableWrap>
                  </section>
                ))}
              </div>
            )}
          </Card>
          <TemplatesPanel device={device} gpo={LOCAL} writable={!joined} canEdit={canEdit} local />
        </>
      )}
      {open && <SettingDialog device={device} setting={open} onClose={() => setOpen(null)} />}
    </ModuleTab>
  );
}
