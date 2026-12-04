import { useEffect, useState, type FormEvent } from "react";
import { Link } from "react-router";
import { Pencil, Plus, RefreshCw, RotateCcw, Server, Trash2 } from "lucide-react";
import { api, fieldError } from "../../../api/client";
import { useApi, useApiMutation, useList } from "../../../api/hooks";
import type { Bmc, BmcInput, BmcPatch, SiteBmcs } from "../../../api/bmcTypes";
import type { Credential } from "../../../api/pageTypes";
import type { Device } from "../../../api/types";
import { ConfirmDialog, Dialog } from "../../../components/Dialog";
import { useToast } from "../../../components/Toast";
import { Alert, Button, Card, EmptyState, ErrorState, IconButton, InlineError, SelectField, Spinner, TableWrap, TextField } from "../../../components/ui";
import { formatRelative } from "../../../lib/format";
import { BmcReading, BmcStateBadge } from "../../bmc/BmcReading";
import type { LevelTabProps } from "../levelTabs";

/**
 * The "Server hardware" tab of a site (ADR-0098): the computer whose agent reads the site's management controllers
 * (BMCs: iDRAC, iLO, XClarity, Supermicro) over Redfish, and the list of controllers with their read-only accounts. A
 * controller is linked to a computer, so its power, fan and temperature readings show on that computer's Hardware tab and
 * feed its hardware alerts, or stands alone as a server hardware record. Every change asks for your second factor.
 */
export function ServerHardwareTab({ level, id }: LevelTabProps) {
  const path = `/sites/${id}/bmcs`;
  const q = useApi<SiteBmcs>(level === "site" ? path : null, undefined, { refetchInterval: 60_000 });
  const devices = useList<Device>(level === "site" ? "/devices" : null, { siteId: id, limit: 200 });
  const [dialog, setDialog] = useState<{ bmc?: Bmc } | null>(null);
  if (level !== "site") return null;
  if (q.isPending) return <Spinner />;
  if (q.isError) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;
  const site = q.data;
  const withAgent = devices.items.filter((d) => d.agent !== null);
  return (
    <div className="flex flex-col gap-4">
      <ReaderCard siteId={id} site={site} candidates={withAgent} />
      <Card
        title="Management controllers"
        padded={false}
        actions={
          site.canManage && (
            <Button size="sm" icon={<Plus className="size-4" aria-hidden />} onClick={() => setDialog({})}>
              Add a controller
            </Button>
          )
        }
      >
        {site.items.length === 0 ? (
          <div className="p-4">
            <EmptyState compact icon={<Server className="size-5" aria-hidden />} title="No controllers listed">
              List a server&apos;s management controller to see its power supplies, fans, temperatures and event log here and on the server&apos;s Hardware tab.
            </EmptyState>
          </div>
        ) : (
          <BmcTable site={site} siteId={id} onEdit={(bmc) => setDialog({ bmc })} />
        )}
      </Card>
      <BmcDialog siteId={id} devices={devices.items} state={dialog} onClose={() => setDialog(null)} />
    </div>
  );
}

function ReaderCard({ siteId, site, candidates }: { siteId: string; site: SiteBmcs; candidates: Device[] }) {
  const toast = useToast();
  const [choice, setChoice] = useState(site.readerDeviceId ?? "");
  useEffect(() => setChoice(site.readerDeviceId ?? ""), [site.readerDeviceId]);
  const save = useApiMutation((deviceId: string | null) => api.put(`/sites/${siteId}/bmc-reader`, { deviceId }), {
    invalidate: [`/sites/${siteId}/bmcs`, "/audit"],
    onSuccess: () => toast.success("Saved."),
  });
  return (
    <Card title="BMC reader">
      <div className="flex max-w-2xl flex-col gap-3">
        <p className="text-sm text-muted">
          The agent of one computer on the same network as the controllers reads them over HTTPS, every 30 minutes and when you ask. Choose it here. It
          is given each controller&apos;s account for one reading only, and never keeps it.
        </p>
        {!site.readerDeviceId && site.items.length > 0 && (
          <Alert tone="warn">No reader is chosen, so the controllers below are not read.</Alert>
        )}
        {site.canManage ? (
          <form
            className="flex flex-wrap items-end gap-2"
            onSubmit={(e) => {
              e.preventDefault();
              save.mutate(choice || null);
            }}
          >
            <SelectField label="Computer" value={choice} onChange={(e) => setChoice(e.target.value)} className="min-w-64">
              <option value="">None: do not read controllers</option>
              {candidates.map((d) => (
                <option key={d.id} value={d.id}>
                  {d.name}
                </option>
              ))}
            </SelectField>
            <Button type="submit" variant="primary" loading={save.isPending} disabled={choice === (site.readerDeviceId ?? "")}>
              Save
            </Button>
          </form>
        ) : (
          <p className="text-sm">{site.readerName ? <>Reader: <span className="font-medium">{site.readerName}</span></> : "No reader is chosen."}</p>
        )}
        <InlineError error={save.error} />
      </div>
    </Card>
  );
}

function BmcTable({ site, siteId, onEdit }: { site: SiteBmcs; siteId: string; onEdit: (b: Bmc) => void }) {
  const toast = useToast();
  const [open, setOpen] = useState<string | null>(null);
  const [removing, setRemoving] = useState<Bmc | null>(null);
  const [pinFor, setPinFor] = useState<Bmc | null>(null);
  const keys = [`/sites/${siteId}/bmcs`, "/audit"];
  const remove = useApiMutation((b: Bmc) => api.del(`/bmcs/${b.id}`), {
    invalidate: [...keys, "/credentials"],
    onSuccess: () => {
      setRemoving(null);
      toast.success("Controller removed. Its account stays under Credentials.");
    },
  });
  const reset = useApiMutation((b: Bmc) => api.post<Bmc>(`/bmcs/${b.id}/pin/reset`), {
    invalidate: keys,
    onSuccess: () => {
      setPinFor(null);
      toast.success("The pin was reset. The next reading pins the certificate the controller presents.");
    },
  });
  const readNow = useApiMutation((b: Bmc) => api.post(`/bmcs/${b.id}/read`), {
    invalidate: [],
    onSuccess: () => toast.success("The reader was asked to read now. The result shows here within a few minutes."),
  });
  return (
    <>
      <TableWrap className="rounded-none border-0">
        <table className="table-base">
          <thead>
            <tr>
              <th scope="col">Name</th>
              <th scope="col" className="hidden sm:table-cell">Address</th>
              <th scope="col">Computer</th>
              <th scope="col">State</th>
              <th scope="col" className="hidden md:table-cell">Last reading</th>
              <th scope="col" className="w-0">
                <span className="sr-only">Actions</span>
              </th>
            </tr>
          </thead>
          <tbody>
            {site.items.map((b) => (
              <BmcRows
                key={b.id}
                bmc={b}
                shown={open === b.id}
                onToggle={() => setOpen(open === b.id ? null : b.id)}
                canManage={site.canManage}
                canRead={site.readerDeviceId !== null}
                onEdit={() => onEdit(b)}
                onRemove={() => setRemoving(b)}
                onReset={() => setPinFor(b)}
                onRead={() => readNow.mutate(b)}
              />
            ))}
          </tbody>
        </table>
      </TableWrap>
      <InlineError error={readNow.error} />
      <ConfirmDialog
        open={removing !== null}
        onClose={() => setRemoving(null)}
        onConfirm={() => removing && remove.mutate(removing)}
        title={`Remove ${removing?.name ?? "controller"}?`}
        confirmLabel="Remove"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        The controller is taken off the list and is no longer read. Readings already kept for its computer stay there. Its account stays under Credentials.
      </ConfirmDialog>
      <ConfirmDialog
        open={pinFor !== null}
        onClose={() => setPinFor(null)}
        onConfirm={() => pinFor && reset.mutate(pinFor)}
        title="Reset the certificate pin?"
        confirmLabel="Reset the pin"
        tone="danger"
        loading={reset.isPending}
        error={reset.error}
      >
        The next reading trusts whatever certificate {pinFor?.name} presents and pins it. Do this only when you know why the certificate changed, for
        example after a firmware update or a new certificate. It is recorded in the audit log.
      </ConfirmDialog>
    </>
  );
}

function BmcRows({ bmc, shown, onToggle, canManage, canRead, onEdit, onRemove, onReset, onRead }: {
  bmc: Bmc;
  shown: boolean;
  onToggle: () => void;
  canManage: boolean;
  canRead: boolean;
  onEdit: () => void;
  onRemove: () => void;
  onReset: () => void;
  onRead: () => void;
}) {
  return (
    <>
      <tr>
        <td>
          <button type="button" aria-expanded={shown} onClick={onToggle} className="rounded-sm text-left font-medium text-accent hover:underline">
            {bmc.name}
          </button>
        </td>
        <td className="hidden font-mono text-xs sm:table-cell">{bmc.address}</td>
        <td>
          <Link to={`/devices/${bmc.deviceId}`} className="hover:text-accent hover:underline">
            {bmc.deviceName}
          </Link>
          {bmc.agentless && <span className="ml-1.5 text-xs text-muted">server record, no agent</span>}
        </td>
        <td>
          <BmcStateBadge bmc={bmc} />
        </td>
        <td className="hidden text-muted md:table-cell">{bmc.readAt ? formatRelative(bmc.readAt) : "Never"}</td>
        <td>
          <div className="flex justify-end gap-0.5">
            {canRead && (
              <IconButton label={`Read ${bmc.name} now`} onClick={onRead}>
                <RefreshCw className="size-4" aria-hidden />
              </IconButton>
            )}
            {canManage && (
              <>
                {bmc.pin && (
                  <IconButton label={`Reset the certificate pin of ${bmc.name}`} onClick={onReset}>
                    <RotateCcw className="size-4" aria-hidden />
                  </IconButton>
                )}
                <IconButton label={`Edit ${bmc.name}`} onClick={onEdit}>
                  <Pencil className="size-4" aria-hidden />
                </IconButton>
                <IconButton label={`Remove ${bmc.name}`} onClick={onRemove}>
                  <Trash2 className="size-4" aria-hidden />
                </IconButton>
              </>
            )}
          </div>
        </td>
      </tr>
      {shown && (
        <tr>
          <td colSpan={6} className="bg-sunken/40">
            <BmcReading bmc={bmc} />
          </td>
        </tr>
      )}
    </>
  );
}

const NEW_ACCOUNT = "";

function BmcDialog({ siteId, devices, state, onClose }: { siteId: string; devices: Device[]; state: { bmc?: Bmc } | null; onClose: () => void }) {
  const toast = useToast();
  const bmc = state?.bmc;
  const open = state !== null;
  const accounts = useApi<{ items: Credential[] }>(open ? "/credentials" : null, { subject: `site:${siteId}` }, { refetchOnWindowFocus: false });
  const [form, setForm] = useState({ name: "", address: "", deviceId: "", account: NEW_ACCOUNT, username: "", password: "" });
  useEffect(() => {
    if (open) setForm({ name: bmc?.name ?? "", address: bmc?.address ?? "", deviceId: bmc?.deviceId ?? "", account: NEW_ACCOUNT, username: "", password: "" });
  }, [open, bmc]);
  const save = useApiMutation(
    (f: typeof form) => {
      const fromList = f.account !== NEW_ACCOUNT;
      if (bmc) {
        const p: BmcPatch = { name: f.name, address: f.address, deviceId: f.deviceId };
        if (fromList && f.account !== bmc.credentialId) p.credentialId = f.account;
        if (!fromList && f.username.trim()) p.username = f.username.trim();
        if (!fromList && f.password) p.password = f.password;
        return api.patch<Bmc>(`/bmcs/${bmc.id}`, p);
      }
      const input: BmcInput = {
        name: f.name,
        address: f.address,
        deviceId: f.deviceId || null,
        credentialId: fromList ? f.account : null,
        username: fromList ? "" : f.username.trim(),
        password: fromList ? "" : f.password,
      };
      return api.post<Bmc>(`/sites/${siteId}/bmcs`, input);
    },
    {
      invalidate: [`/sites/${siteId}/bmcs`, "/credentials", "/audit"],
      onSuccess: () => {
        toast.success(bmc ? "Controller updated." : "Controller added. It is read at the reader's next reading.");
        onClose();
      },
    },
  );
  useEffect(() => {
    if (open) save.reset();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);
  const set = (k: keyof typeof form, v: string) => setForm((f) => ({ ...f, [k]: v }));
  const stored = (accounts.data?.items ?? []).filter((c) => c.kind === "bmc");
  const fromList = form.account !== NEW_ACCOUNT;
  const needsAccount = !bmc && !fromList && (!form.username.trim() || !form.password);
  function submit(e: FormEvent) {
    e.preventDefault();
    save.mutate(form);
  }
  const fields = ["name", "address", "deviceId", "credentialId", "username", "password"];
  return (
    <Dialog open={open} onClose={onClose} title={bmc ? `Edit ${bmc.name}` : "Add a controller"} description="Reading needs an account on the controller with the read-only role.">
      <form onSubmit={submit} className="flex flex-col gap-3.5">
        <TextField label="Name" value={form.name} onChange={(e) => set("name", e.target.value)} error={fieldError(save.error, "name")} required maxLength={200} autoFocus />
        <TextField
          label="Address"
          value={form.address}
          onChange={(e) => set("address", e.target.value)}
          error={fieldError(save.error, "address")}
          hint="Host name or IP address of the controller, with :port if it is not 443. No https://."
          required
          maxLength={300}
        />
        <SelectField
          label="Computer"
          value={form.deviceId}
          onChange={(e) => set("deviceId", e.target.value)}
          error={fieldError(save.error, "deviceId")}
          hint="Link the controller to the server it belongs to. Without one, a server record without an agent is made, named after the controller's host name, so its alerts work like any computer's. Changing the address pins the certificate again."
        >
          {!bmc && <option value="">A new server record (no agent)</option>}
          {devices.map((d) => (
            <option key={d.id} value={d.id}>
              {d.name}
            </option>
          ))}
        </SelectField>
        <SelectField label="Account" value={form.account} onChange={(e) => set("account", e.target.value)} error={fieldError(save.error, "credentialId")}>
          <option value={NEW_ACCOUNT}>{bmc ? "This controller's account" : "A new account"}</option>
          {stored
            .filter((c) => c.id !== bmc?.credentialId)
            .map((c) => (
              <option key={c.id} value={c.id}>
                {c.name}
              </option>
            ))}
        </SelectField>
        {!fromList && (
          <>
            <TextField
              label="User name"
              value={form.username}
              onChange={(e) => set("username", e.target.value)}
              error={fieldError(save.error, "username")}
              hint={bmc ? "Leave blank to keep the current one." : undefined}
              autoComplete="off"
              required={!bmc}
              maxLength={200}
            />
            <TextField
              label="Password"
              type="password"
              value={form.password}
              onChange={(e) => set("password", e.target.value)}
              error={fieldError(save.error, "password")}
              hint={bmc ? "Leave blank to keep the current one." : "Kept sealed in the keystore. Revealing it needs your second factor and is recorded."}
              autoComplete="new-password"
              required={!bmc}
            />
          </>
        )}
        <InlineError error={save.error} fields={fields} />
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={onClose}>Cancel</Button>
          <Button type="submit" variant="primary" loading={save.isPending} disabled={!form.name.trim() || !form.address.trim() || needsAccount}>
            {bmc ? "Save changes" : "Add controller"}
          </Button>
        </div>
      </form>
    </Dialog>
  );
}
