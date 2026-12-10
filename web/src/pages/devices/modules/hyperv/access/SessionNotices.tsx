import { useEffect } from "react";
import { Alert, Button } from "../../../../../components/ui";
import { DECISION_SECONDS, useCountdown } from "./useOpenSession";
import type { OpenSessionResult } from "./viewerLink";

/**
 * Another person already has this console open, and a second console takes over the first. The person decides before the
 * window opens. The session waits for them for as long as its one-time ticket lives; when that runs out it ends by itself.
 */
export function TakeOverWarning({ result, onOpen, onCancel, onExpired }: {
  result: OpenSessionResult;
  onOpen: () => void;
  onCancel: () => void;
  onExpired: () => void;
}) {
  const left = useCountdown(DECISION_SECONDS);
  useEffect(() => {
    if (left === 0) onExpired();
  }, [left, onExpired]);
  return (
    <div className="flex flex-col gap-3">
      <Alert tone="warn" title="Someone already has this console open">
        Someone already has this console open. Opening it will disconnect them.
        {result.takesOver.length > 0 && <span className="mt-1 block text-xs">Open now: {result.takesOver.join(", ")}</span>}
      </Alert>
      <p className="text-xs text-muted">Choose within {left} seconds, or the session ends and nothing is opened.</p>
      <div className="flex justify-end gap-2">
        <Button variant="ghost" onClick={onCancel}>
          Cancel
        </Button>
        <Button variant="primary" onClick={onOpen}>
          Open and disconnect them
        </Button>
      </div>
    </div>
  );
}
