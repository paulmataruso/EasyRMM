import type { Permission } from "../../../../../api/types";
import { isWaitingReceive, KIND_SEND, moveCancellable } from "../migrate/move";
import { confirmText } from "../../winmod";
import type { Tone } from "../../../../../components/ui";

// The operations of a Hyper-V host (ADR-0099 section 14): one record per operation, kept by the server and settled from the
// host's journal. Tasks shows them in one list with the VMMS jobs that no record names.

export interface HvOpStep {
  index: number;
  name: string;
  title: string;
  state: string;
  percent: number;
  jobId: string | null;
}

export interface HvOperation {
  id: string;
  deviceId: string;
  deviceName: string;
  peerDeviceIds: string[];
  kind: string;
  action: string;
  vmId: string | null;
  vmName: string | null;
  hostName: string;
  steps: HvOpStep[] | null;
  safeState: { code: string; text: string } | null;
  percent: number;
  state: string;
  open: boolean;
  epoch: number;
  hold: boolean;
  holdStartedAt: string;
  lastProgressAt: string;
  holdReleasedBy: string | null;
  createdByLabel: string;
  createdAt: string;
  winmodJobIds: string[];
  settledAt: string | null;
  adopted: boolean;
  closePending: boolean;
  /** What a kind keeps of its own: a move's pair (`pairOpId`, `role`, `moveVerdict`; ADR-0115 section 1.2). */
  detail?: Record<string, unknown> | null;
}

/** The state of a record in words. */
export const OP_STATE_TEXT: Record<string, string> = {
  recorded: "Waiting to start",
  sent: "Sent to the host",
  running: "Running",
  interrupted: "Interrupted",
  adopted: "Found on the host",
  unknown: "Not known",
  succeeded: "Finished",
  failed: "Failed",
  canceled: "Canceled",
  rolled_back: "Rolled back",
  not_started: "Not started",
  abandoned: "Closed",
};

export const OP_STATE_TONE: Record<string, Tone> = {
  recorded: "info",
  sent: "info",
  running: "info",
  interrupted: "danger",
  adopted: "warn",
  unknown: "danger",
  succeeded: "ok",
  failed: "danger",
  canceled: "neutral",
  rolled_back: "neutral",
  not_started: "neutral",
  abandoned: "neutral",
};

/** What a person may do about a record in this state (the server checks each again). */
const NEEDS_ATTENTION = new Set(["interrupted", "adopted", "unknown"]);

/** The sentence under a record: where it safely stands, and what each choice does. */
export function stateSentence(op: HvOperation): string {
  if (op.safeState?.text && (op.open || op.state === "failed" || op.state === "canceled")) return op.safeState.text;
  switch (op.state) {
    case "recorded":
      return "The request is waiting for the host to pick it up. Nothing has started.";
    case "sent":
      return "The host has the request. The server waits for its journal to say it started.";
    case "unknown":
      return "The host does not list this operation, or has not been read for hours. The virtual machine may be left as it was. Close it when you have looked at the host.";
    case "adopted":
      return "The server did not know this operation; the host's journal lists it.";
    case "not_started":
      return "The host refused it before it began, or it never reached the host. Nothing changed.";
    case "abandoned":
      return op.closePending ? "Closed here. The host's own entry is marked when it next answers." : "Closed by a person. Nothing was changed on the host.";
    default:
      return "";
  }
}

export interface OpAction {
  key: "cancel" | "recover" | "resume" | "rollback" | "close" | "release" | "endcopy" | "leftovers" | "move_now" | "cancel_move";
  label: string;
  permission: Permission;
  tone?: "danger";
}

/**
 * A switch-over of a planned failover that stopped after the failover itself began and before the replication was reversed: the replica host
 * is half failed over and the primary is off and prepared. Recover rolls back the first and cancels the second (ADR-0115 section 6.3).
 */
export function isStrandedSwitchOver(op: HvOperation): boolean {
  if (op.kind !== "replica_reverse" || op.state !== "interrupted" || !op.vmId || op.peerDeviceIds.length !== 1) return false;
  const step = (name: string) => (op.steps ?? []).find((s) => s.name === name)?.state ?? "pending";
  return step("fail_over") !== "pending" && step("fail_over") !== "skipped" && step("reverse") !== "done";
}

/**
 * The actions of a row, from its record: the same list for the row's menu, the right-click menu and the buttons. Each permission is the one the
 * server checks for its action (ops.go): Cancel, Resume, Release and Cancel the copy need hyperv.manage; Roll back, Close and Recover need
 * hyperv.destroy.
 */
export function opActions(op: HvOperation, can: (p: Permission) => boolean): OpAction[] {
  const out: OpAction[] = [];
  const jobRunning = op.state === "running" && op.winmodJobIds.length > 0;
  // A move is canceled only before the handover (ADR-0115 W3-3, S2): after it, Hyper-V finishes the move whatever a cancel says.
  const cancellable = op.kind === KIND_SEND ? moveCancellable(op) : jobRunning;
  if (cancellable && can("hyperv.manage")) out.push({ key: "cancel", label: op.kind === KIND_SEND ? "Cancel the move" : "Cancel the job", permission: "hyperv.manage" });
  // A receive that waits for its send (the browser closed after the move was confirmed): start the send, or release this host.
  if (isWaitingReceive(op) && can("hyperv.manage")) {
    out.push({ key: "move_now", label: "Move now", permission: "hyperv.manage" });
    out.push({ key: "cancel_move", label: "Cancel the move", permission: "hyperv.manage", tone: "danger" });
  }
  if (isStrandedSwitchOver(op) && can("hyperv.destroy")) out.push({ key: "recover", label: "Recover...", permission: "hyperv.destroy", tone: "danger" });
  if (op.state === "interrupted" && can("hyperv.manage")) out.push({ key: "resume", label: "Resume", permission: "hyperv.manage" });
  if (op.state === "interrupted" && can("hyperv.destroy")) out.push({ key: "rollback", label: "Roll back", permission: "hyperv.destroy", tone: "danger" });
  if (op.open && (NEEDS_ATTENTION.has(op.state) || op.state === "running" || op.state === "sent") && can("hyperv.destroy")) {
    out.push({ key: "close", label: "Close", permission: "hyperv.destroy", tone: "danger" });
  }
  if (op.open && op.hold && can("hyperv.manage")) out.push({ key: "release", label: "Release the hold", permission: "hyperv.manage", tone: "danger" });
  // A guardian copy that waits for its envelope (W3-6b): ending it deletes the one-time key and adds nothing (hyperv.op_pair_end).
  if (op.kind === "guardian_receive" && op.open && op.state === "running" && can("hyperv.manage")) {
    out.push({ key: "endcopy", label: "Cancel the copy", permission: "hyperv.manage", tone: "danger" });
  }
  if (can("hyperv.view")) out.push({ key: "leftovers", label: "Leftovers", permission: "hyperv.view" });
  return out;
}

/** What is typed to confirm an action of a record: the VM's name, or the operation's kind when it has no VM. */
export function subjectOf(op: HvOperation): string {
  return op.vmName || op.kind;
}

export const closeConfirm = (op: HvOperation) => confirmText("hyperv.op_close", subjectOf(op));
export const resumeConfirm = (op: HvOperation) => confirmText("hyperv.op_resume", subjectOf(op));
export const rollbackConfirm = (op: HvOperation) => confirmText("hyperv.op_rollback", subjectOf(op));

/** The job a Cancel is about: the running step's, or the last one the record names. */
export function currentJob(op: HvOperation): string | null {
  const running = (op.steps ?? []).find((s) => s.jobId && (s.state === "running" || s.state === "starting"));
  return running?.jobId ?? op.winmodJobIds.at(-1) ?? null;
}

/** The step line: the title and how far it is. */
export function stepText(s: HvOpStep): string {
  const state = s.state === "done" ? "done" : s.state === "running" ? `${s.percent}%` : s.state.replace(/_/g, " ");
  return `${s.title || s.name}: ${state}`;
}

/** The refusal texts of the failure safety (ADR-0099 section 14), by the code the server or the host gives. */
export const SAFETY_REFUSALS: Record<string, string> = {
  operation_exists: "This request was already made. Nothing was started a second time; the operation is listed in Tasks.",
  stale_request: "This operation changed since you looked at it. The list has been read again; check it and try again.",
  host_offline: "The Hyper-V host is not answering. Wait until it is online, then try again. Nothing was started.",
  agent_too_old: "The EasyRMM agent on the Hyper-V host is too old for this. Update it, then try again.",
  easypatch_agent_too_old: "The EasyPatch agent on this host does not wait for Hyper-V operations, and this change is too risky without it. Update the EasyPatch agent first.",
  restart_pending: "A restart or shutdown of this host is counting down or has just run. Wait ten minutes, then try again.",
  vm_operation_open: "Another operation is still open on this virtual machine (or this host). Finish, resume or close it in Tasks first.",
  not_interrupted: "Only an interrupted operation can be resumed or rolled back.",
  not_closable: "This operation is still running and making progress. Wait, or cancel its job.",
  peer_inventory_stale: "The server cannot be sure no other host uses these files, because one host has not been read lately. Nothing was deleted.",
  hyperv_operation_open: "This computer has Hyper-V operations that are not finished. Finish, roll back or close them first.",
  hyperv_hold: "A Hyper-V operation is running on this computer, so it cannot be restarted now.",
  runner_unavailable: "The host could not start its Hyper-V runner, so nothing was started.",
  reserved_parameter: "The request carried a value only the server may set.",
};
