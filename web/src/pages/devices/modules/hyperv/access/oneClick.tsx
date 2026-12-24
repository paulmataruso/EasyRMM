import { useEffect, useRef, useState } from "react";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Button, Spinner } from "../../../../../components/ui";
import { NATIVE_ASKS, useNativeDownload } from "../../../remoteApp/nativeApp";
import { NativeResultPanel } from "../../../remoteApp/NativePanels";
import { openPathWindow } from "../../../sessionWindow";
import type { VmDialogProps } from "../vmRegistry";
import { GUEST_RDP_DEFAULT_PORT, type SessionKind } from "./contract.gen";
import { isTempFallback } from "./tempAccount";
import { noAddressText } from "./useLaunch";
import { useConsoleInfo } from "./useConsoleInfo";
import { sessionsPath } from "./useOpenSession";
import { launchPath } from "./viewerLink";

/**
 * A one-click session (ADR-0104, one-click): choosing Console or Remote desktop in a VM's menu opens the session's window at
 * once. There is no dialog: the window opens the session itself, the server chooses the account, and the window asks for a user
 * name and a password only when none applies. Only when the browser blocks the window does a small dialog ask for one more click.
 */
export function OpenInWindow({ kind, device, vm, onClose }: VmDialogProps & { kind: SessionKind }) {
  const [blocked, setBlocked] = useState(false);
  const opened = useRef(false);
  const path = launchPath({ kind, deviceId: device.id, vmId: vm.id, vmName: vm.name, hostName: device.name });
  const key = `hv-${device.id}-${vm.id}-${kind}`;
  useEffect(() => {
    // The effect runs inside the click that chose the menu item, so the browser lets the window open.
    if (opened.current) return;
    opened.current = true;
    if (openPathWindow(key, path)) onClose();
    else setBlocked(true);
  }, [key, path, onClose]);
  if (!blocked) return null;
  return (
    <Dialog
      open
      onClose={onClose}
      title={`Open ${vm.name}`}
      size="sm"
      footer={
        <>
          <Button variant="ghost" onClick={onClose}>
            Cancel
          </Button>
          <Button
            variant="primary"
            onClick={() => {
              if (openPathWindow(key, path)) onClose();
            }}
          >
            Open the window
          </Button>
        </>
      }
    >
      <Alert tone="warn" title="Your browser blocked the window">
        Allow pop-ups for this site, or open the window with the button.
      </Alert>
    </Dialog>
  );
}

export const ConsoleAction = (p: VmDialogProps) => <OpenInWindow {...p} kind="console" />;
export const GuestRdpAction = (p: VmDialogProps) => <OpenInWindow {...p} kind="guest_rdp" />;

/**
 * The same session in the operator's own Remote Desktop app (ADR-0107), from the VM menu's second item: the server answers a
 * `.rdp` file that connects through the gateway and the host's agent. A console uses a temporary account, and when the host
 * cannot make one the app asks for an account of the host. Nothing is asked here.
 */
export function OpenInApp({ kind, device, vm, onClose }: VmDialogProps & { kind: SessionKind }) {
  const native = useNativeDownload(sessionsPath(device.id, vm.id));
  const info = useConsoleInfo(device, vm.id);
  const [asks, setAsks] = useState<string>(kind === "console" ? NATIVE_ASKS.console : NATIVE_ASKS.guest);
  const [failure, setFailure] = useState<string | null>(null);
  const started = useRef(false);
  const data = info.data?.data ?? null;
  const address = data?.guestSuggested?.[0] ?? data?.guestAddresses?.[0] ?? "";
  const ready = kind === "console" || data !== null || info.data?.offline === true || info.data?.failure != null || info.data?.lost != null;
  useEffect(() => {
    if (started.current || !ready) return;
    started.current = true;
    if (kind === "console") {
      void native.start({ front: "native", kind, credential: { temporary: true } }, (code) => {
        if (!isTempFallback(code)) return false;
        // The host cannot make a temporary account: the app asks for an account of the host.
        setAsks(NATIVE_ASKS.hostAccount);
        void native.start({ front: "native", kind });
        return true;
      });
    } else if (address) {
      void native.start({ front: "native", kind, address, port: GUEST_RDP_DEFAULT_PORT });
    } else {
      setFailure(info.data?.offline ? "The host is offline, so it cannot say which addresses this virtual machine has." : noAddressText(data?.guestPath));
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ready]);
  const busy = native.phase.name === "busy" || (!ready && failure === null);
  return (
    <Dialog
      open
      onClose={onClose}
      title={`${kind === "console" ? "Hyper-V VM Console (.RDP File)" : "Hyper-V Guest RDP (.RDP File)"} of ${vm.name}`}
      size="md"
      footer={
        <Button variant="ghost" onClick={onClose}>
          Close
        </Button>
      }
    >
      <div className="flex flex-col gap-3">
        <p className="text-xs text-muted">{asks}</p>
        {busy && <Spinner label="Making the file…" />}
        {(native.error ?? failure) && <Alert tone="danger">{native.error ?? failure}</Alert>}
        {native.phase.name === "done" && <NativeResultPanel shown={native.phase.shown} />}
      </div>
    </Dialog>
  );
}

export const ConsoleAppAction = (p: VmDialogProps) => <OpenInApp {...p} kind="console" />;
export const GuestRdpAppAction = (p: VmDialogProps) => <OpenInApp {...p} kind="guest_rdp" />;
