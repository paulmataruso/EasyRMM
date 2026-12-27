import { useEffect, useRef, useState } from "react";
import { Link } from "react-router";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api } from "../../../../../api/client";
import { useApi } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { ConfirmDialog, Dialog } from "../../../../../components/Dialog";
import { Alert, Badge, Button, Field, InlineError, Input, SelectField, Spinner, type Tone } from "../../../../../components/ui";
import { formatSize } from "../../../../../lib/format";
import { confirmText, readModule, runWinmod, useWinmodRead } from "../../winmod";
import { cannotOpenText, useWarmTpm } from "../guardian/tpm";
import { refusalText } from "../refusals";
import { useSwitches } from "../network/switches";
import { usePeerHosts } from "../replica/useReplica";
import { opsPath } from "../tasks/OperationDialogs";
import type { HvOperation } from "../tasks/operations";
import { FolderField } from "../transfer/FolderField";
import { useFreeBytes } from "../transfer/useTransfer";
import { performanceName, TrustHostDialog } from "../trust/dialogs";
import { useTrustStatus } from "../trust/useTrust";
import type { HvStatus } from "../types";
import type { VmDialogProps } from "../vmRegistry";
import {
  clusterOutcomeText,
  idsText,
  isMoveReceive,
  isMoveSend,
  MOVE_CHECK,
  MOVE_RECEIVE,
  MOVE_SEND,
  moveCancellable,
  moveOutcome,
  networksParam,
  outcomeText,
  pairOf,
  sizeMb,
  switchPlan,
  type MoveChecked,
  moveText,
  type MoveStep,
} from "./move";

/** How often the wizard reads both hosts' journals while a move runs. */
export const MOVE_POLL_MS = 4_000;
/** How long the wizard waits for the destination to be ready before it gives up (the receive stays; Tasks offers Move now). */
const READY_WAIT_MS = 3 * 60_000;

type Row = { key: string; label: string; tone: Tone; text: string; blocks: boolean };

const sleep = (ms: number) => new Promise((r) => window.setTimeout(r, ms));

/**
 * Move to another host (ADR-0115 section 10): where, the checks as their reads arrive, the VM's name typed once, then both hosts' progress,
 * Cancel until the handover, and the server's verdict. The server checks everything again (both sites, the domain, encryption, open consoles,
 * replication, the vTPM) and each host checks its own part before its journal is written.
 */
export function MoveWizard({ device, vm, onClose }: VmDialogProps) {
  const peers = usePeerHosts(device);
  const [destId, setDestId] = useState("");
  const dest = peers.find((p) => p.id === destId);
  const destStatus = useWinmodRead<HvStatus>(destId, "hyperv.status", {}, destId !== "", 120);
  const srcStatus = useWinmodRead<HvStatus>(device.id, "hyperv.status", {}, true, 120);
  const [path, setPath] = useState("");
  const [checked, setChecked] = useState<MoveChecked | null>(null);
  const [typed, setTyped] = useState("");
  const [pair, setPair] = useState<{ recv: string; send: string } | null>(null);
  const [startError, setStartError] = useState<Error | null>(null);
  const [starting, setStarting] = useState("");
  const client = useQueryClient();

  // The parent folder starts as the destination's default folder for virtual machines.
  const defaultPath = destStatus.data?.data?.host?.vmPath ?? "";
  useEffect(() => {
    if (destId && path === "" && defaultPath) setPath(defaultPath);
  }, [destId, defaultPath, path]);

  const check = useMutation<MoveChecked, Error, void>({
    mutationFn: async () => {
      const out = await runWinmod<MoveChecked>(device.id, MOVE_CHECK, { vmId: vm.id, vmName: vm.name, peerDeviceId: destId, path: path.trim() });
      if (out.failure) throw new Error(moveText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data as MoveChecked;
    },
    onSuccess: setChecked,
  });

  const start = async () => {
    if (!checked || !dest) return;
    setStartError(null);
    const ids = pair ?? { recv: crypto.randomUUID(), send: crypto.randomUUID() };
    const plan = switchPlan(checked, destSwitches);
    try {
      setStarting(`Preparing ${dest.name}…`);
      const recv = await runWinmod(
        dest.id,
        MOVE_RECEIVE,
        { vmId: vm.id, vmName: vm.name, peerDeviceId: device.id, path: path.trim(), sizeMb: sizeMb(checked), networks: networksParam(plan), pairOpId: ids.send, opId: ids.recv },
        confirmText(MOVE_RECEIVE, vm.name),
      );
      if (recv.failure) throw new Error(moveText(recv.failure));
      if (recv.lost) throw new Error(recv.lost);
      setPair(ids);
      setStarting(`Waiting for ${dest.name} to be ready…`);
      await waitReady(dest.id, device.id, ids.recv);
      setStarting(`Starting the move on ${device.name}…`);
      for (let attempt = 0; ; attempt++) {
        const send = await runWinmod(
          device.id,
          MOVE_SEND,
          { vmId: vm.id, vmName: vm.name, peerDeviceId: dest.id, path: path.trim(), pairOpId: ids.recv, opId: ids.send },
          confirmText(MOVE_SEND, vm.name),
        );
        // The server binds the send only to a receive it read within two minutes at its wait: read it again and try once more.
        if (send.failure?.code === "receive_not_ready" && attempt < 3) {
          await readModule(dest.id, "hyperv.op_status", {}, { maxAgeSeconds: 5 }).catch(() => undefined);
          await sleep(5_000);
          continue;
        }
        if (send.failure) throw new Error(moveText(send.failure));
        if (send.lost) throw new Error(send.lost);
        break;
      }
    } catch (e) {
      setStartError(e as Error);
    } finally {
      setStarting("");
      void client.invalidateQueries({ queryKey: ["winmod", device.id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") });
    }
  };

  const switches = useSwitches(dest ?? device, destId !== "");
  const destSwitches = destId ? (switches.data?.data?.switches ?? []) : [];

  if (pair && !starting && !startError) {
    return <MoveProgress device={device} dest={dest} vmName={vm.name} pair={pair} onClose={onClose} />;
  }

  const rows = checked && dest ? <CheckRows device={device} dest={dest} vmId={vm.id} checked={checked} path={path.trim()} srcStatus={srcStatus.data?.data ?? null} destStatus={destStatus.data?.data ?? null} destSwitches={destSwitches} /> : null;
  const blocked = checked ? !checked.ready || switchPlan(checked, destSwitches).some((p) => !p.destId) : true;
  const ready = checked !== null && !blocked && typed.trim() === vm.name && !starting;
  return (
    <Dialog
      open
      onClose={onClose}
      title={`Move ${vm.name} to another host`}
      size="lg"
      footer={
        <>
          <Button onClick={onClose}>Close</Button>
          <Button variant="primary" disabled={!ready} loading={starting !== ""} onClick={() => void start()}>
            Move
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-4 text-sm">
        <SelectField
          label="Move to"
          value={destId}
          onChange={(e) => {
            setDestId(e.target.value);
            setPath("");
            setChecked(null);
          }}
          hint="Another Hyper-V host of this organization, in the same Active Directory domain."
        >
          <option value="">Choose a computer</option>
          {peers.map((p) => (
            <option key={p.id} value={p.id}>
              {p.name}
            </option>
          ))}
        </SelectField>
        {dest && (
          <FolderField
            device={dest}
            label={`Folder on ${dest.name}`}
            value={path}
            onChange={(v) => {
              setPath(v);
              setChecked(null);
            }}
            neededMb={checked ? sizeMb(checked) : 0}
          />
        )}
        {dest && <p className="text-xs text-muted">The virtual machine goes into a new folder named after it, inside this one: {path.trim() ? `${path.trim().replace(/\\+$/, "")}\\${vm.name}` : "…"}</p>}
        <div>
          <Button disabled={!dest || path.trim() === "" || check.isPending} loading={check.isPending} onClick={() => check.mutate()}>
            Check the move
          </Button>
        </div>
        {check.isPending && <Spinner label="Asking Hyper-V on both hosts…" />}
        <InlineError error={check.error} />
        {rows}
        {checked && dest && !blocked && (
          <>
            <Alert tone="info">
              {vm.name} moves from {device.name} to {dest.name}
              {checked.state === "running" ? " while it runs" : ""}. Its disks ({formatSize(checked.disks.reduce((n, d) => n + d.sizeBytes, 0))}) are copied first and it stays on{" "}
              {device.name} until the last moment. If anything fails before then, it stays on {device.name}.
            </Alert>
            <Field label={`Type ${vm.name} to confirm`}>
              <Input aria-label="Name of the virtual machine" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
            </Field>
          </>
        )}
        {starting && <Spinner label={starting} />}
        <InlineError error={startError} />
        {startError && pair && <p className="text-xs text-muted">{dest?.name ?? "The destination"} may still wait for the move: its Tasks offer Move now and Cancel the move.</p>}
      </div>
    </Dialog>
  );
}

/** Waits until the destination's record shows the receive running at its wait step, reading its journal as it goes. */
export async function waitReady(destId: string, shownOn: string, recvId: string) {
  const until = Date.now() + READY_WAIT_MS;
  while (Date.now() < until) {
    await readModule(destId, "hyperv.op_status", {}, { maxAgeSeconds: 5 }).catch(() => undefined);
    const list = await api.get<{ items: HvOperation[] }>(opsPath(shownOn));
    const rec = list.items.find((o) => o.id === recvId);
    if (rec && !rec.open) throw new Error(rec.safeState?.text || `${rec.hostName} did not get ready for the move (${rec.state}).`);
    if (rec?.state === "running" && (rec.steps ?? []).some((s) => s.name === "await" && s.state === "running")) return;
    await sleep(3_000);
  }
  throw new Error("The destination is not ready yet.");
}

/** The checks, filled in as the reads arrive. A row that blocks keeps the Move button off. */
function CheckRows({ device, dest, vmId, checked, path, srcStatus, destStatus, destSwitches }: {
  device: Device;
  dest: Device;
  vmId: string;
  checked: MoveChecked;
  path: string;
  srcStatus: HvStatus | null;
  destStatus: HvStatus | null;
  destSwitches: { id: string; name: string }[];
}) {
  const { can } = useAuth();
  const [trusting, setTrusting] = useState(false);
  const srcTrust = useTrustStatus(device.id).data?.data ?? null;
  const destTrust = useTrustStatus(dest.id).data?.data ?? null;
  const opens = useWarmTpm(device.id, dest.id, vmId, true, false);
  const free = useFreeBytes(dest, path);
  const rows: Row[] = [];
  const add = (key: string, label: string, ok: boolean | null, text: string, blocks = true) =>
    rows.push({ key, label, tone: ok === null ? "neutral" : ok ? "ok" : blocks ? "danger" : "warn", text, blocks: ok === false && blocks });
  add("online", "Both hosts online", device.online && dest.online, device.online && dest.online ? "Yes." : `${!device.online ? device.name : dest.name} is offline.`);
  add(
    "domain",
    "Same domain",
    srcTrust && destTrust ? srcTrust.domain.toLowerCase() === destTrust.domain.toLowerCase() && srcTrust.domain !== "" : null,
    srcTrust && destTrust ? (srcTrust.domain && srcTrust.domain.toLowerCase() === destTrust.domain.toLowerCase() ? srcTrust.domain : `${srcTrust.domain || "none"} and ${destTrust.domain || "none"}`) : "Reading both hosts…",
  );
  const dm = destStatus?.host?.migration;
  const migrationOn = (m: { enabled: boolean; authentication: string } | undefined | null) => (m ? m.enabled && m.authentication.toLowerCase() === "kerberos" : null);
  const srcOn = migrationOn(checked.host);
  const destOn = migrationOn(dm);
  add(
    "migration",
    "Migration on both, with Kerberos",
    srcOn === null || destOn === null ? null : srcOn && destOn,
    srcOn === false ? `Set it up in ${device.name}'s Migration card (Host section).` : destOn === false ? `Set it up in ${dest.name}'s Migration card (Host section).` : srcOn && destOn ? "Yes." : "Reading…",
  );
  const encrypted = checked.host.performance === "smb" && dm?.performance === "smb" && destTrust?.smbEncryption === true;
  add(
    "encryption",
    "Encryption",
    destTrust && dm ? encrypted : null,
    encrypted
      ? "Memory and disks go over SMB, and the destination requires SMB encryption."
      : `Not encrypted (${performanceName(checked.host.performance)}). The server refuses the move unless the organization allows unencrypted migration traffic.`,
    false,
  );
  const needs = checked.sizeBytes;
  add("space", `Space on ${dest.name}`, free === null ? null : free > needs, free === null ? "Reading…" : `${formatSize(free)} free; the move needs about ${formatSize(needs)}, and EasyRMM keeps a reserve.`);
  for (const p of switchPlan(checked, destSwitches)) {
    add(`switch-${p.adapterId}`, `Network: ${p.adapter}`, destSwitches.length === 0 ? null : p.destId !== null, p.destId ? `Connects to ${p.switchName} on ${dest.name}.` : `${dest.name} has no virtual switch named ${p.switchName}. Create one there, or connect the adapter to a switch both hosts have.`);
  }
  add("tpm", "The virtual machine's TPM", opens, opens === null ? "Reading…" : opens ? (checked.tpm ? `${dest.name} can open it.` : "No TPM to open.") : cannotOpenText(dest));
  add(
    "hyperv",
    "Hyper-V's own check",
    checked.problems.length === 0,
    checked.problems.length === 0 ? `Hyper-V says it can move to ${checked.destination}.` : checked.problems.map((p) => refusalText(p) + idsText(p.ids)).join(" "),
  );
  const untrusted = checked.problems.some((p) => p.code === "peer_not_trusted");
  return (
    <div className="flex flex-col gap-2">
      <ul className="flex flex-col gap-1.5" aria-label="Checks">
        {rows.map((r) => (
          <li key={r.key} className="flex items-start gap-2">
            <Badge tone={r.tone}>{r.tone === "ok" ? "OK" : r.tone === "neutral" ? "…" : r.blocks ? "No" : "Note"}</Badge>
            <span>
              <span className="font-medium">{r.label}.</span> {r.text}
            </span>
          </li>
        ))}
      </ul>
      {untrusted &&
        (can("hyperv.trust") ? (
          <div>
            <Button onClick={() => setTrusting(true)}>Trust {device.name} on {dest.name}…</Button>
          </div>
        ) : (
          <p className="text-xs text-muted">Ask an organization administrator to trust {device.name} on {dest.name}.</p>
        ))}
      {trusting && <TrustHostDialog device={dest} onClose={() => setTrusting(false)} />}
      {srcStatus === null && <p className="text-xs text-muted">Reading {device.name}…</p>}
    </div>
  );
}

/** Both hosts' records of the move, side by side, with Cancel until the handover and the server's verdict at the end. */
export function MoveProgress({ device, dest, vmName, pair, cluster = false, onClose }: { device: Device; dest: Device | undefined; vmName: string; pair: { recv: string; send: string }; cluster?: boolean; onClose: () => void }) {
  const ops = useApi<{ items: HvOperation[] }>(opsPath(device.id), undefined, { refetchInterval: MOVE_POLL_MS });
  const send = ops.data?.items.find((o) => o.id === pair.send && isMoveSend(o));
  const recv = ops.data?.items.find((o) => o.id === pair.recv && isMoveReceive(o));
  const outcome = moveOutcome(send, recv);
  const done = outcome === "moved" || outcome === "not_moved" || outcome === "unresolved";
  const [canceling, setCanceling] = useState(false);
  const asked = useRef(false);
  // The server settles both records from the hosts' journals; this asks for them so it does not wait for its own next look.
  useEffect(() => {
    if (done) return;
    const t = window.setInterval(() => {
      void readModule(device.id, "hyperv.op_status", {}, { maxAgeSeconds: 3 }).catch(() => undefined);
      if (dest) void readModule(dest.id, "hyperv.op_status", {}, { maxAgeSeconds: 3 }).catch(() => undefined);
    }, MOVE_POLL_MS);
    return () => window.clearInterval(t);
  }, [device.id, dest, done]);
  const a = device.name;
  const b = dest?.name ?? "the other host";
  const cancellable = moveCancellable(send);
  return (
    <Dialog open onClose={onClose} title={`Moving ${vmName} to ${b}`} size="lg" footer={<Button onClick={onClose}>{done ? "Close" : "Close (it goes on)"}</Button>}>
      <div className="flex flex-col gap-4 text-sm">
        <Alert tone={outcome === "moved" ? "ok" : outcome === "not_moved" ? "warn" : outcome === "unresolved" ? "danger" : "info"}>{cluster ? clusterOutcomeText(outcome, vmName, a, b, send?.state === "failed") : outcomeText(outcome, vmName, a, b)}</Alert>
        <div className="grid gap-3 sm:grid-cols-2">
          <Lane title={`${b} (receives)`} op={recv} />
          <Lane title={`${a} (sends)`} op={send} />
        </div>
        {!done && send && !cancellable && outcome === "handing_over" && <p className="text-xs text-muted">The virtual machine is being handed over; this cannot be canceled now.</p>}
        {cancellable && (
          <div>
            <Button variant="danger" onClick={() => setCanceling(true)}>
              Cancel the move
            </Button>
          </div>
        )}
        {asked.current && !done && <p className="text-xs text-muted">The cancel was asked. Where the virtual machine is will be read from both hosts.</p>}
        {outcome === "moved" && dest && (
          <p>
            <Link to={`/devices/${dest.id}`} className="font-medium text-accent hover:underline">
              Open {dest.name}
            </Link>
          </p>
        )}
        {canceling && send && (
          <CancelMove
            cluster={cluster}
            device={device}
            send={send}
            vmName={vmName}
            onClose={(ok) => {
              if (ok) asked.current = true;
              setCanceling(false);
            }}
          />
        )}
      </div>
    </Dialog>
  );
}

function Lane({ title, op }: { title: string; op: HvOperation | undefined }) {
  return (
    <div className="rounded-md border border-border p-3">
      <div className="mb-1 font-medium">{title}</div>
      {!op ? (
        <Spinner label="Waiting for its record…" />
      ) : (
        <ul className="text-xs text-muted">
          {(op.steps ?? []).map((s) => (
            <li key={s.index}>
              {s.title || s.name}: {s.state === "running" ? `${s.percent}%` : s.state.replace(/_/g, " ")}
            </li>
          ))}
          <li className="mt-1">{pairOf(op).moveVerdict ? "" : op.open ? `${op.percent}%` : op.state.replace(/_/g, " ")}</li>
        </ul>
      )}
    </div>
  );
}

/** Asks Hyper-V to cancel the move's job. Whether it was canceled is read from both hosts afterwards, never from the answer. */
function CancelMove({ device, send, vmName, cluster, onClose }: { device: Device; send: HvOperation; vmName: string; cluster: boolean; onClose: (asked: boolean) => void }) {
  const job = ((send.steps ?? []).find((s) => s.name === "move") as MoveStep | undefined)?.jobId ?? "";
  const run = useMutation<unknown, Error, void>({
    mutationFn: async () => {
      const out = await runWinmod(device.id, "hyperv.job_cancel", { jobId: job, opId: send.id, epoch: send.epoch }, confirmText("hyperv.job_cancel", job));
      if (out.failure) throw new Error(refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
  });
  return (
    <ConfirmDialog
      open
      onClose={() => onClose(false)}
      title={`Cancel the move of ${vmName}?`}
      confirmLabel="Cancel the move"
      tone="danger"
      confirmText={vmName}
      loading={run.isPending}
      error={run.error}
      onConfirm={() => run.mutate(undefined, { onSuccess: () => onClose(true) })}
    >
      {cluster ? (
        <p>The cluster stops the live migration and {vmName} keeps running on {device.name}, as before.</p>
      ) : (
        <p>Hyper-V stops copying and {vmName} keeps running on {device.name}, as before. What was copied to the other host is listed in its Leftovers.</p>
      )}
    </ConfirmDialog>
  );
}
