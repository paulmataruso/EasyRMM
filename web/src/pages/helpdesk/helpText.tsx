import { Badge } from "../../components/ui";
import type { HelpRequestState } from "./types";

export const STATE_NAMES: Record<HelpRequestState, string> = { open: "Open", in_progress: "In progress", closed: "Closed" };

export function StateBadge({ state }: { state: HelpRequestState }) {
  return <Badge tone={state === "open" ? "warn" : state === "in_progress" ? "info" : "neutral"}>{STATE_NAMES[state]}</Badge>;
}

const EVENTS: Record<string, string> = {
  created: "Sent the request",
  taken: "Took the request",
  closed: "Closed the request",
  reopened: "Reopened the request",
  note: "Added a note",
  connect_asked: "Asked to connect",
  connect_allowed: "Allowed the connection",
  connect_refused: "Answered Not now",
  connect_unavailable: "The question could not be shown to the person",
  connect_timeout: "No answer to the connection question",
  connect_unasked: "Connected without asking",
  screenshot_deleted: "Deleted the screenshots",
  screenshot_expired: "The screenshots reached their keeping time and were deleted",
};

export function eventText(kind: string, actor: string): string {
  const what = EVENTS[kind] ?? kind.replaceAll("_", " ");
  return actor ? `${actor}: ${what}` : what;
}
