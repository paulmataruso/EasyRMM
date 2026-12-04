import { useState } from "react";
import { History, Pencil, Plus, Send, Trash2 } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation, useOrganizations } from "../../api/hooks";
import type { SyslogDestination, SyslogDestinationInput, SyslogDestinationTest, SyslogTransport } from "../../api/types";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, EmptyState, ErrorState, InlineError, Mono, SelectField, Spinner, TableWrap, TextField, TextareaField, type Tone } from "../../components/ui";
import { formatDateTime, formatNumber, formatRelative } from "../../lib/format";

const DEFAULT_PORT: Record<SyslogTransport, number> = { tls: 6514, tcp: 514, udp: 514, relp: 2514, relps: 6514 };

const FACILITIES: [number, string][] = [
  [13, "log audit (13)"],
  [4, "auth (4)"],
  [10, "authpriv (10)"],
  ...Array.from({ length: 8 }, (_, i): [number, string] => [16 + i, `local${i} (${16 + i})`]),
];

const FIELDS = ["name", "transport", "host", "port", "facility", "logFacility", "carriesAudit", "caCert", "clientCert", "clientKey", "startFrom", "logSources", "logOrganizations"];

/** Whose destinations a tab shows: the platform's (super administrators), or one organization's own. */
export type DestinationOwner = { kind: "platform" } | { kind: "organization"; id: string };

const baseOf = (o: DestinationOwner) => (o.kind === "platform" ? "/syslog-destinations" : `/organizations/${o.id}/syslog-destinations`);

/**
 * The list of syslog destinations (ADR-0023, ADR-0060): the audit log and device logs go to each, as they are written.
 * The platform's belong to super administrators; an organization keeps its own, for its device logs only, and one on a
 * private address waits for a super administrator's approval.
 */
export function SyslogDestinationsTab({ owner }: { owner: DestinationOwner }) {
  const base = baseOf(owner);
  const list = useApi<{ items: SyslogDestination[] }>(base, undefined, { refetchInterval: 10_000 });
  const [editing, setEditing] = useState<SyslogDestination | "new" | null>(null);
  const [removing, setRemoving] = useState<SyslogDestination | null>(null);
  const [watching, setWatching] = useState<SyslogDestination | null>(null);
  const toast = useToast();
  const remove = useApiMutation((d: SyslogDestination) => api.del(`${base}/${d.id}`), {
    invalidate: [base, "/audit", "/syslog-destinations/organization-owned"],
    onSuccess: () => {
      toast.success("Removed.");
      setRemoving(null);
    },
  });
  if (list.isPending) return <Spinner />;
  if (list.isError) return <ErrorState error={list.error} onRetry={() => void list.refetch()} />;
  const items = list.data.items;
  return (
    <div className="flex flex-col gap-5">
      <Card
        title="Destinations"
        actions={
          <Button variant="primary" icon={<Plus className="size-3.5" aria-hidden />} onClick={() => setEditing("new")}>
            Add destination
          </Button>
        }
        padded={items.length === 0}
      >
        {items.length === 0 ? (
          <EmptyState compact title="No destinations yet">
            {owner.kind === "platform"
              ? "Add your syslog server or SIEM to have it receive the audit log, your devices' logs, or both."
              : "Add your syslog server or SIEM to have it receive this organization's device logs."}
          </EmptyState>
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="data-table">
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Where</th>
                  <th>Carries</th>
                  <th>State</th>
                  <th className="text-right">
                    <span className="sr-only">Actions</span>
                  </th>
                </tr>
              </thead>
              <tbody>
                {items.map((d) => (
                  <DestinationRow key={d.id} d={d} onEdit={() => setEditing(d)} onRemove={() => setRemoving(d)} onDeliveries={() => setWatching(d)} />
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      {editing && (
        <DestinationForm
          key={editing === "new" ? "new" : editing.id}
          owner={owner}
          existing={editing === "new" ? null : editing}
          onDone={() => setEditing(null)}
        />
      )}
      {owner.kind === "platform" && <OrganizationOwned />}
      {watching && <DeliveriesDialog base={base} d={watching} onClose={() => setWatching(null)} />}
      <ConfirmDialog
        open={removing !== null}
        onClose={() => setRemoving(null)}
        onConfirm={() => removing && remove.mutate(removing)}
        title={`Remove ${removing?.name ?? "this destination"}?`}
        confirmLabel="Remove"
        loading={remove.isPending}
        error={remove.error}
      >
        It stops receiving at once. Its device log position is forgotten; one added again starts from the newest logs.
      </ConfirmDialog>
    </div>
  );
}

function state(d: SyslogDestination): { label: string; tone: Tone } {
  if (d.status.stopping) return { label: "Sending its last records", tone: "info" };
  if (!d.enabled) return { label: "Off", tone: "neutral" };
  if (d.status.failingSince) return { label: "Failing", tone: "danger" };
  if (d.status.lastErrorAt && (!d.status.lastSentAt || Date.parse(d.status.lastErrorAt) > Date.parse(d.status.lastSentAt))) return { label: "Failing", tone: "danger" };
  if (d.status.backlog > 500) return { label: "Catching up", tone: "info" };
  return { label: "Sending", tone: "ok" };
}

function When({ at }: { at?: string }) {
  return at ? <span title={formatDateTime(at)}>{formatRelative(at)}</span> : null;
}

/** What went to a destination lately: each batch sent or failed, and each test message (ADR-0060, Forwarding). */
function DeliveriesDialog({ base, d, onClose }: { base: string; d: SyslogDestination; onClose: () => void }) {
  const list = useApi<{ items: { at: string; kind: "test" | "audit" | "logs"; ok: boolean; events: number; message?: string }[] }>(`${base}/${d.id}/deliveries`, undefined, { refetchInterval: 10_000 });
  const kinds = { test: "Test message", audit: "Audit log", logs: "Device logs" };
  return (
    <Dialog open onClose={onClose} title={`Recent deliveries to ${d.name}`} description="The last 50 attempts. A failure that repeats is shown once. Send a test message from Edit." size="md">
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} />
      ) : list.data.items.length === 0 ? (
        <p className="py-4 text-center text-sm text-muted">Nothing has been sent to this destination yet.</p>
      ) : (
        <TableWrap>
          <table className="data-table" aria-label="Recent deliveries">
            <thead>
              <tr>
                <th>When</th>
                <th>What</th>
                <th>Result</th>
              </tr>
            </thead>
            <tbody>
              {list.data.items.map((x, i) => (
                <tr key={`${x.at}/${i}`}>
                  <td>
                    <When at={x.at} />
                  </td>
                  <td>
                    {kinds[x.kind]}
                    {x.events > 0 && <span className="block text-xs text-muted">{formatNumber(x.events)} events</span>}
                  </td>
                  <td>
                    <Badge tone={x.ok ? "ok" : "danger"}>{x.ok ? "Delivered" : "Failed"}</Badge>
                    {x.message && <span className="block max-w-sm break-words text-xs text-muted">{x.message}</span>}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
    </Dialog>
  );
}

function DestinationRow({ d, onEdit, onRemove, onDeliveries }: { d: SyslogDestination; onEdit: () => void; onRemove: () => void; onDeliveries: () => void }) {
  const st = state(d);
  return (
    <tr>
      <td className="font-medium">{d.name}</td>
      <td>
        <Mono>
          {d.host}:{d.port}
        </Mono>
        <span className="block text-xs text-muted">{d.transport.toUpperCase()}</span>
      </td>
      <td>
        <span className="flex flex-wrap gap-1">
          {d.carriesAudit && <Badge tone="neutral">Audit log</Badge>}
          {d.carriesLogs && <Badge tone="neutral">Device logs</Badge>}
        </span>
      </td>
      <td>
        <Badge tone={st.tone}>{st.label}</Badge>
        {d.status.lastError && st.tone === "danger" && <span className="block max-w-sm break-words text-xs text-danger">{d.status.lastError}</span>}
        {d.carriesAudit && d.enabled && d.status.backlog > 0 && (
          <span className="block text-xs text-muted">
            {formatNumber(d.status.backlog)}
            {d.status.backlogMore ? "+" : ""} audit records waiting
          </span>
        )}
        {d.carriesLogs && d.status.gapEvents > 0 && (
          <span className="block text-xs text-warn">
            {formatNumber(d.status.gapEvents)} device log events missed, <When at={d.status.gapAt} />
          </span>
        )}
        {d.carriesLogs && d.enabled && d.status.logsSince && (
          <span className="block text-xs text-muted">
            Device logs from <When at={d.status.logsSince} />
          </span>
        )}
        {d.organizationId && !d.privateApproved && isPrivateHost(d.host) && <span className="block text-xs text-warn">Waits for a private address to be approved</span>}
        <span className="block text-xs text-muted">
          {d.status.lastSentAt || d.status.logsLastSentAt ? (
            <>
              Last sent <When at={[d.status.lastSentAt, d.status.logsLastSentAt].filter(Boolean).sort().pop()} />
            </>
          ) : (
            "Nothing sent yet"
          )}
        </span>
      </td>
      <td className="whitespace-nowrap text-right">
        <Button size="sm" icon={<History className="size-3.5" aria-hidden />} onClick={onDeliveries} aria-label={`Recent deliveries to ${d.name}`}>
          Deliveries
        </Button>{" "}
        <Button size="sm" icon={<Pencil className="size-3.5" aria-hidden />} onClick={onEdit} aria-label={`Edit ${d.name}`}>
          Edit
        </Button>{" "}
        <Button size="sm" icon={<Trash2 className="size-3.5" aria-hidden />} onClick={onRemove} aria-label={`Remove ${d.name}`}>
          Remove
        </Button>
      </td>
    </tr>
  );
}

/** Whether a host is an IP address on a private or loopback range (names are judged when dialled). */
export function isPrivateHost(h: string): boolean {
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(h);
  if (!m) return h === "::1" || /^(fc|fd)/i.test(h);
  const [a, b] = [Number(m[1]), Number(m[2])];
  return a === 10 || a === 127 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || a === 0;
}

interface FormState {
  name: string;
  enabled: boolean;
  transport: SyslogTransport;
  host: string;
  port: string;
  facility: string;
  caCert: string;
  clientCert: string;
  clientKey: string;
  carriesAudit: boolean;
  carriesLogs: boolean;
  logOrganizations: string[];
  logSources: string;
  logFacility: string;
  logSensitive: boolean;
  startFrom: "now" | "beginning";
}

function initial(d: SyslogDestination | null, platform: boolean): FormState {
  return {
    name: d?.name ?? "",
    enabled: d?.enabled ?? true,
    transport: d?.transport ?? "tls",
    host: d?.host ?? "",
    port: String(d?.port ?? 6514),
    facility: String(d?.facility ?? 13),
    caCert: d?.caCert ?? "",
    clientCert: d?.clientCert ?? "",
    clientKey: "",
    carriesAudit: d ? d.carriesAudit : platform,
    carriesLogs: d ? d.carriesLogs : true,
    logOrganizations: d?.logOrganizations ?? [],
    logSources: (d?.logSources ?? []).join(", "),
    logFacility: String(d?.logFacility ?? 16),
    logSensitive: d?.logSensitive ?? true,
    startFrom: "beginning",
  };
}

function DestinationForm({ owner, existing, onDone }: { owner: DestinationOwner; existing: SyslogDestination | null; onDone: () => void }) {
  const toast = useToast();
  const base = baseOf(owner);
  const platform = owner.kind === "platform";
  const [form, setForm] = useState<FormState>(() => initial(existing, platform));
  const set = <K extends keyof FormState>(key: K, value: FormState[K]) => setForm((f) => ({ ...f, [key]: value }));
  const orgs = useOrganizations();
  const tls = form.transport === "tls" || form.transport === "relps";
  const keyStored = !!existing && existing.clientKeySet && form.clientCert.trim() === existing.clientCert.trim() && form.clientCert.trim() !== "";
  const turningOnAudit = form.carriesAudit && form.enabled && !(existing && existing.enabled && existing.carriesAudit);

  const input = (): SyslogDestinationInput => ({
    name: form.name.trim(),
    enabled: form.enabled,
    transport: form.transport,
    host: form.host.trim(),
    port: Number(form.port) || 0,
    facility: Number(form.facility),
    caCert: tls ? form.caCert : "",
    clientCert: tls ? form.clientCert : "",
    clientKey: tls ? form.clientKey : "",
    carriesAudit: platform && form.carriesAudit,
    carriesLogs: form.carriesLogs,
    logOrganizations: platform ? form.logOrganizations : [],
    logSources: form.logSources
      .split(/[\s,]+/)
      .map((s) => s.trim())
      .filter(Boolean),
    logFacility: Number(form.logFacility),
    logSensitive: form.logSensitive,
    startFrom: turningOnAudit ? form.startFrom : "",
  });

  const save = useApiMutation(
    (body: SyslogDestinationInput) => (existing ? api.put<SyslogDestination>(`${base}/${existing.id}`, body) : api.post<SyslogDestination>(base, body)),
    {
      invalidate: [base, "/audit", "/syslog-destinations/organization-owned"],
      onSuccess: (d) => {
        toast.success(d.enabled ? `Saved. Sending to ${d.host}:${d.port}.` : "Saved. It is off.");
        onDone();
      },
    },
  );
  const test = useApiMutation((body: SyslogDestinationInput) => api.post<SyslogDestinationTest>(`${base}/test`, { ...body, id: existing?.id }), { invalidate: ["/audit"] });
  const error = save.error ?? test.error;
  const err = (field: string) => fieldError(error, field);
  const changeTransport = (t: SyslogTransport) =>
    setForm((f) => ({ ...f, transport: t, port: f.port === "" || Number(f.port) === DEFAULT_PORT[f.transport] ? String(DEFAULT_PORT[t]) : f.port, carriesLogs: t === "udp" ? false : f.carriesLogs }));

  return (
    <Card title={existing ? `Edit ${existing.name}` : "Add a destination"}>
      <form
        className="space-y-4"
        noValidate
        onSubmit={(e) => {
          e.preventDefault();
          test.reset();
          save.mutate(input());
        }}
      >
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <TextField label="Name" hint="How this destination is listed." value={form.name} onChange={(e) => set("name", e.target.value)} error={err("name")} required />
          <label className="flex items-center gap-2.5 self-end pb-2 text-sm">
            <input type="checkbox" checked={form.enabled} onChange={(e) => set("enabled", e.target.checked)} className="size-4 accent-accent" />
            <span className="font-medium">Send to it</span>
          </label>
        </div>

        <div className="grid grid-cols-1 gap-3 sm:grid-cols-[1fr_7rem]">
          <TextField
            label="Collector"
            hint="Host name or IP address of your syslog server or SIEM."
            placeholder="siem.example.com"
            value={form.host}
            onChange={(e) => set("host", e.target.value)}
            error={err("host")}
            autoComplete="off"
            spellCheck={false}
            required
          />
          <TextField
            label="Port"
            inputMode="numeric"
            value={form.port}
            onChange={(e) => set("port", e.target.value.replace(/\D/g, "").slice(0, 5))}
            error={err("port")}
            required
          />
        </div>
        {!platform && isPrivateHost(form.host.trim()) && (
          <Alert tone="warn">A private address works only after a super administrator approves it. Until then nothing is sent to it.</Alert>
        )}

        <SelectField
          label="Transport"
          value={form.transport}
          onChange={(e) => changeTransport(e.target.value as SyslogTransport)}
          error={err("transport")}
          hint={
            form.transport === "udp"
              ? "No delivery confirmation and no encryption, and it carries the audit log only. Use only on a network you trust."
              : form.transport === "tcp" || form.transport === "relp"
                ? "Not encrypted: records cross the network in clear text."
                : "Encrypted, and the collector's certificate is checked."
          }
        >
          <option value="tls">TLS (RFC 5425)</option>
          <option value="tcp">TCP (RFC 6587)</option>
          <option value="udp">UDP (RFC 5426)</option>
          <option value="relp">RELP</option>
          <option value="relps">RELP + TLS</option>
        </SelectField>

        <fieldset className="space-y-2 rounded-md border border-line p-3">
          <legend className="px-1 text-xs font-medium text-muted">What it carries</legend>
          {platform && (
            <label className="flex items-start gap-2.5 text-sm">
              <input type="checkbox" checked={form.carriesAudit} onChange={(e) => set("carriesAudit", e.target.checked)} className="mt-0.5 size-4 accent-accent" />
              <span>
                <span className="font-medium">The audit log</span>
                <span className="block text-muted">Every record, in order: sign-ins, remote sessions, scripts, changes to settings.</span>
              </span>
            </label>
          )}
          <label className="flex items-start gap-2.5 text-sm">
            <input type="checkbox" checked={form.carriesLogs} disabled={form.transport === "udp"} onChange={(e) => set("carriesLogs", e.target.checked)} className="mt-0.5 size-4 accent-accent" />
            <span>
              <span className="font-medium">Device logs</span>
              <span className="block text-muted">
                What the collector keeps from your computers: sign-ins, process and system events. Each event goes with its computer, site and organization.
              </span>
            </span>
          </label>
          {err("carriesAudit") && <p className="text-xs text-danger">{err("carriesAudit")}</p>}
        </fieldset>

        {platform && form.carriesAudit && (
          <SelectField label="Audit log facility" value={form.facility} onChange={(e) => set("facility", e.target.value)} error={err("facility")}>
            {FACILITIES.map(([v, label]) => (
              <option key={v} value={v}>
                {label}
              </option>
            ))}
          </SelectField>
        )}

        {form.carriesLogs && (
          <div className="space-y-3">
            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
              <SelectField label="Device logs facility" value={form.logFacility} onChange={(e) => set("logFacility", e.target.value)} error={err("logFacility")}>
                {FACILITIES.map(([v, label]) => (
                  <option key={v} value={v}>
                    {label}
                  </option>
                ))}
              </SelectField>
              <TextField
                label="Only these sources"
                hint="Leave empty for every source. For example windows.security, linux.auth."
                value={form.logSources}
                onChange={(e) => set("logSources", e.target.value)}
                error={err("logSources")}
                spellCheck={false}
              />
            </div>
            <label className="flex items-start gap-2.5 text-sm">
              <input type="checkbox" checked={form.logSensitive} onChange={(e) => set("logSensitive", e.target.checked)} className="mt-0.5 size-4 accent-accent" />
              <span>
                <span className="font-medium">Send command lines and scripts</span>
                <span className="block text-muted">A SIEM usually needs them. They can hold secrets: turn this off to leave them out.</span>
              </span>
            </label>
            {platform && (
              <fieldset className="space-y-1 rounded-md border border-line p-3">
                <legend className="px-1 text-xs font-medium text-muted">Organizations</legend>
                <p className="text-xs text-muted">Choose none to send every organization&apos;s logs.</p>
                <div className="grid max-h-40 grid-cols-1 gap-1 overflow-auto sm:grid-cols-2">
                  {orgs.items.map((o) => (
                    <label key={o.id} className="flex items-center gap-2 text-sm">
                      <input
                        type="checkbox"
                        className="size-4 accent-accent"
                        checked={form.logOrganizations.includes(o.id)}
                        onChange={(e) => set("logOrganizations", e.target.checked ? [...form.logOrganizations, o.id] : form.logOrganizations.filter((x) => x !== o.id))}
                      />
                      {o.name}
                    </label>
                  ))}
                </div>
                {err("logOrganizations") && <p className="text-xs text-danger">{err("logOrganizations")}</p>}
              </fieldset>
            )}
          </div>
        )}

        {tls && (
          <div className="space-y-3">
            <TextareaField
              label="CA certificate"
              hint="The authority that signed the collector's certificate, in PEM. Leave empty to trust the authorities this server trusts."
              placeholder="-----BEGIN CERTIFICATE-----"
              value={form.caCert}
              onChange={(e) => set("caCert", e.target.value)}
              error={err("caCert")}
              className="[&_textarea]:font-mono [&_textarea]:text-xs"
              rows={4}
              spellCheck={false}
            />
            <div className="grid grid-cols-1 gap-3 lg:grid-cols-2">
              <TextareaField
                label="Client certificate"
                hint="Only for collectors that require one."
                placeholder="-----BEGIN CERTIFICATE-----"
                value={form.clientCert}
                onChange={(e) => set("clientCert", e.target.value)}
                error={err("clientCert")}
                className="[&_textarea]:font-mono [&_textarea]:text-xs"
                rows={4}
                spellCheck={false}
              />
              <TextareaField
                label="Client key"
                hint={keyStored ? "A key is stored, encrypted. Paste a new one to replace it." : "Unencrypted PEM. Stored encrypted and never shown again."}
                placeholder={keyStored ? "Stored" : "-----BEGIN PRIVATE KEY-----"}
                value={form.clientKey}
                onChange={(e) => set("clientKey", e.target.value)}
                error={err("clientKey")}
                className="[&_textarea]:font-mono [&_textarea]:text-xs"
                rows={4}
                spellCheck={false}
                autoComplete="off"
                disabled={!form.clientCert.trim()}
              />
            </div>
          </div>
        )}

        {turningOnAudit && (
          <fieldset className="space-y-1.5">
            <legend className="text-xs font-medium text-muted">Start the audit log with</legend>
            <label className="flex items-center gap-2 text-sm">
              <input type="radio" name="startFrom" checked={form.startFrom === "beginning"} onChange={() => set("startFrom", "beginning")} className="size-4 accent-accent" />
              Every record in the log
            </label>
            <label className="flex items-center gap-2 text-sm">
              <input type="radio" name="startFrom" checked={form.startFrom === "now"} onChange={() => set("startFrom", "now")} className="size-4 accent-accent" />
              Only records written from now on
            </label>
            <p className="text-xs text-subtle">Device logs always start from the newest: the destination says from when.</p>
          </fieldset>
        )}

        <InlineError error={error} fields={FIELDS} />
        {test.data && !test.isPending && (
          <Alert tone={test.data.ok ? "ok" : "danger"} title={test.data.ok ? "Test message sent" : "The test message did not go"}>
            {test.data.message}
          </Alert>
        )}

        <div className="flex flex-wrap items-center justify-end gap-2 border-t border-line pt-4">
          <Button type="button" onClick={onDone} disabled={save.isPending}>
            Cancel
          </Button>
          <Button
            type="button"
            icon={<Send className="size-3.5" aria-hidden />}
            loading={test.isPending}
            disabled={save.isPending}
            onClick={() => {
              save.reset();
              test.mutate(input());
            }}
          >
            Send test message
          </Button>
          <Button type="submit" variant="primary" loading={save.isPending} disabled={test.isPending}>
            Save
          </Button>
        </div>
      </form>
    </Card>
  );
}

/** The platform's view of organizations' own destinations: a private address is approved here, by a super administrator. */
function OrganizationOwned() {
  const list = useApi<{ items: SyslogDestination[] }>("/syslog-destinations/organization-owned", undefined, { refetchInterval: 30_000 });
  const orgs = useOrganizations();
  const toast = useToast();
  const approve = useApiMutation((v: { id: string; approved: boolean }) => api.post<SyslogDestination>(`/syslog-destinations/${v.id}/approve-private`, { approved: v.approved }), {
    invalidate: ["/syslog-destinations/organization-owned", "/audit"],
    onSuccess: (d) => toast.success(d.privateApproved ? "Approved." : "Approval withdrawn."),
  });
  if (!list.data || list.data.items.length === 0) return null;
  const name = (id?: string) => orgs.items.find((o) => o.id === id)?.name ?? "An organization";
  return (
    <Card title="Organizations' own destinations">
      <p className="mb-3 text-sm text-muted">An organization may send its device logs to a syslog server of its own. One on a private address is not used until you approve it.</p>
      <TableWrap className="rounded-none border-0">
        <table className="data-table">
          <thead>
            <tr>
              <th>Organization</th>
              <th>Name</th>
              <th>Where</th>
              <th>Private address</th>
            </tr>
          </thead>
          <tbody>
            {list.data.items.map((d) => (
              <tr key={d.id}>
                <td>{name(d.organizationId)}</td>
                <td>{d.name}</td>
                <td>
                  <Mono>
                    {d.host}:{d.port}
                  </Mono>
                </td>
                <td>
                  {d.privateApproved ? (
                    <Button size="sm" loading={approve.isPending} onClick={() => approve.mutate({ id: d.id, approved: false })}>
                      Withdraw approval
                    </Button>
                  ) : isPrivateHost(d.host) ? (
                    <Button size="sm" variant="primary" loading={approve.isPending} onClick={() => approve.mutate({ id: d.id, approved: true })}>
                      Approve
                    </Button>
                  ) : (
                    <span className="text-muted">Not needed</span>
                  )}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </TableWrap>
    </Card>
  );
}
