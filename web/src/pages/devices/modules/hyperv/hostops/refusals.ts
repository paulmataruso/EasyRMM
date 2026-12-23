/** What each refusal code of the operations scripts says to a person: the plain sentence and the next step (ADR-0099 section 1b). */
export const HOSTOPS_REFUSALS: Record<string, string> = {
  already_started: "This was started already. Nothing was changed. Read the operation again.",
  stale_request: "The operation changed since you opened this. Nothing was changed. Read it again and then choose.",
  runner_unavailable: "The Hyper-V runner cannot be started on this computer, so nothing was started. The text says why. Repair the runner from the computer's Hyper-V Tasks.",
  runner_busy: "The Hyper-V runner is working now. Repair it when it has stopped.",
  not_interrupted: "This operation is not interrupted, so it cannot be resumed or rolled back.",
  no_rollback: "There is nothing to undo in this operation. Resume it, or close it.",
  not_closable: "This operation is still running and making progress. Wait, or cancel its job.",
  no_hold: "This computer holds nothing for that operation. It may be released already.",
  job_finished: "The job had already ended, so nothing was canceled.",
  not_cancellable: "Hyper-V says this job cannot be canceled now.",
  cancel_refused: "Hyper-V refused to cancel the job. Its code is in the message.",
  replica_job: "A Replica job is not canceled here.",
  merge_job: "A merge is never canceled: stopping it half-way can damage the disks. Wait for it to end.",
  not_allowed: "This kind of job is not canceled from here.",
  not_waiting: "This host is not waiting for the virtual machine any more, so there is nothing to release. Read the operation again.",
  vm_arrived: "The virtual machine is on this host now, so its move cannot be canceled here. Read both hosts again.",
};
