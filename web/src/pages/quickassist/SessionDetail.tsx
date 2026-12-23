import { Dialog } from "../../components/Dialog";
import { Button } from "../../components/ui";
import type { QuickAssistSession } from "../../api/types";
import { formatDateTime } from "../../lib/format";

/** The steps of a session's start, in order, as the server names them (ADR-0080). */
export const START_STEPS: { key: string; label: string; note?: string }[] = [
  { key: "allowed", label: "User clicked Allow" },
  { key: "enrolled", label: "Server heard of the request" },
  { key: "accepted", label: "Technician accepted" },
  { key: "runnerTold", label: "Runner told of the accept" },
  { key: "downloadStarted", label: "Remote-control program download began" },
  { key: "downloadDone", label: "Remote-control program downloaded and checked" },
  { key: "meshStarted", label: "Remote-control program started" },
  { key: "nodeIdFound", label: "Computer's remote id found by the runner" },
  { key: "nodeIdSeen", label: "Server received the remote id" },
  { key: "nodeOnline", label: "Computer online for remote control" },
  { key: "consoleReady", label: "Connect shown to the technician" },
  { key: "directStarted", label: "Direct engine: stream to the server open" },
  { key: "directFirstFrame", label: "Direct engine: first picture of the desktop sent" },
];

export const CLEANUP_TEXT: Record<QuickAssistSession["cleanup"], string> = {
  none: "Cleaning up on the computer",
  verified: "Cleaned up, verified",
  residue: "Something was left behind",
  unconfirmed: "Not confirmed by the computer",
};

/**
 * Said wherever a technician works in a running session (decided by the owner, 2026-12-03): the remote screen cannot
 * answer a Windows UAC prompt or unlock a locked screen, so the person at the computer has to. Written for the
 * technician, and engine-neutral, since any remote engine has this limit.
 */
export const UAC_NOTE = "A Quick Assist session cannot click Windows UAC prompts or the lock screen. If one appears, ask the user to click it on their computer.";

/** Seconds with one decimal, or "" for a step with no time. */
export function seconds(ms: number): string {
  return `${(ms / 1000).toFixed(1)} s`;
}

/**
 * What happened to one session: how it started, step by step, so a slow start can be found, and how its cleanup on the
 * computer stands. A step the server cannot know (the first picture of the desktop) says so.
 */
export function SessionDetail({ session, onClose }: { session: QuickAssistSession; onClose: () => void }) {
  const steps = session.steps ?? {};
  // The click itself is known once the computer reports it; until then, when the server heard of the request.
  const first = steps["allowed"] ?? steps["enrolled"];
  const t0 = first ? new Date(first).getTime() : null;
  const accepted = steps["accepted"] ? new Date(steps["accepted"]).getTime() : null;
  return (
    <Dialog open onClose={onClose} title={`Session on ${session.deviceName || "an unknown computer"}`} size="lg">
      <div className="space-y-4 text-sm">
        <p>
          {session.endedAt ? `Ended ${formatDateTime(session.endedAt)}. ` : ""}
          Cleanup: {CLEANUP_TEXT[session.cleanup]}.
        </p>
        {!session.endedAt && <p className="text-muted">{UAC_NOTE}</p>}
        <table className="w-full text-sm">
          <caption className="mb-1 text-left font-medium">How the session started</caption>
          <thead>
            <tr className="text-left text-xs text-muted">
              <th className="py-1 pr-3">Step</th>
              <th className="py-1 pr-3">Time</th>
              <th className="py-1 pr-3">After Allow</th>
              <th className="py-1">After accept</th>
            </tr>
          </thead>
          <tbody>
            {START_STEPS.map((s) => {
              const at = steps[s.key] ? new Date(steps[s.key] as string).getTime() : null;
              return (
                <tr key={s.key} className="border-t border-border">
                  <td className="py-1 pr-3">{s.label}</td>
                  <td className="py-1 pr-3 font-mono">{at === null ? "—" : new Date(at).toLocaleTimeString(undefined, { hour12: false, fractionalSecondDigits: 1 } as Intl.DateTimeFormatOptions)}</td>
                  <td className="py-1 pr-3 font-mono">{at !== null && t0 !== null ? seconds(at - t0) : "—"}</td>
                  <td className="py-1 font-mono">{at !== null && accepted !== null && s.key !== "enrolled" && s.key !== "allowed" ? seconds(at - accepted) : "—"}</td>
                </tr>
              );
            })}
            {session.engine !== "direct" && (
              <tr className="border-t border-border text-muted">
                <td className="py-1 pr-3">First picture of the desktop</td>
                <td className="py-1 pr-3" colSpan={3}>
                  The server cannot see it.
                </td>
              </tr>
            )}
          </tbody>
        </table>
        <div className="flex justify-end">
          <Button onClick={onClose}>Close</Button>
        </div>
      </div>
    </Dialog>
  );
}
