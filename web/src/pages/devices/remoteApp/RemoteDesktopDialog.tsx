import { useState } from "react";
import { AppWindow, ExternalLink, Monitor } from "lucide-react";
import { Link } from "react-router";
import { useApi } from "../../../api/hooks";
import type { Device } from "../../../api/types";
import { useAuth } from "../../../auth/AuthContext";
import { Dialog } from "../../../components/Dialog";
import { Alert, Button, InlineError, Spinner } from "../../../components/ui";
import { CLOSE_REASONS } from "../modules/hyperv/access/contract.gen";
import { SESSIONS_POLL_MS } from "../modules/hyperv/access/SessionsList";
import { allowedKinds, unavailableReason } from "../remote";
import { openSessionWindow, sessionPath } from "../sessionWindow";
import { BROWSER_LABEL, NATIVE_ASKS, NATIVE_LABEL, nativeDeviceReason, useNativeDownload } from "./nativeApp";
import { NativeResultPanel, NativeSessionsList, nativeSessionsPath, type NativeSession } from "./NativePanels";

/** The device's answer for the Remote Desktop app: whether it can open now, and if not the contract's sentence. */
interface Availability {
  available: boolean;
  code?: string;
  text?: string;
}

const availabilityPath = (deviceId: string) => `/devices/${encodeURIComponent(deviceId)}/remote-desktop-app`;
const downloadPath = availabilityPath;

function endedText(reason: string | null): string {
  return CLOSE_REASONS.find((r) => r.reason === reason)?.text ?? "Ended.";
}

/** Why neither choice opens, or null when at least one does: the entry is disabled only then. */
export function remoteDesktopReason(d: Pick<Device, "agent" | "online" | "remoteAgent" | "remoteOnline" | "remote">): string | null {
  const browser = unavailableReason(d);
  if (browser === null) return null;
  return nativeDeviceReason(d) === null ? null : browser;
}

/** Whether a device offers the one Remote Desktop entry to the caller: a Windows device they may open a remote desktop on. */
export function offersRemoteDesktop(d: Pick<Device, "canDesktop" | "canTerminal" | "canFiles" | "platform">): boolean {
  return allowedKinds(d).includes("rdp");
}

/**
 * The one Remote Desktop entry's dialog (ADR-0107, D-G18): the browser session (ADR-0026) and the Remote Desktop app side by
 * side, each with its own reason when it cannot open. The VM dialogs offer the same two choices the same way.
 */
export function RemoteDesktopDialog({ device, onClose }: { device: Device; onClose: () => void }) {
  const { canAt } = useAuth();
  const browserReason = unavailableReason(device);
  const deviceReason = nativeDeviceReason(device);
  const availability = useApi<Availability>(deviceReason === null ? availabilityPath(device.id) : null);
  const sessions = useApi<{ items: NativeSession[] }>(nativeSessionsPath(device.id), undefined, {
    refetchInterval: (d) => (d?.items.some((s) => s.state !== "closed") ? SESSIONS_POLL_MS : 30_000),
  });
  const download = useNativeDownload(downloadPath(device.id), () => void sessions.refetch());
  const canManage = canAt("device.configure", { organizationId: device.organizationId, siteId: device.siteId });

  const nativeReason = deviceReason ?? (availability.data && !availability.data.available ? (availability.data.text ?? "The Remote Desktop app cannot open this computer now.") : null);
  const checking = deviceReason === null && availability.isPending;
  const busy = download.phase.name === "busy";
  const [popupBlocked, setPopupBlocked] = useState(false);

  const openBrowser = () => {
    if (!openSessionWindow(device.id, "rdp")) setPopupBlocked(true);
    else onClose();
  };

  return (
    <Dialog
      open
      onClose={onClose}
      title={`Remote Desktop on ${device.name}`}
      size="md"
      footer={
        <Button variant="ghost" onClick={onClose}>
          Close
        </Button>
      }
    >
      <div className="flex flex-col gap-4">
        <section aria-label="In the browser" className="flex flex-col gap-2">
          <h3 className="text-sm font-medium text-fg">In the browser</h3>
          <p className="text-xs text-muted">Opens in a window of this console. You can use a credential saved for this computer.</p>
          <div className="flex flex-wrap items-center gap-2">
            <Button variant="primary" type="button" icon={<ExternalLink className="size-3.5" aria-hidden />} disabled={browserReason !== null} onClick={openBrowser}>
              {BROWSER_LABEL}
            </Button>
            {browserReason === null && (
              <Link to={sessionPath(device.id, "rdp")} onClick={onClose} className="inline-flex items-center gap-1 text-xs font-medium text-accent hover:underline">
                <AppWindow className="size-3" aria-hidden />
                In this tab
              </Link>
            )}
          </div>
          {browserReason !== null && <p className="text-xs text-muted">{browserReason}</p>}
          {popupBlocked && <Alert tone="warn">Your browser blocked the new window. Allow pop-ups for this site, or open the session in this tab.</Alert>}
        </section>

        <section aria-label="In the Remote Desktop app" className="flex flex-col gap-2 border-t border-line pt-3">
          <h3 className="text-sm font-medium text-fg">In the Remote Desktop app</h3>
          <p className="text-xs text-muted">{NATIVE_ASKS.device}</p>
          {download.phase.name === "done" ? (
            <NativeResultPanel shown={download.phase.shown} again onAgain={download.clear} />
          ) : (
            <>
              <div className="flex flex-wrap items-center gap-2">
                <Button type="button" icon={<Monitor className="size-3.5" aria-hidden />} disabled={nativeReason !== null || checking || busy} loading={busy} onClick={() => void download.start({})}>
                  {NATIVE_LABEL}
                </Button>
                {checking && <Spinner label="Checking…" />}
              </div>
              {nativeReason !== null && <p className="text-xs text-muted">{nativeReason}</p>}
              {availability.error && <InlineError error={availability.error} />}
              {download.error && <Alert tone="danger">{download.error}</Alert>}
            </>
          )}
        </section>

        <NativeSessionsList deviceId={device.id} sessions={sessions.data?.items ?? []} canManage={canManage} endedText={endedText} onChanged={() => void sessions.refetch()} />
      </div>
    </Dialog>
  );
}

/** The device header's entry. It opens the dialog; the other session kinds keep their menus. */
export function RemoteDesktopButton({ device, primary }: { device: Device; primary: boolean }) {
  const [open, setOpen] = useState(false);
  const reason = remoteDesktopReason(device);
  return (
    <>
      <Button variant={primary ? "primary" : "secondary"} icon={<Monitor className="size-4" aria-hidden />} disabled={reason !== null} title={reason ?? undefined} onClick={() => setOpen(true)}>
        Remote Desktop
      </Button>
      {open && <RemoteDesktopDialog device={device} onClose={() => setOpen(false)} />}
    </>
  );
}
