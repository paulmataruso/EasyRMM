import { useEffect, useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { pathKey } from "../../api/hooks";

/**
 * Opens the console's push channel for one organization's Quick Assist sessions (ADR-0059, ADR-0080). Any message means
 * a session changed, so the lists are asked again at once. It reconnects with a growing wait, and says whether it is
 * connected: the lists ask on a timer only while it is not (and rarely while it is, as a safety net).
 */
export function useSessionStream(org: string): boolean {
  const client = useQueryClient();
  const [connected, setConnected] = useState(false);
  useEffect(() => {
    if (!org || typeof WebSocket === "undefined") return;
    let ws: WebSocket | null = null;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let wait = 1000;
    let closed = false;
    const refresh = () => {
      void client.invalidateQueries({ queryKey: pathKey("/organizations") });
      void client.invalidateQueries({ queryKey: pathKey("/quickassist") });
    };
    const open = () => {
      try {
        const scheme = window.location.protocol === "https:" ? "wss:" : "ws:";
        ws = new WebSocket(`${scheme}//${window.location.host}/api/v1/organizations/${org}/quickassist/stream`);
      } catch {
        timer = setTimeout(open, (wait = Math.min(wait * 2, 30_000)));
        return;
      }
      ws.onopen = () => {
        wait = 1000;
        setConnected(true);
        refresh(); // anything that changed while it was down
      };
      ws.onmessage = refresh;
      ws.onclose = () => {
        setConnected(false);
        if (!closed) timer = setTimeout(open, wait);
        wait = Math.min(wait * 2, 30_000);
      };
    };
    open();
    return () => {
      closed = true;
      clearTimeout(timer);
      setConnected(false);
      ws?.close();
    };
  }, [org, client]);
  return connected;
}
