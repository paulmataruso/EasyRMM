import { AppWindow, ExternalLink, SquarePlus } from "lucide-react";
import type { RemoteKind } from "../../api/types";
import type { MenuItem } from "../../components/Menu";
import { useToast } from "../../components/Toast";
import { openSessionTab, openSessionWindow, sessionPath } from "./sessionWindow";

/**
 * The ways to open a remote session, the same behind every remote button of a device: its main click (a new window)
 * and the menu beside it.
 */
export function useSessionOpeners(deviceId: string, kind: RemoteKind): { openWindow: () => void; items: MenuItem[] } {
  const toast = useToast();
  const openWindow = () => {
    if (!openSessionWindow(deviceId, kind)) {
      toast.error("Your browser blocked the new window. Allow pop-ups for this site, or open the session in this tab.");
    }
  };
  const openTab = () => {
    if (!openSessionTab(deviceId, kind)) {
      toast.error("Your browser blocked the new tab. Allow pop-ups for this site, or open the session in this tab.");
    }
  };
  return {
    openWindow,
    items: [
      { id: "window", label: "Open in a new window", icon: <ExternalLink className="size-4" aria-hidden />, onSelect: openWindow },
      { id: "newtab", label: "Open in a new tab", icon: <SquarePlus className="size-4" aria-hidden />, onSelect: openTab },
      { id: "tab", label: "Open in this tab", icon: <AppWindow className="size-4" aria-hidden />, to: sessionPath(deviceId, kind) },
    ],
  };
}
