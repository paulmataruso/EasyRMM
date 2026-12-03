import { useState, type FormEvent } from "react";
import { KeyRound, RotateCw } from "lucide-react";
import { ApiError, api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { JobKey, JobKeyStatus } from "../../api/types";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, ErrorState, InlineError, Spinner, TableWrap, type Tone } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";
import { JobKeyDevicesCard } from "./JobKeyDevices";
import { RemoteKeysCard } from "./IncidentCards";
import { AuthorityCard } from "./AuthorityCard";
import { EngineCredentialsCard } from "./EngineCredentialsCard";

// Settings > Job key (ADR-0057): the key the server signs everything it asks of an agent with. Starting, finishing and
// forgetting need a step-up; the API client shows its dialog and sends the request again. The server audits each change.

const PATH = "/settings/job-key";

const REASONS = [
  {
    id: "planned",
    title: "Planned rotation",
    text: "Make a new key. Agents trust both for at least 24 hours, then you finish the rotation and the new key takes over.",
  },
  {
    id: "moving",
    title: "Moving the deployment",
    text: "Like a planned rotation, for a move of the server to another host. The key is bound to no name.",
  },
  {
    id: "compromised",
    title: "The key leaked",
    text: "Every older key is marked compromised and the new key takes over at once. A planned rotation under way ends. Agents that cannot reach the server before they trust it may need to be enrolled again.",
  },
] as const;

type Reason = (typeof REASONS)[number]["id"];

const REASON_WORDS: Record<JobKey["reason"], string> = {
  initial: "First key",
  planned: "Planned rotation",
  moving: "Moving the deployment",
  compromised: "Compromise",
  lost_replacement: "Replaces a lost key",
};

function keyState(k: JobKey, status: JobKeyStatus): { label: string; tone: Tone; title: string } {
  if (k.lostAt) return { label: "Lost", tone: "danger", title: "The server cannot open this key's seed." };
  if (k.compromisedAt) return { label: "Compromised", tone: "danger", title: "Marked compromised: agents are moved off it." };
  if (status.rotation?.generation === k.generation) return { label: "Rotation under way", tone: "info", title: "Agents trust it beside the older key until the rotation is finished." };
  if (k.generation === status.floor) return { label: "In use", tone: "ok", title: "The key every device is moved to first." };
  if (k.seedDeletedAt) return { label: "Seed deleted", tone: "neutral", title: "No device needed it any more, so the server deleted its seed." };
  if (!k.held) return { label: "Not held", tone: "warn", title: "The server cannot sign with this key." };
  return { label: "Older", tone: "neutral", title: "Kept while a device may still trust it." };
}

/** Settings > Job key. Super administrators only (the API checks settings.manage everywhere). */
export function JobKeyTab() {
  const status = useApi<JobKeyStatus>(PATH, undefined, { refetchInterval: 30_000 });
  const toast = useToast();
  const [starting, setStarting] = useState(false);
  const [finishing, setFinishing] = useState(false);
  const [forgetting, setForgetting] = useState<JobKey | null>(null);
  const [strand, setStrand] = useState(false);
  const [recovering, setRecovering] = useState<JobKey | null>(null);
  const [replacing, setReplacing] = useState(false);

  const forget = useApiMutation((generation: number) => api.post<{ devicesNeedingRepinning: number }>(`${PATH}/forget`, { generation, strandDevices: strand }), {
    invalidate: [PATH],
    onSuccess: (r) => {
      toast.success(r.devicesNeedingRepinning > 0 ? `Forgotten. ${r.devicesNeedingRepinning} device${r.devicesNeedingRepinning === 1 ? "" : "s"} must be enrolled again.` : "Forgotten.");
      setForgetting(null);
      setStrand(false);
    },
  });
  // The server refuses while devices trust only this key or have not moved to a newer one yet.
  const strands = forget.error instanceof ApiError && forget.error.code === "job_key_strands_devices" ? (forget.error.counts?.devices ?? 0) : 0;
  const recover = useApiMutation((generation: number) => api.post<{ devicesNoLongerNeedingRepinning: number }>(`${PATH}/recover`, { generation }), {
    invalidate: [PATH],
    onSuccess: () => {
      toast.success("The key's seed opens again.");
      setRecovering(null);
    },
  });
  const replaceLost = useApiMutation(() => api.post<{ lost: number[] }>(`${PATH}/replace-lost`, {}), {
    invalidate: [PATH],
    onSuccess: () => {
      toast.success("A new key replaces the lost one.");
      setReplacing(false);
    },
  });

  if (status.isPending) return <Spinner />;
  if (status.isError) return <ErrorState error={status.error} onRetry={() => void status.refetch()} />;
  const s = status.data;
  const newest = Math.max(...s.keys.map((k) => k.generation));
  const anyLost = s.keys.some((k) => k.lostAt && !k.seedDeletedAt);
  const rotation = s.rotation;
  const mayFinish = rotation ? Date.parse(rotation.mayFinishAt) <= Date.now() : false;

  return (
    <div className="flex flex-col gap-5">
      <Card
        title="Rotation"
        actions={
          <div className="flex flex-wrap gap-2">
            {!rotation && (
              <Button variant="primary" icon={<RotateCw className="size-4" aria-hidden />} onClick={() => setStarting(true)}>
                Rotate the key…
              </Button>
            )}
            {rotation && (
              <Button variant="danger" onClick={() => setStarting(true)}>
                Rotate for a leak…
              </Button>
            )}
          </div>
        }
      >
        {rotation ? (
          <div className="flex flex-col gap-3 text-sm">
            <p>
              A {rotation.reason === "moving" ? "rotation for a move" : "planned rotation"} began {formatRelative(rotation.startedAt)} (
              {formatDateTime(rotation.startedAt)}). Agents are being given the new key, generation {rotation.generation}, and trust it beside the old one.
            </p>
            <div>
              <p className="tabular-nums">
                {rotation.devicesReporting.toLocaleString()} of {rotation.devicesTotal.toLocaleString()} agents report the new key.
              </p>
              <progress
                className="mt-1 h-2 w-full max-w-md"
                max={Math.max(rotation.devicesTotal, 1)}
                value={rotation.devicesReporting}
                aria-label="Agents that report the new key"
              />
            </div>
            <p className="text-muted">
              {mayFinish
                ? "It can be finished now. Take a backup of the database and the encryption key first."
                : `It can be finished at ${formatDateTime(rotation.mayFinishAt)}, 24 hours after it began, so that agents that are off for a day still follow.`}
            </p>
            <div>
              <Button variant="primary" disabled={!mayFinish} onClick={() => setFinishing(true)}>
                Finish the rotation…
              </Button>
            </div>
          </div>
        ) : (
          <p className="text-sm text-muted">
            No rotation is under way. Rotate the key when it may have leaked, before moving the server, or on a schedule you keep. Agents follow by themselves;
            nobody visits them.
          </p>
        )}
      </Card>

      {anyLost && (
        <Alert tone="danger" title="The server cannot open a key's seed">
          A restore or a changed encryption key left a key the server cannot sign with. Make a new key that replaces it, or, if the right encryption key is
          back in place, recover the key from the list below.
          <div className="mt-2">
            <Button variant="danger" onClick={() => setReplacing(true)}>
              Replace the lost key…
            </Button>
          </div>
        </Alert>
      )}

      <Card title="Keys" padded={false}>
        <TableWrap className="border-0">
          <table className="w-full text-sm">
            <caption className="sr-only">Job keys</caption>
            <thead>
              <tr className="border-b border-line text-left text-xs text-muted">
                <th className="px-3 py-2 font-medium">Generation</th>
                <th className="px-3 py-2 font-medium">Fingerprint</th>
                <th className="px-3 py-2 font-medium">Why</th>
                <th className="px-3 py-2 font-medium">Made</th>
                <th className="px-3 py-2 font-medium">State</th>
                <th className="px-3 py-2 font-medium">
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {[...s.keys].reverse().map((k) => {
                const st = keyState(k, s);
                return (
                  <tr key={k.generation} className="border-b border-line last:border-0">
                    <td className="px-3 py-2 tabular-nums">{k.generation}</td>
                    <td className="px-3 py-2 font-mono text-xs break-all">{k.fingerprint}</td>
                    <td className="px-3 py-2">{REASON_WORDS[k.reason] ?? k.reason}</td>
                    <td className="px-3 py-2">{formatDateTime(k.createdAt)}</td>
                    <td className="px-3 py-2">
                      <Badge tone={st.tone} title={st.title}>
                        {st.label}
                      </Badge>
                    </td>
                    <td className="px-3 py-2 text-right">
                      <div className="flex justify-end gap-2">
                        {k.lostAt && !k.seedDeletedAt && (
                          <Button size="sm" onClick={() => setRecovering(k)}>
                            Recover
                          </Button>
                        )}
                        {k.held && k.generation !== newest && (
                          <Button size="sm" onClick={() => setForgetting(k)}>
                            Forget
                          </Button>
                        )}
                      </div>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </TableWrap>
        <p className="border-t border-line px-4 py-2.5 text-xs text-muted">
          An older key's seed is kept while a device may still trust it, then deleted by the server. Forget one sooner only when it must go.
        </p>
      </Card>

      {s.deviceStates && <JobKeyDevicesCard counts={s.deviceStates} />}

      <Card title="Servers" padded={false}>
        <TableWrap className="border-0">
          <table className="w-full text-sm">
            <caption className="sr-only">Servers that run against this database</caption>
            <thead>
              <tr className="border-b border-line text-left text-xs text-muted">
                <th className="px-3 py-2 font-medium">Server</th>
                <th className="px-3 py-2 font-medium">Version</th>
                <th className="px-3 py-2 font-medium">Started</th>
                <th className="px-3 py-2 font-medium">Read the keys</th>
                <th className="px-3 py-2 font-medium">Held by the updater</th>
              </tr>
            </thead>
            <tbody>
              {s.servers.map((v) => (
                <tr key={v.id} className="border-b border-line last:border-0">
                  <td className="px-3 py-2 font-mono text-xs">{v.id}</td>
                  <td className="px-3 py-2">{v.version}</td>
                  <td className="px-3 py-2">{formatDateTime(v.startedAt)}</td>
                  <td className="px-3 py-2">{formatRelative(v.reloadedAt)}</td>
                  <td className="px-3 py-2">{v.held ? <Badge tone="warn">Held</Badge> : "No"}</td>
                </tr>
              ))}
              {s.servers.length === 0 && (
                <tr>
                  <td colSpan={5} className="px-3 py-3 text-muted">
                    No server has been seen lately.
                  </td>
                </tr>
              )}
            </tbody>
          </table>
        </TableWrap>
      </Card>

      <AuthorityCard />
      <RemoteKeysCard />
      <EngineCredentialsCard />

      <StartDialog open={starting} onClose={() => setStarting(false)} underWay={rotation !== undefined} />
      {rotation && <FinishDialog open={finishing} onClose={() => setFinishing(false)} generation={rotation.generation} />}
      <ConfirmDialog
        open={forgetting !== null}
        onClose={() => {
          setForgetting(null);
          setStrand(false);
        }}
        onConfirm={() => forgetting && forget.mutate(forgetting.generation)}
        title={`Forget key ${forgetting?.generation ?? ""}?`}
        confirmLabel="Forget the key"
        tone="danger"
        loading={forget.isPending}
        error={forget.error}
      >
        The server deletes this key's seed and can no longer sign with it. Any device that trusts nothing newer has to be given the key by hand. This cannot be undone. Wait until the Devices card shows
        every online device as Current first.
        {strands > 0 && (
          <label className="mt-3 flex items-start gap-2 text-sm">
            <input type="checkbox" className="mt-0.5 size-4 accent-accent" checked={strand} onChange={(e) => setStrand(e.target.checked)} />
            <span>
              Forget it anyway. I will give the key to {strands} device{strands === 1 ? "" : "s"} by hand.
            </span>
          </label>
        )}
      </ConfirmDialog>
      <ConfirmDialog
        open={recovering !== null}
        onClose={() => setRecovering(null)}
        onConfirm={() => recovering && recover.mutate(recovering.generation)}
        title={`Recover key ${recovering?.generation ?? ""}?`}
        confirmLabel="Recover the key"
        loading={recover.isPending}
        error={recover.error}
      >
        The server tries to open the key's seed again with the encryption key now in place. Use it after the right encryption key is back.
      </ConfirmDialog>
      <ConfirmDialog
        open={replacing}
        onClose={() => setReplacing(false)}
        onConfirm={() => replaceLost.mutate()}
        title="Replace the lost key?"
        confirmLabel="Make a new key"
        tone="danger"
        loading={replaceLost.isPending}
        error={replaceLost.error}
      >
        The server makes a new key that takes over at once. Devices that trusted only the lost key are listed and have to be enrolled again.
      </ConfirmDialog>
    </div>
  );
}

function StartDialog({ open, onClose, underWay }: { open: boolean; onClose: () => void; underWay: boolean }) {
  return (
    <Dialog open={open} onClose={onClose} size="lg" title="Rotate the job key" description="A new key is made and agents follow by themselves.">
      <StartForm onClose={onClose} underWay={underWay} />
    </Dialog>
  );
}

function StartForm({ onClose, underWay }: { onClose: () => void; underWay: boolean }) {
  const toast = useToast();
  const options = underWay ? REASONS.filter((r) => r.id === "compromised") : REASONS;
  const [reason, setReason] = useState<Reason>(options[0]!.id);
  const [agreed, setAgreed] = useState(false);
  const start = useApiMutation((r: Reason) => api.post<unknown>(`${PATH}/rotate`, { reason: r }), {
    invalidate: [PATH],
    onSuccess: () => {
      toast.success(reason === "compromised" ? "A new key is in use." : "The rotation has begun.");
      onClose();
    },
  });
  const submit = (e: FormEvent) => {
    e.preventDefault();
    start.mutate(reason);
  };
  return (
    <form onSubmit={submit} noValidate className="flex flex-col gap-3.5">
      <fieldset className="flex flex-col gap-2">
        <legend className="sr-only">Why the key is rotated</legend>
        {options.map((r) => (
          <label key={r.id} className="flex cursor-pointer items-start gap-3 rounded border border-line p-3">
            <input
              type="radio"
              name="job-key-reason"
              className="mt-1 size-4 accent-accent"
              checked={reason === r.id}
              onChange={() => {
                setReason(r.id);
                setAgreed(false);
              }}
            />
            <span className="flex flex-col gap-1">
              <span className="text-sm font-medium">{r.title}</span>
              <span className="text-sm text-muted">{r.text}</span>
            </span>
          </label>
        ))}
      </fieldset>
      {underWay && <p className="text-sm text-muted">A planned rotation is under way. Finish it before starting another; only a leak may start while it runs.</p>}
      {reason === "compromised" && (
        <label className="flex items-start gap-2 text-sm">
          <input type="checkbox" className="mt-0.5 size-4 accent-accent" checked={agreed} onChange={(e) => setAgreed(e.target.checked)} />
          <span>I understand that every older key is marked compromised and the new key takes over at once.</span>
        </label>
      )}
      <InlineError error={start.error} />
      <div className="flex flex-wrap items-center justify-end gap-2 border-t border-line pt-3">
        <Button onClick={onClose} disabled={start.isPending}>
          Cancel
        </Button>
        <Button
          type="submit"
          variant={reason === "compromised" ? "danger" : "primary"}
          disabled={reason === "compromised" && !agreed}
          loading={start.isPending}
          icon={<KeyRound className="size-4" aria-hidden />}
        >
          Make the new key
        </Button>
      </div>
    </form>
  );
}

function FinishDialog({ open, onClose, generation }: { open: boolean; onClose: () => void; generation: number }) {
  return (
    <Dialog open={open} onClose={onClose} title="Finish the rotation" description={`Key ${generation} becomes the key every device is moved to.`}>
      <FinishForm onClose={onClose} />
    </Dialog>
  );
}

function FinishForm({ onClose }: { onClose: () => void }) {
  const toast = useToast();
  const [backup, setBackup] = useState(false);
  const finish = useApiMutation(
    () => api.post<{ devicesMoved: number; devicesNotMoved: number }>(`${PATH}/finish`, { backupTakenSinceStart: backup }),
    {
      invalidate: [PATH],
      onSuccess: (r) => {
        toast.success(`Finished. ${r.devicesMoved.toLocaleString()} agents have the new key; ${r.devicesNotMoved.toLocaleString()} follow when they next connect.`);
        onClose();
      },
    },
  );
  const submit = (e: FormEvent) => {
    e.preventDefault();
    finish.mutate();
  };
  return (
    <form onSubmit={submit} noValidate className="flex flex-col gap-3.5">
      <p className="text-sm text-muted">
        From now on instructions are signed with the new key. Agents that have not reported it yet follow when they next connect. A restore of a backup taken before
        the rotation began would bring back the old key only, so take a backup now.
      </p>
      <label className="flex items-start gap-2 text-sm">
        <input type="checkbox" className="mt-0.5 size-4 accent-accent" checked={backup} onChange={(e) => setBackup(e.target.checked)} />
        <span>I took a backup of the database and the encryption key since the rotation began.</span>
      </label>
      <InlineError error={finish.error} />
      <div className="flex flex-wrap items-center justify-end gap-2 border-t border-line pt-3">
        <Button onClick={onClose} disabled={finish.isPending}>
          Cancel
        </Button>
        <Button type="submit" variant="primary" disabled={!backup} loading={finish.isPending}>
          Finish the rotation
        </Button>
      </div>
    </form>
  );
}
