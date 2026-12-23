// Connect from a help request (ADR-0121): ask the person, and open the device's own remote desktop when they allow.
// The browser only lets a window open on a click, so the window is made then and waits for the answer.
import { useEffect, useRef, useState } from "react";
import { api } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import { Alert, Button, InlineError, Spinner } from "../../components/ui";
import { holdSessionWindow, openSessionWindow, type HeldWindow } from "../devices/sessionWindow";
import type { HelpRequestDetail } from "./types";

export function useConnect(r: HelpRequestDetail) {
  const path = `/help-requests/${encodeURIComponent(r.id)}/connect`;
  const held = useRef<HeldWindow | null>(null);
  // The question this card asked; an older one's answer opens nothing.
  const [mine, setMine] = useState<string | null>(null);
  const [blocked, setBlocked] = useState(false);
  const ask = useApiMutation(() => api.post<HelpRequestDetail>(path), {
    invalidate: ["/help-requests"],
    onSuccess: (detail) => setMine(detail.connect?.id ?? null),
  });
  const unasked = useApiMutation(() => api.post(`${path}/unasked`), { invalidate: ["/help-requests"] });
  const status = r.connect?.status;

  useEffect(() => {
    if (!mine || r.connect?.id !== mine || status === "waiting") return;
    if (status === "allow") {
      if (!(held.current?.open() ?? openSessionWindow(r.deviceId, "desktop"))) setBlocked(true);
    } else {
      held.current?.release();
    }
    held.current = null;
    setMine(null);
  }, [mine, r.connect?.id, r.deviceId, status]);
  // A card closed while waiting leaves no empty window behind.
  useEffect(() => () => held.current?.release(), []);

  const waiting = status === "waiting";
  const silent = status === "timeout" || status === "unavailable";
  const open = () => {
    if (!openSessionWindow(r.deviceId, "desktop")) setBlocked(true);
    else setBlocked(false);
  };

  return {
    waiting,
    asking: ask.isPending,
    ask: () => {
      setBlocked(false);
      held.current?.release();
      held.current = holdSessionWindow(r.deviceId, "Waiting for the person to allow the connection…");
      ask.mutate(undefined, {
        onError: () => {
          held.current?.release();
          held.current = null;
        },
      });
    },
    panel: (
      <div aria-live="polite" className="flex flex-col gap-2 empty:hidden">
        <InlineError error={ask.error ?? unasked.error} />
        {waiting && (
          <p className="flex items-center gap-2 text-sm">
            <Spinner label="" /> Waiting for {r.user} to choose Allow or Not now.
          </p>
        )}
        {r.state !== "closed" && status === "refuse" && <Alert tone="info">{r.user} answered Not now.</Alert>}
        {r.state !== "closed" && silent && (
          <Alert tone="warn">
            {status === "unavailable" ? "The question could not be shown: nobody is at the computer, or it is locked." : "No answer came."}
            {r.canSeeScreen && (
              <div className="mt-2">
                <Button
                  onClick={() => {
                    open();
                    unasked.mutate(undefined);
                  }}
                  loading={unasked.isPending}
                >
                  Connect without asking
                </Button>
              </div>
            )}
          </Alert>
        )}
        {blocked && (
          <Alert tone="warn">
            The browser blocked the window.
            <div className="mt-2">
              <Button onClick={open}>Open remote desktop</Button>
            </div>
          </Alert>
        )}
      </div>
    ),
  };
}
