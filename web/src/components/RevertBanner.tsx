import { useEffect, useState } from "react";
import { useDeviceChange, type DeviceChange } from "../api/changes";
import { Alert, Button, InlineError } from "./ui";

const MODULES: Record<string, string> = {
  firewall_policy: "the firewall policy",
  firewall_policy_undo: "the firewall policy (taken away)",
  firewall_rule: "a firewall rule",
  linux_firewall_rule: "a firewall rule",
  linux_firewall_prune: "the firewall rules (extra rules removed)",
  windows_firewall_rule: "a firewall rule",
  linux_ssh: "SSH",
  hyperv_switch: "a Hyper-V virtual switch",
};

/** How long a closed change's outcome stays on the page. */
const OUTCOME_SHOWN_MS = 15 * 60 * 1000;

/** mm:ss, never negative. */
export function countdown(ms: number): string {
  const s = Math.max(0, Math.ceil(ms / 1000));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
}

function useNow(active: boolean): number {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (!active) return;
    const t = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(t);
  }, [active]);
  return now;
}

/**
 * The open change of a computer, shown wherever a change can be made (firewall wizard, prune, rule edits, SSH settings
 * and host keys, a Hyper-V switch). A change is armed on the computer first and goes back by itself at its deadline
 * unless it is kept; the person tests their sign-in from where they usually connect, then keeps it or puts it back.
 * Once it has ended the banner says how, for a while.
 */
export function RevertBanner({ deviceId }: { deviceId: string }) {
  const { open, latest, keep, revert, isPending } = useDeviceChange(deviceId);
  const [dismissed, setDismissed] = useState<string | null>(null);
  const now = useNow(open !== null);

  if (open) return <OpenChange change={open} now={now} busy={keep.isPending || revert.isPending} onKeep={() => keep.mutate(open.id)} onRevert={() => revert.mutate(open.id)} error={keep.error ?? revert.error} />;
  if (isPending || !latest || latest.id === dismissed || !recent(latest)) return null;
  return <Outcome change={latest} onClose={() => setDismissed(latest.id)} />;
}

function recent(c: DeviceChange): boolean {
  const ended = c.closedAt ? Date.parse(c.closedAt) : 0;
  return ended > 0 && Date.now() - ended < OUTCOME_SHOWN_MS;
}

function OpenChange({ change, now, busy, onKeep, onRevert, error }: { change: DeviceChange; now: number; busy: boolean; onKeep: () => void; onRevert: () => void; error: unknown }) {
  const what = MODULES[change.module] ?? change.module;
  const left = change.deadline ? Date.parse(change.deadline) - now : null;
  const reverting = change.status === "reverting";
  const auto = change.kind === "roundtrip";
  const sent = change.keepJobId !== null;
  // A Hyper-V switch change whose time is up: the computer has put the switch back, or is about to, and has not told the server yet. The
  // server never counts such a change as kept, whatever it last heard.
  const unconfirmed = change.module === "hyperv_switch" && !reverting && left !== null && left <= 0;
  if (unconfirmed) {
    return (
      <Alert tone="warn" title={`The change to ${what} has reverted, unconfirmed`} className="my-3">
        <p data-testid="revert-unconfirmed">
          The time to keep it is up, so the computer puts the switch back by itself, or already has. It has not told EasyRMM yet, so this change is not counted as kept. Read the switch list
          again in a minute; the banner shows what the computer reports.
        </p>
      </Alert>
    );
  }
  return (
    <Alert tone="warn" title={reverting ? `Putting back the change to ${what}…` : `A change to ${what} is waiting to be kept`} className="my-3">
      <div data-testid="revert-banner" className="space-y-2">
        {reverting ? (
          <p>The computer is putting the change back. Nothing else can be changed on it until it is done.</p>
        ) : (
          <>
            {left !== null && left > 0 ? (
              <p>
                It goes back by itself in <strong className="tabular-nums" data-testid="revert-countdown">{countdown(left)}</strong> unless it is kept. The computer puts it back within a minute after that.
              </p>
            ) : (
              <p>The time is up. The computer puts the change back within a minute after the deadline. Waiting for it to say so.</p>
            )}
            {auto ? (
              <p>EasyRMM keeps it once the computer answers. If the computer cannot answer, the change goes back by itself.</p>
            ) : (
              <p>{change.module === "hyperv_switch" ? "Check that this computer still answers (its virtual machines reach the network, and you can still open it), then keep the change." : "Test your sign-in from where you usually connect, then keep the change."}</p>
            )}
            {sent && <p data-testid="keep-pending">Keep not delivered yet. The computer has not taken it. If it does not by the deadline, the change goes back.</p>}
          </>
        )}
        <InlineError error={error} />
        {!reverting && (
          <div className="flex flex-wrap gap-2">
            {!auto && (
              <Button variant="primary" size="sm" onClick={onKeep} loading={busy} disabled={left !== null && left <= 0}>
                Keep the change
              </Button>
            )}
            <Button size="sm" onClick={onRevert} loading={busy}>
              Revert now
            </Button>
          </div>
        )}
      </div>
    </Alert>
  );
}

function Outcome({ change, onClose }: { change: DeviceChange; onClose: () => void }) {
  const what = MODULES[change.module] ?? change.module;
  let tone: "ok" | "info" | "danger" = "info";
  let text = "";
  switch (change.status) {
    case "kept":
      tone = "ok";
      text = `The change to ${what} was kept.`;
      break;
    case "reverted":
      text = change.alreadyReverted
        ? `The computer had put the change to ${what} back before your keep arrived. It is not in place.`
        : `The change to ${what} was put back.`;
      break;
    case "revert_failed":
      tone = "danger";
      text = `Putting the change to ${what} back did not finish. Check the computer before changing anything else on it.`;
      break;
    case "refused":
      text = `The computer refused the change to ${what}. Nothing was changed.`;
      break;
    case "unknown":
      tone = "danger";
      text =
        change.module === "hyperv_switch"
          ? `The change to ${what} has reverted, unconfirmed: the computer did not answer in time. It puts the switch back by itself. Check the switch list.`
          : `The computer has no record of the change to ${what}. Check how it is set up.`;
      break;
    default:
      return null;
  }
  return (
    <Alert tone={tone} className="my-3">
      <div className="flex flex-wrap items-center justify-between gap-2" data-testid="revert-outcome">
        <span>{text}</span>
        <Button variant="ghost" size="sm" onClick={onClose}>
          Dismiss
        </Button>
      </div>
    </Alert>
  );
}
