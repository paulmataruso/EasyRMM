import { useEffect, useRef, useState } from "react";
import { AppWindow, Monitor } from "lucide-react";
import { useApi } from "../../../api/hooks";
import type { Device } from "../../../api/types";
import { useAuth } from "../../../auth/AuthContext";
import { Dialog } from "../../../components/Dialog";
import { MenuButton } from "../../../components/Menu";
import { useToast } from "../../../components/Toast";
import { Alert, Button, InlineError, Spinner } from "../../../components/ui";
import { CLOSE_REASONS } from "../modules/hyperv/access/contract.gen";
import { SESSIONS_POLL_MS } from "../modules/hyperv/access/SessionsList";
import { allowedKinds, unavailableReason } from "../remote";
import { openSessionWindow, sessionPath } from "../sessionWindow";
import { NATIVE_ASKS, NATIVE_LABEL, nativeDeviceReason, useNativeDownload } from "./nativeApp";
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

/** Why neither way opens, or null when at least one does: the entry is disabled only then. */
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
 * The Remote Desktop app's dialog (ADR-0107): it makes the `.rdp` file of a Windows device at once and shows what to check, with
 * the device's gateway sessions beside it. It opens from the Remote Desktop entry's menu and asks nothing: the app asks for the
 * Windows sign-in itself.
 */
export function RemoteDesktopAppDialog({ device, onClose }: { device: Device; onClose: () => void }) {
  const { canAt } = useAuth();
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
  const started = useRef(false);
  const { start } = download;
  useEffect(() => {
    if (started.current || checking || nativeReason !== null) return;
    started.current = true;
    void start({});
  }, [checking, nativeReason, start]);

  return (
    <Dialog
      open
      onClose={onClose}
      title={`Remote Desktop app: ${device.name}`}
      size="md"
      footer={
        <Button variant="ghost" onClick={onClose}>
          Close
        </Button>
      }
    >
      <div className="flex flex-col gap-4">
        <section aria-label="In the Remote Desktop app" className="flex flex-col gap-2">
          <p className="text-xs text-muted">{NATIVE_ASKS.device}</p>
          {download.phase.name === "done" ? (
            <NativeResultPanel shown={download.phase.shown} again onAgain={download.clear} />
          ) : (
            <>
              {(checking || busy) && <Spinner label={checking ? "Checking…" : "Making the file…"} />}
              {nativeReason !== null && <Alert tone="warn">{nativeReason}</Alert>}
              {availability.error && <InlineError error={availability.error} />}
              {download.error && <Alert tone="danger">{download.error}</Alert>}
              {download.error && (
                <div>
                  <Button type="button" icon={<Monitor className="size-3.5" aria-hidden />} loading={busy} onClick={() => void download.start({})}>
                    {NATIVE_LABEL}
                  </Button>
                </div>
              )}
            </>
          )}
        </section>

        <NativeSessionsList deviceId={device.id} sessions={sessions.data?.items ?? []} canManage={canManage} endedText={endedText} onChanged={() => void sessions.refetch()} />
      </div>
    </Dialog>
  );
}

/**
 * The device's one Remote Desktop entry: one click opens the session in a window of its own. The arrow beside it holds the other
 * ways: Open in this tab and, for a computer whose agent can relay it, Open in Remote Desktop app (the `.rdp` file through
 * the gateway). Remote Desktop is for Windows computers only, so no other device has the entry.
 */
export function RemoteDesktopButton({ device, primary }: { device: Device; primary: boolean }) {
  const toast = useToast();
  const [app, setApp] = useState(false);
  const reason = remoteDesktopReason(device);
  const browserReason = unavailableReason(device);
  const appReason = nativeDeviceReason(device);
  const items = [
    ...(browserReason === null ? [{ id: "tab", label: "Open in this tab", icon: <AppWindow className="size-4" aria-hidden />, to: sessionPath(device.id, "rdp") }] : []),
    ...(appReason === null ? [{ id: "app", label: NATIVE_LABEL, icon: <Monitor className="size-4" aria-hidden />, onSelect: () => setApp(true) }] : []),
  ];
  return (
    <>
      <MenuButton
        variant={primary ? "primary" : "secondary"}
        icon={<Monitor className="size-4" aria-hidden />}
        label="Open Remote Desktop"
        mainDisabled={browserReason !== null}
        mainTitle={reason ?? browserReason ?? undefined}
        onMain={() => {
          if (!openSessionWindow(device.id, "rdp")) toast.error("Your browser blocked the new window. Allow pop-ups for this site, or open the session in this tab.");
        }}
        items={items}
      >
        Remote Desktop
      </MenuButton>
      {app && <RemoteDesktopAppDialog device={device} onClose={() => setApp(false)} />}
    </>
  );
}
