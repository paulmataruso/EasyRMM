import { useEffect, useState, type FormEvent } from "react";
import { Download, Eye, MoreHorizontal, RotateCcw, ShieldCheck, Trash2, KeyRound } from "lucide-react";
import { ApiError, API_BASE, api, download, saveDownload } from "../../../../../api/client";
import { useApi, useApiMutation } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { KeystoreNotice } from "../../../../../components/keystore/KeystoreNotice";
import { useKeystoreReadiness } from "../../../../../components/keystore/useKeystoreReadiness";
import { useToast } from "../../../../../components/Toast";
import { Alert, Badge, Button, Card, EmptyState, InlineError, SelectField, TableWrap, TextField } from "../../../../../components/ui";
import { formatDateTime, formatRelative, formatSize } from "../../../../../lib/format";
import { RowMenu } from "../../../../../nav/RowMenu";
import type { BackupApproval, BackupPolicyView, BackupSchedule, CaBackup, CaRestore } from "./backupTypes";
import { RestoreDialog } from "./RestoreDialog";

const DAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const KINDS: [BackupSchedule["kind"], string][] = [
  ["daily", "Every day"],
  ["weekly", "Every week"],
  ["monthly", "Every month"],
  ["interval", "Every few hours"],
];

type Dialogs =
  | { kind: "policy" }
  | { kind: "restore"; b: CaBackup }
  | { kind: "access"; b: CaBackup; purpose: "download" | "password" | "delete" }
  | { kind: "verify"; b: CaBackup; mode: "structure" | "key" };

const statusTone = { ready: "ok", running: "info", received: "info", failed: "danger" } as const;

/**
 * Backups and restores of the CA (ADR-0103), in the CA role's views. Backups are listed with their size, contents and
 * checksum, and with whether the keystore holds the password. One right-click menu per row, as on every table of the
 * console. Restoring onto a rebuilt server is a later release and is said so, with no button.
 */
export function BackupsSection({ device, manage }: { device: Device; manage: boolean }) {
  const toast = useToast();
  const policyPath = `/devices/${device.id}/ca-backups/policy`;
  const listPath = `/devices/${device.id}/ca-backups`;
  const restoresPath = `/devices/${device.id}/ca-restores`;
  const readiness = useKeystoreReadiness(device.organizationId);
  const policy = useApi<BackupPolicyView>(policyPath);
  const backups = useApi<{ items: CaBackup[] }>(listPath, undefined, {
    refetchInterval: (d) => (d?.items.some((b) => b.status === "running" || b.status === "received") ? 5000 : false),
  });
  const restores = useApi<{ items: CaRestore[] }>(restoresPath, undefined, {
    refetchInterval: (d) => (d?.items.some((r) => r.status === "running") ? 5000 : false),
  });
  const [dialog, setDialog] = useState<Dialogs | null>(null);
  const [menu, setMenu] = useState<{ anchor: HTMLElement; b: CaBackup } | null>(null);
  const backUp = useApiMutation(() => api.post<CaBackup>(listPath, {}), {
    invalidate: [listPath, policyPath],
    onSuccess: () => toast.success("The backup has started."),
  });
  const canOpen = readiness.data?.canOpen ?? false;
  const p = policy.data?.policy ?? null;
  const rows = backups.data?.items ?? null;

  const itemsFor = (b: CaBackup) => {
    const ready = b.status === "ready";
    const items = [
      { key: "verify", label: "Verify the files", icon: <ShieldCheck className="size-4" aria-hidden />, disabled: !ready || !manage, onSelect: () => setDialog({ kind: "verify", b, mode: "structure" }) },
      { key: "verify-key", label: canOpen ? "Verify the key" : "Verify the key (needs the keystore open)", icon: <KeyRound className="size-4" aria-hidden />, disabled: !ready || !manage || !b.includeKey || !canOpen, onSelect: () => setDialog({ kind: "verify", b, mode: "key" }) },
      { key: "restore", label: "Restore on this CA…", icon: <RotateCcw className="size-4" aria-hidden />, tone: "danger" as const, disabled: !ready || !manage || b.deviceRemoved, onSelect: () => setDialog({ kind: "restore", b }) },
      { key: "download", label: "Download…", icon: <Download className="size-4" aria-hidden />, disabled: !ready || !manage, onSelect: () => setDialog({ kind: "access", b, purpose: "download" }) },
      { key: "password", label: "Show the password…", icon: <Eye className="size-4" aria-hidden />, disabled: !manage || !b.hasPassword || !canOpen, onSelect: () => setDialog({ kind: "access", b, purpose: "password" }) },
      { key: "delete", label: "Delete…", icon: <Trash2 className="size-4" aria-hidden />, tone: "danger" as const, disabled: !manage || b.status === "running", onSelect: () => setDialog({ kind: "access", b, purpose: "delete" }) },
    ];
    return items;
  };
  const openMenu = (anchor: HTMLElement, b: CaBackup) => setMenu({ anchor, b });

  return (
    <>
      <KeystoreNotice organizationId={device.organizationId} />
      <Card
        title="Backup policy"
        actions={
          manage && (
            <>
              <Button size="sm" onClick={() => backUp.mutate(undefined)} loading={backUp.isPending} disabled={!p}>
                Back up now
              </Button>
              <Button size="sm" variant="primary" onClick={() => setDialog({ kind: "policy" })}>
                {p ? "Change" : "Turn on backups"}
              </Button>
            </>
          )
        }
      >
        <InlineError error={policy.error ?? backUp.error} />
        {!policy.data ? (
          <p className="text-sm text-muted">Reading…</p>
        ) : !p ? (
          <p className="text-sm text-muted">No backup is set up for this CA. Turn them on to back it up on a schedule; you choose whether the backups hold the CA&apos;s private key.</p>
        ) : (
          <dl className="grid grid-cols-1 gap-x-6 gap-y-1 text-sm sm:grid-cols-2">
            <Row k="Schedule" v={p.enabled ? describeSchedule(p.schedule) : "Off"} />
            <Row k="Next backup" v={p.enabled && p.nextRunAt ? formatDateTime(p.nextRunAt) : "—"} />
            <Row k="Backups hold the key" v={p.includeKey ? <Badge tone="warn">Yes, with a password in the keystore</Badge> : <Badge>No, database only</Badge>} />
            <Row k="Kept on the server" v={`${p.keepCount} newest (${formatSize(policy.data.serverBytes)})`} />
            <Row k="Kept on the CA" v={`${p.localCopies} newest`} />
            <Row k="Last backup" v={policy.data.lastBackup ? formatDateTime(policy.data.lastBackup) : "None yet"} />
          </dl>
        )}
        {policy.data?.overdue && (
          <Alert tone="warn" className="mt-3">
            A scheduled backup is overdue.
          </Alert>
        )}
        <p className="mt-3 text-xs text-muted">
          Not included in a backup: Web Enrollment, NDES and its keys, the OCSP responder, custom policy or exit modules, and a key held in a hardware module (the backup is then database only).
        </p>
      </Card>

      <Card title="Backups" padded={false}>
        {!rows ? (
          <p className="p-4 text-sm text-muted">Reading…</p>
        ) : rows.length === 0 ? (
          <EmptyState compact title="No backup yet." />
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Taken</th>
                  <th scope="col">Contents</th>
                  <th scope="col">Size</th>
                  <th scope="col" className="hidden lg:table-cell">Checksum</th>
                  <th scope="col">Password in keystore</th>
                  <th scope="col">Checked</th>
                  <th scope="col"><span className="sr-only">Actions</span></th>
                </tr>
              </thead>
              <tbody>
                {rows.map((b) => (
                  <tr
                    key={b.id}
                    aria-haspopup="menu"
                    onContextMenu={(e) => {
                      e.preventDefault();
                      openMenu(e.currentTarget, b);
                    }}
                  >
                    <td>
                      {formatDateTime(b.backupTime ?? b.createdAt)}
                      <div className="text-xs text-muted">
                        <Badge tone={statusTone[b.status]}>{b.status}</Badge> {b.trigger === "scheduled" ? "scheduled" : `by ${b.startedBy}`}
                      </div>
                      {b.status === "failed" && b.reason && <div className="text-xs text-danger">{b.reason}</div>}
                    </td>
                    <td>
                      {b.includeKey ? <Badge tone="warn">database and key</Badge> : <Badge>database only</Badge>}
                      <div className="text-xs text-muted">{(b.parts ?? []).map((x) => x.kind).join(", ") || "—"}</div>
                    </td>
                    <td>{b.size ? formatSize(b.size) : "—"}</td>
                    <td className="hidden font-mono text-xs lg:table-cell" title={(b.parts ?? []).map((x) => `${x.name} ${x.sha256}`).join("\n")}>
                      {checksum(b)}
                    </td>
                    <td>{!b.includeKey ? <span className="text-muted">No key, no password</span> : b.hasPassword ? <Badge tone="ok">Held</Badge> : <Badge tone="danger">Not held</Badge>}</td>
                    <td className="text-xs">
                      {b.keyVerifiedAt ? `Key, ${formatRelative(b.keyVerifiedAt)}` : b.structureVerifiedAt ? `Files, ${formatRelative(b.structureVerifiedAt)}` : "Not yet"}
                      {b.verifyNote && <div className="text-muted">{b.verifyNote}</div>}
                    </td>
                    <td className="text-right whitespace-nowrap">
                      <Button
                        size="sm"
                        variant="ghost"
                        aria-label={`Actions for the backup of ${formatDateTime(b.backupTime ?? b.createdAt)}`}
                        aria-haspopup="menu"
                        onClick={(e) => openMenu(e.currentTarget, b)}
                        onKeyDown={(e) => {
                          if (e.key === "ContextMenu" || (e.key === "F10" && e.shiftKey)) {
                            e.preventDefault();
                            openMenu(e.currentTarget, b);
                          }
                        }}
                        icon={<MoreHorizontal className="size-4" aria-hidden />}
                      />
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>

      <Card title="Restores" padded={false}>
        {!restores.data ? (
          <p className="p-4 text-sm text-muted">Reading…</p>
        ) : restores.data.items.length === 0 ? (
          <EmptyState compact title="No restore yet." />
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Started</th>
                  <th scope="col">By</th>
                  <th scope="col">Result</th>
                </tr>
              </thead>
              <tbody>
                {restores.data.items.map((r) => (
                  <tr key={r.id}>
                    <td>{formatDateTime(r.createdAt)}</td>
                    <td>{r.createdBy}</td>
                    <td>
                      <Badge tone={r.status === "succeeded" ? "ok" : r.status === "running" ? "info" : r.status === "rolled_back" ? "warn" : "danger"}>{r.status.replaceAll("_", " ")}</Badge>
                      {r.reason && <div className="text-xs text-muted">{r.reason}</div>}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      <p className="text-xs text-muted">Restoring a backup onto a rebuilt server is not yet available. A backup of a computer that is gone is kept until you delete it.</p>

      {menu && <RowMenu anchor={menu.anchor} label="Backup actions" items={itemsFor(menu.b)} onClose={() => setMenu(null)} />}
      {dialog?.kind === "policy" && <PolicyDialog device={device} view={policy.data ?? null} onClose={() => setDialog(null)} />}
      {dialog?.kind === "restore" && (
        <RestoreDialog
          device={device}
          backup={dialog.b}
          onClose={() => setDialog(null)}
          onStarted={() => {
            setDialog(null);
            toast.success("The restore has started.");
          }}
        />
      )}
      {dialog?.kind === "verify" && <VerifyDialog backup={dialog.b} mode={dialog.mode} invalidate={listPath} onClose={() => setDialog(null)} />}
      {dialog?.kind === "access" && <AccessDialog backup={dialog.b} purpose={dialog.purpose} invalidate={[listPath, policyPath]} onClose={() => setDialog(null)} />}
    </>
  );
}

function Row({ k, v }: { k: string; v: React.ReactNode }) {
  return (
    <div className="flex gap-2">
      <dt className="w-40 shrink-0 text-muted">{k}</dt>
      <dd>{v}</dd>
    </div>
  );
}

/** The first part's checksum, shortened; the title of the cell lists every part's. */
function checksum(b: CaBackup): string {
  const first = (b.parts ?? []).find((x) => x.sha256);
  return first ? `${first.sha256.slice(0, 16)}…` : "—";
}

export function describeSchedule(s: BackupSchedule): string {
  switch (s.kind) {
    case "daily":
      return `Every day at ${s.at ?? "?"}`;
    case "weekly":
      return `${(s.days ?? []).map((d) => DAYS[d]).join(", ")} at ${s.at ?? "?"}`;
    case "monthly":
      return `Day ${s.dayOfMonth} of each month at ${s.at ?? "?"}`;
    case "interval":
      return `Every ${Math.round((s.everyMinutes ?? 0) / 60)} hours`;
  }
}

function PolicyDialog({ device, view, onClose }: { device: Device; view: BackupPolicyView | null; onClose: () => void }) {
  const toast = useToast();
  const cur = view?.policy ?? null;
  const [caName, setCaName] = useState(cur?.caName ?? "");
  const [enabled, setEnabled] = useState(cur?.enabled ?? true);
  const [kind, setKind] = useState<BackupSchedule["kind"]>(cur?.schedule.kind ?? "daily");
  const [at, setAt] = useState(cur?.schedule.at ?? "02:00");
  const [day, setDay] = useState(String(cur?.schedule.days?.[0] ?? 0));
  const [dom, setDom] = useState(String(cur?.schedule.dayOfMonth ?? 1));
  const [hours, setHours] = useState(String(Math.max(1, Math.round((cur?.schedule.everyMinutes ?? 360) / 60))));
  const [key, setKey] = useState<"" | "yes" | "no">(cur ? (cur.includeKey ? "yes" : "no") : "");
  const [keep, setKeep] = useState(String(cur?.keepCount ?? 14));
  const [local, setLocal] = useState(String(cur?.localCopies ?? 1));
  const [confirm, setConfirm] = useState("");
  const save = useApiMutation(
    () => {
      const schedule: BackupSchedule = kind === "interval" ? { kind, everyMinutes: Number(hours) * 60 } : kind === "weekly" ? { kind, at, days: [Number(day)] } : kind === "monthly" ? { kind, at, dayOfMonth: Number(dom) } : { kind, at };
      return api.put(`/devices/${device.id}/ca-backups/policy`, { caName: caName.trim(), enabled, schedule, includeKey: key === "yes", keepCount: Number(keep), localCopies: Number(local), confirm: confirm.trim() });
    },
    { invalidate: [`/devices/${device.id}/ca-backups`], onSuccess: () => { toast.success("Saved."); onClose(); } },
  );
  const valid = caName.trim() !== "" && key !== "" && confirm.trim().toLowerCase() === caName.trim().toLowerCase();
  function submit(e: FormEvent) {
    e.preventDefault();
    if (valid) save.mutate(undefined);
  }
  return (
    <Dialog open onClose={onClose} title="Backups of this CA" description={device.name}>
      <form onSubmit={submit} className="flex flex-col gap-3">
        <TextField label="The CA's name" hint="As the Certificate authority card shows it." value={caName} onChange={(e) => setCaName(e.target.value)} />
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" checked={enabled} onChange={(e) => setEnabled(e.target.checked)} /> Back up on a schedule
        </label>
        <SelectField label="Repeat" value={kind} onChange={(e) => setKind(e.target.value as BackupSchedule["kind"])}>
          {KINDS.map(([v, l]) => (
            <option key={v} value={v}>{l}</option>
          ))}
        </SelectField>
        {kind === "weekly" && (
          <SelectField label="Day" value={day} onChange={(e) => setDay(e.target.value)}>
            {DAYS.map((d, i) => (
              <option key={d} value={i}>{d}</option>
            ))}
          </SelectField>
        )}
        {kind === "monthly" && <TextField label="Day of the month" type="number" min={1} max={31} value={dom} onChange={(e) => setDom(e.target.value)} />}
        {kind === "interval" ? <TextField label="Hours between backups" type="number" min={1} max={168} value={hours} onChange={(e) => setHours(e.target.value)} /> : <TextField label="Time (the site's clock)" type="time" value={at} onChange={(e) => setAt(e.target.value)} />}
        <SelectField label="Do the backups hold the CA's private key?" value={key} onChange={(e) => setKey(e.target.value as "" | "yes" | "no")} hint="Chosen on purpose: there is no default.">
          <option value="">Choose…</option>
          <option value="no">No: the database only</option>
          <option value="yes">Yes: the database and the key, with a password in the keystore</option>
        </SelectField>
        {key === "yes" && (
          <Alert tone="warn">
            Whoever holds a backup with the key and its password can issue certificates as this CA. For an enterprise CA that means signing in as any account in the forest. Downloading it or showing its password needs a second factor and a reason, and raises an alert. Saving this needs a second factor.
          </Alert>
        )}
        <div className="grid grid-cols-2 gap-3">
          <TextField label="Keep on the server" hint="1 to 90 newest" type="number" min={1} max={90} value={keep} onChange={(e) => setKeep(e.target.value)} />
          <TextField label="Keep on the CA" hint="0 to 3 newest" type="number" min={0} max={3} value={local} onChange={(e) => setLocal(e.target.value)} />
        </div>
        <TextField label="Type the CA's name again to confirm" value={confirm} onChange={(e) => setConfirm(e.target.value)} autoComplete="off" />
        <InlineError error={save.error} fields={["caName", "includeKey", "schedule", "keepCount", "localCopies", "confirm"]} />
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={onClose} disabled={save.isPending}>Cancel</Button>
          <Button type="submit" variant="primary" loading={save.isPending} disabled={!valid}>Save</Button>
        </div>
      </form>
    </Dialog>
  );
}

function VerifyDialog({ backup, mode, invalidate, onClose }: { backup: CaBackup; mode: "structure" | "key"; invalidate: string; onClose: () => void }) {
  const toast = useToast();
  const run = useApiMutation(() => api.post(`/ca-backups/${backup.id}/verify`, { kind: mode }), {
    invalidate: [invalidate],
    onSuccess: () => {
      toast.success("The check has started.");
      onClose();
    },
  });
  return (
    <Dialog open onClose={onClose} title={mode === "key" ? "Verify the key" : "Verify the files"} size="sm">
      <div className="flex flex-col gap-3 text-sm">
        <p>
          {mode === "key"
            ? "Opens the CA's key from the backup with its password from the keystore and compares it with this CA's certificates. The key stays on the CA's computer."
            : "Checks the files' checksums and that the database inside is whole. It needs no keystore."}
        </p>
        <InlineError error={run.error} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose} disabled={run.isPending}>Cancel</Button>
          <Button variant="primary" loading={run.isPending} onClick={() => run.mutate(undefined)}>Verify</Button>
        </div>
      </div>
    </Dialog>
  );
}

const PURPOSE = {
  download: { title: "Download this backup", label: "Download", danger: false },
  password: { title: "Show this backup's password", label: "Show the password", danger: false },
  delete: { title: "Delete this backup", label: "Delete", danger: true },
} as const;

/**
 * Download, show the password, delete: each asks why (kept in the audit log) and takes the second factor through the
 * console's step-up. Where the organization has the two-person rule on, a key-bearing backup also needs a second
 * administrator's approval, asked for and given here.
 */
function AccessDialog({ backup, purpose, invalidate, onClose }: { backup: CaBackup; purpose: "download" | "password" | "delete"; invalidate: string[]; onClose: () => void }) {
  const toast = useToast();
  const [reason, setReason] = useState("");
  const [password, setPassword] = useState<string | null>(null);
  const [left, setLeft] = useState(30);
  const [needApproval, setNeedApproval] = useState(false);
  const twoPerson = backup.includeKey && purpose !== "delete";
  const approvals = useApi<{ items: BackupApproval[] }>(twoPerson ? `/ca-backups/${backup.id}/approvals` : null, undefined, { gcTime: 0, refetchInterval: needApproval ? 5000 : false });
  const mine = (approvals.data?.items ?? []).filter((a) => a.purpose === purpose);
  const usable = mine.find((a) => a.usable);
  const askMe = useApiMutation(() => api.post(`/ca-backups/${backup.id}/approvals`, { purpose, reason: reason.trim() }), { invalidate: [`/ca-backups/${backup.id}/approvals`] });
  const decide = useApiMutation((v: { id: string; approve: boolean }) => api.post(`/ca-backup-approvals/${v.id}/decision`, { approve: v.approve }), { invalidate: [`/ca-backups/${backup.id}/approvals`] });
  const go = useApiMutation(
    async () => {
      const body = { reason: reason.trim(), ...(usable ? { approval: usable.id } : {}) };
      if (purpose === "delete") {
        await api.post(`/ca-backups/${backup.id}/delete`, body);
        return null;
      }
      if (purpose === "password") return (await api.post<{ password: string }>(`/ca-backups/${backup.id}/password`, body)).password;
      const link = await api.post<{ path: string }>(`/ca-backups/${backup.id}/download-link`, body);
      saveDownload(await download(link.path.startsWith(API_BASE) ? link.path.slice(API_BASE.length) : link.path));
      return null;
    },
    {
      invalidate,
      onSuccess: (secret) => {
        if (purpose === "password" && secret) {
          setPassword(secret);
          setLeft(30);
        } else {
          toast.success(purpose === "delete" ? "Deleted." : "Downloaded.");
          onClose();
        }
      },
    },
  );
  useEffect(() => {
    if (go.error instanceof ApiError && go.error.code === "approval_required") setNeedApproval(true);
  }, [go.error]);
  useEffect(() => {
    if (password === null) return;
    const t = window.setInterval(() => setLeft((s) => s - 1), 1000);
    return () => window.clearInterval(t);
  }, [password]);
  useEffect(() => {
    if (password !== null && left <= 0) setPassword(null);
  }, [left, password]);
  const text = PURPOSE[purpose];
  const valid = reason.trim().length >= 3;
  function submit(e: FormEvent) {
    e.preventDefault();
    if (valid && !go.isPending) go.mutate(undefined);
  }
  return (
    <Dialog open onClose={onClose} title={text.title} description={formatDateTime(backup.backupTime ?? backup.createdAt)} size="sm">
      <form onSubmit={submit} className="flex flex-col gap-3">
        {purpose === "delete" && <Alert tone="warn">The backup, its files and its password in the keystore are deleted. This cannot be undone.</Alert>}
        {purpose !== "delete" && backup.includeKey && <Alert tone="warn">This backup holds the CA&apos;s private key. It raises an alert to the organization&apos;s administrators and needs a second factor.</Alert>}
        {password !== null ? (
          <div>
            <p className="text-xs text-muted">The password, shown for {left} seconds.</p>
            <p className="rounded-md border border-border p-2 font-mono text-sm break-all" data-testid="ca-backup-password">{password}</p>
          </div>
        ) : (
          <>
            <TextField label="Why" hint="Kept in the audit log." value={reason} onChange={(e) => setReason(e.target.value)} maxLength={200} autoFocus />
            {needApproval && twoPerson && (
              <Alert tone="info" title="A second administrator must approve">
                {usable ? "Your approval is ready: press the button to go on." : "The organization needs two people for this. Ask for approval; another administrator decides here, and it is good for an hour and one use."}
                {mine.filter((a) => a.canDecide && a.state === "pending").map((a) => (
                  <div key={a.id} className="mt-2 flex items-center gap-2">
                    <span>{a.requester}: {a.reason}</span>
                    <Button size="sm" onClick={() => decide.mutate({ id: a.id, approve: true })}>Approve</Button>
                    <Button size="sm" variant="danger-ghost" onClick={() => decide.mutate({ id: a.id, approve: false })}>Deny</Button>
                  </div>
                ))}
                {!usable && !mine.some((a) => a.mine && a.state === "pending") && (
                  <div className="mt-2">
                    <Button size="sm" disabled={!valid} loading={askMe.isPending} onClick={() => askMe.mutate(undefined)}>Ask for approval</Button>
                  </div>
                )}
              </Alert>
            )}
            <InlineError error={go.error ?? askMe.error ?? decide.error} />
          </>
        )}
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={onClose} disabled={go.isPending}>{password !== null ? "Close" : "Cancel"}</Button>
          {password === null && (
            <Button type="submit" variant={text.danger ? "danger" : "primary"} loading={go.isPending} disabled={!valid}>
              {text.label}
            </Button>
          )}
        </div>
      </form>
    </Dialog>
  );
}
