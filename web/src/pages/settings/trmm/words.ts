// The words for the codes the import's answers carry.

import type { Tone } from "../../../components/ui";

export const SORTS = [
  { id: "can_move", label: "Can move", tone: "ok" },
  { id: "already", label: "Already in EasyRMM", tone: "info" },
  { id: "offline", label: "Offline in TRMM", tone: "neutral" },
  { id: "needs_look", label: "Needs a look", tone: "warn" },
  { id: "stays", label: "Stays on TRMM", tone: "neutral" },
] as const satisfies readonly { id: string; label: string; tone: Tone }[];

const SORT_REASONS: Record<string, string> = {
  macos: "macOS",
  older_windows: "A Windows older than Windows 10 or Server 2016",
  windows_32bit: "32-bit Windows",
  windows_processor: "A processor EasyRMM's Windows agent does not run on",
  unknown_platform: "An operating system EasyRMM does not recognize",
  unknown_windows_version: "A Windows version EasyRMM does not recognize",
  duplicate_serial: "Another computer has the same serial number",
  junk_serial: "No usable serial number",
  hostname_in_two_sites: "The same host name is in two of the sites",
  pipe_in_name: "The name has a | in it",
  offline: "Offline in TRMM",
  overdue: "Overdue in TRMM",
};

export function sortReason(sort: string, reason: string): string {
  if (reason) return SORT_REASONS[reason] ?? reason;
  if (sort === "already") return "A device here has the same serial number and host name";
  return "";
}

export const ACTIONS: Record<string, { label: string; tone: Tone }> = {
  create: { label: "Create", tone: "ok" },
  join: { label: "Joins", tone: "warn" },
  linked: { label: "Linked", tone: "info" },
};

export const STATES: Record<string, { label: string; tone: Tone }> = {
  moved: { label: "Moved", tone: "ok" },
  waiting: { label: "Waiting", tone: "info" },
  unreachable: { label: "Not reachable in TRMM", tone: "warn" },
  cannot_move: { label: "Cannot move", tone: "neutral" },
};

export const OUTCOMES: Record<string, { label: string; tone: Tone }> = {
  queued: { label: "Queued", tone: "neutral" },
  calling: { label: "Installing", tone: "info" },
  installed: { label: "Installed", tone: "ok" },
  already_enrolled: { label: "Already had EasyRMM", tone: "ok" },
  failed: { label: "Installer failed", tone: "danger" },
  unreachable: { label: "Not reachable", tone: "warn" },
  refused: { label: "Not run", tone: "warn" },
  no_answer: { label: "No answer", tone: "warn" },
  not_started: { label: "Not started", tone: "neutral" },
  error: { label: "Error", tone: "danger" },
};

const MOVE_REASONS: Record<string, string> = {
  moved_site: "It is no longer in one of this import's sites in TRMM.",
  not_online: "It was not online in TRMM.",
  platform: "Its operating system cannot run EasyRMM's agent.",
  gone_from_trmm: "TRMM no longer has it.",
  key_refused: "TRMM refused the API key.",
  key_expired: "The API key was held for two hours and dropped.",
  stopped: "The run was stopped.",
  server_stopped: "The EasyRMM server restarted.",
  trmm_timeout: "The computer did not answer TRMM in time.",
  trmm_nats_down: "TRMM's connection to its agents is down.",
  trmm_unreachable: "TRMM could not be reached.",
  trmm_error: "TRMM answered with an error.",
  trmm_answer: "TRMM's answer was not one EasyRMM understands.",
  call_timeout: "The call did not answer in time.",
  device_in_other_site: "The installer named a device of another site, so it is not linked.",
  device_unknown: "The installer named a device this server does not have.",
};

export function moveReason(reason: string): string {
  return reason ? (MOVE_REASONS[reason] ?? reason) : "";
}

export const END_REASONS: Record<string, string> = {
  finished: "The run finished.",
  stopped: "The run was stopped.",
  server_stopped: "The run ended because the EasyRMM server restarted.",
  key_expired: "The run ended because the API key was dropped after two hours.",
  key_refused: "The run ended because TRMM refused the API key.",
};

export const CANDIDATES: Record<string, string> = {
  same_hostname: "same host name",
  same_serial: "same serial number",
  shared_serial: "a serial number other computers share",
  enrolled_by_run: "enrolled by this run",
};
