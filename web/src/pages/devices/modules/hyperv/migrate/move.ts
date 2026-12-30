import { refusalText } from "../refusals";
import type { HvOperation, HvOpStep } from "../tasks/operations";

// The move of a virtual machine to another host (ADR-0115 sections 3 and 10; W3-3b): the answer of the check, and the rules the wizard and
// Tasks share. A move is a pair of records, the receive on the destination (B) and the send on the source (A); the server judges where the
// VM ended up from fresh reads of both hosts and writes its verdict into both records (`detail.moveVerdict`).

export const MOVE_CHECK = "hyperv.vm_migrate_check";
export const MOVE_RECEIVE = "hyperv.vm_migrate_receive";
export const MOVE_SEND = "hyperv.vm_migrate";
export const KIND_RECEIVE = "migrate_receive";
export const KIND_SEND = "migrate_send";
// A move of a clustered virtual machine to another node (W3-8b) is the same kind of pair, with the cluster doing the move.
export const CLUSTER_RECEIVE = "hyperv.cluster_vm_receive";
export const CLUSTER_MOVE = "hyperv.cluster_vm_move";
export const KIND_CLUSTER_RECEIVE = "cluster_receive";
export const KIND_CLUSTER_MOVE = "cluster_move";

/** Whether a record is the sending half of a move, and whether it is the receiving half. */
export const isMoveSend = (op: Pick<HvOperation, "kind">) => op.kind === KIND_SEND || op.kind === KIND_CLUSTER_MOVE;
export const isMoveReceive = (op: Pick<HvOperation, "kind">) => op.kind === KIND_RECEIVE || op.kind === KIND_CLUSTER_RECEIVE;

/** One reason the check gives that the move cannot start: an EasyRMM refusal code, and Hyper-V's message numbers when Hyper-V said it. */
export interface MoveProblem {
  code: string;
  message: string;
  ids: number[];
}

/** What `vm_migrate_check` answers (Go: migrate.Checked). */
export interface MoveChecked {
  vmId: string;
  vmName: string;
  state: string;
  generation: number;
  sizeBytes: number;
  memoryBytes: number;
  disks: { path: string; sizeBytes: number }[];
  adapters: { id: string; name: string; switchName: string; connected: boolean }[];
  checkpoints: number;
  tpm: boolean;
  destination: string;
  folder: string;
  host: { enabled: boolean; authentication: string; performance: string };
  ports: { migration: boolean; smb: boolean };
  hyperv: { ran: boolean; returnValue: number; jobState: number; errorCode: number; seconds: number; errors: { id: number; message: string }[] };
  problems: MoveProblem[];
  ready: boolean;
}

/** What a step of a record carries for a move, beyond the common fields: the state the VM started in, and the VM as the host sees it now. */
export interface MoveStep extends HvOpStep {
  startState?: number;
  /** A role's move only: live or quick. */
  moveType?: "live" | "quick";
  vmNow?: { present: boolean; enabledState: number | null; at: string };
}

/** The pair detail the server keeps in a half's record. */
export interface PairDetail {
  pairOpId?: string;
  role?: "receive" | "send";
  bind?: Record<string, string>;
  moveVerdict?: "pending" | "moved" | "not_moved" | "unresolved";
  pairEnding?: string;
}

export const pairOf = (op: Pick<HvOperation, "detail">): PairDetail => (op.detail ?? {}) as PairDetail;

const stepOf = (op: HvOperation | undefined, name: string): MoveStep | undefined => (op?.steps ?? []).find((s) => s.name === name) as MoveStep | undefined;

/**
 * Whether a move can still be canceled: its job runs and the source still shows the VM in the state it started in (S2). At the handover the
 * VM leaves that state (a running VM's EnabledState goes from 2 to 4) and then the source; after that a cancel does not stop the move, so it
 * is not offered. Whether a cancel worked is never read from its answer: only the records, read again from both hosts, say it.
 */
export function moveCancellable(send: HvOperation | undefined): boolean {
  const move = stepOf(send, "move");
  if (!send || !isMoveSend(send) || send.state !== "running" || !move || move.state !== "running" || !move.jobId) return false;
  // A quick migration saves the machine and starts it on the other node: it is not canceled half-way.
  if (send.kind === KIND_CLUSTER_MOVE && move.moveType !== "live") return false;
  const now = move.vmNow;
  return now !== undefined && now.present && move.startState !== undefined && now.enabledState === move.startState;
}

/** Where a move stands, for the wizard's last step and Tasks: from the verdict, else from the two records. */
export type MoveOutcome = "preparing" | "waiting" | "moving" | "handing_over" | "judging" | "moved" | "not_moved" | "unresolved";

export function moveOutcome(send: HvOperation | undefined, recv: HvOperation | undefined): MoveOutcome {
  const verdict = (send && pairOf(send).moveVerdict) || (recv && pairOf(recv).moveVerdict);
  if (verdict === "moved" || verdict === "not_moved" || verdict === "unresolved") return verdict;
  if (!send) return recv && stepOf(recv, "await")?.state === "running" ? "waiting" : "preparing";
  if (send.open) {
    const move = stepOf(send, "move");
    if (move?.state === "running" && move.vmNow && move.moveType !== "quick" && !moveCancellable(send)) return "handing_over";
    return "moving";
  }
  if (send.state === "not_started") return "not_moved";
  return "judging";
}

/** The sentence of each outcome; `a` and `b` are the two hosts' names. */
export function outcomeText(o: MoveOutcome, vm: string, a: string, b: string): string {
  switch (o) {
    case "preparing":
      return `${b} is preparing the folder for ${vm}.`;
    case "waiting":
      return `${b} is ready and waits for ${vm}.`;
    case "moving":
      return `${vm} is being copied to ${b}. It stays on ${a} until the last moment; a failure or a Cancel now leaves it on ${a}.`;
    case "handing_over":
      return `Hyper-V is handing ${vm} over to ${b}. This cannot be canceled now.`;
    case "judging":
      return `The move has ended. The server is reading both hosts to say where ${vm} is.`;
    case "moved":
      return `${vm} is on ${b} now.`;
    case "not_moved":
      return `${vm} was not moved: it is on ${a}. What was copied to ${b} is listed in its Leftovers.`;
    case "unresolved":
      return `The server cannot say where ${vm} is: neither host shows it. Nothing is deleted. Look at both hosts' last reads in Tasks before you do anything.`;
  }
}

/** The sentence of each outcome of a role's move between two nodes; `failed` says the move's own record ended in a failure. */
export function clusterOutcomeText(o: MoveOutcome, vm: string, a: string, b: string, failed: boolean): string {
  switch (o) {
    case "preparing":
      return `${b} is getting ready for ${vm}.`;
    case "waiting":
      return `${b} is ready and waits for ${vm}.`;
    case "moving":
      return `The cluster is moving ${vm} from ${a} to ${b}.`;
    case "handing_over":
      return `The cluster is handing ${vm} over to ${b}. This cannot be canceled now.`;
    case "judging":
      return `The move has ended. The server is reading both nodes to say where ${vm} is.`;
    case "moved":
      return failed ? `${vm} is on ${b} now, but the move did not finish cleanly there. Look at its state in the Cluster section, and start it if it is offline.` : `${vm} is on ${b} now.`;
    case "not_moved":
      return `${vm} was not moved: it is on ${a}. If its role is offline, start it in the Cluster section.`;
    case "unresolved":
      return `The server cannot say which node has ${vm}. Nothing is deleted. Read the cluster on both nodes before you do anything.`;
  }
}

/** The text of a pair's half in Tasks: "Paired with HV2: receive web-01". */
export function pairLabel(op: HvOperation, peerName: string | undefined): string | null {
  const role = pairOf(op).role;
  if (!role) return null;
  return `Paired with ${peerName ?? "another host"}: ${role} ${op.vmName ?? ""}`.trim();
}

/** A receive that waits for its send: Tasks offers Move now (on the source) and Cancel the move (here). */
export function isWaitingReceive(op: HvOperation): boolean {
  return isMoveReceive(op) && op.open && op.state === "running" && stepOf(op, "await")?.state === "running" && !pairOf(op).pairEnding;
}

/** Each connected adapter and the switch of the same name on the destination (Hyper-V connects it by name), or null when B has none. */
export function switchPlan(c: MoveChecked, destSwitches: { id: string; name: string }[]): { adapterId: string; adapter: string; switchName: string; destId: string | null }[] {
  return c.adapters
    .filter((a) => a.connected)
    .map((a) => ({ adapterId: a.id, adapter: a.name, switchName: a.switchName, destId: destSwitches.find((s) => s.name === a.switchName)?.id ?? null }));
}

/** The receive's `networks`: adapter=switch pairs, both by ID. */
export const networksParam = (plan: ReturnType<typeof switchPlan>) =>
  plan
    .filter((p) => p.destId)
    .map((p) => `${p.adapterId}=${p.destId}`)
    .join(",");

/** The size the receive reserves, in MiB, from the check. */
export const sizeMb = (c: MoveChecked) => Math.max(1, Math.ceil(c.sizeBytes / 2 ** 20));

/** Hyper-V's message numbers, for a problem's sentence. */
export const idsText = (ids: number[]) => (ids.length ? ` (Hyper-V ${ids.join(", ")})` : "");

/**
 * The sentence of a refusal of the move. `switch_missing` has its own text here: the network area's sentence is about an adapter of this
 * host, while a move's is about the destination's switches (Hyper-V connects an adapter to the switch of the same name there).
 */
export function moveText(f: { code: string; message: string }): string {
  if (f.code === "switch_missing") return `${f.message} Create a virtual switch of the same name on the destination, or connect the adapter to a switch both hosts have, and check again.`;
  // The node's message names the adapter and the switch.
  if (f.code === "protected_network") return f.message;
  return refusalText(f);
}
