import { useState } from "react";
import { Monitor } from "lucide-react";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Badge, Button, InlineError, Spinner, TextField } from "../../../../../components/ui";
import { ACCESS_REFUSALS } from "./refusals";
import type { VmDialogProps } from "../vmRegistry";
import { AccountChooser, accountName, accountReady, EMPTY_ACCOUNT, type AccountValue } from "./AccountChooser";
import { useAuth } from "../../../../../auth/AuthContext";
import { useApi } from "../../../../../api/hooks";
import type { RdpCredentialList } from "../../../../../api/types";
import { rdpCredentialsPath } from "../../../RdpCredentials";
import { useHostGuests } from "../links/links";
import { credentialForOpen } from "./saveAccount";
import { GUEST_RDP_DEFAULT_PORT } from "./contract.gen";
import { useConsoleInfo } from "./useConsoleInfo";
import { NATIVE_ASKS, NATIVE_LABEL, useNativeDownload } from "../../../remoteApp/nativeApp";
import { NativeResultPanel } from "../../../remoteApp/NativePanels";
import { OpeningNotice, WindowBlocked } from "./SessionNotices";
import { displaySize, openFailure, sessionsPath, useOpenSession } from "./useOpenSession";

export const GUEST_IS_A_DEVICE_NOTE = "If this virtual machine is already an EasyRMM device, use its own Remote desktop instead. This is for virtual machines that have no EasyRMM agent.";

/** The one sentence for why no address is offered: the host has no path to the VM's switch, or has not seen the VM on it. */
export function noAddressText(path: string | undefined): string {
  return path === "no_host_path" ? ACCESS_REFUSALS.no_host_path! : ACCESS_REFUSALS.address_unknown!;
}

/**
 * Remote desktop to a VM through its host (ADR-0104, feature 2): for a guest that is not an EasyRMM device and has an address
 * the host can reach. Only addresses the host itself has seen on the VM's own switch, with the VM's own MAC, are offered; the
 * VM's own report of its addresses only marks which are suggested. The host proves the address again when it connects.
 */
export function GuestRdpDialog({ device, vm, onClose }: VmDialogProps) {
  const { can } = useAuth();
  const info = useConsoleInfo(device, vm.id);
  // The credentials of a guest belong to the computer the VM is linked to; a VM that is not one has none to pick or save.
  const guests = useHostGuests(device.id);
  const guestId = guests.data?.items.find((g) => g.vmId === vm.id && g.linkState === "linked")?.guest?.id ?? null;
  const creds = useApi<RdpCredentialList>(guestId ? rdpCredentialsPath(guestId) : null);
  const saved = creds.data?.credentials ?? [];
  const data = info.data?.data ?? null;
  const addresses = data?.guestAddresses ?? [];
  const suggested = new Set(data?.guestSuggested ?? []);
  const [picked, setPicked] = useState<string | null>(null);
  const address = picked ?? addresses.find((a) => suggested.has(a)) ?? addresses[0] ?? "";
  const [port, setPort] = useState(String(GUEST_RDP_DEFAULT_PORT));
  const [confirm, setConfirm] = useState("");
  const [account, setAccount] = useState<AccountValue>(EMPTY_ACCOUNT);
  const [pickedOnce, setPickedOnce] = useState(false);
  // A saved credential is the default choice, as in a device's remote desktop.
  if (!pickedOnce && saved.length > 0) {
    setPickedOnce(true);
    setAccount((a) => ({ ...a, picked: saved[0]!.id }));
  }
  const portNumber = Number(port);
  const portOk = Number.isInteger(portNumber) && portNumber >= 1 && portNumber <= 65535;
  const custom = portOk && portNumber !== GUEST_RDP_DEFAULT_PORT;
  const confirmWord = `port:${portNumber}`;
  const name = accountName(account, saved);
  const session = useOpenSession({ device, vm, kind: "guest_rdp", account: name }, onClose);
  const [saving, setSaving] = useState(false);
  const [saveError, setSaveError] = useState<string | null>(null);
  const busy = session.phase.name === "opening" || saving;
  const targetOk = address !== "" && portOk && (!custom || confirm === confirmWord);
  const ready = targetOk && accountReady(account);
  const native = useNativeDownload(sessionsPath(device.id, vm.id));
  const nativeBusy = native.phase.name === "busy";
  // The app asks for the guest's sign-in itself, so no account is typed or sent here.
  const openInApp = () => {
    if (!targetOk) return;
    void native.start({ front: "native", kind: "guest_rdp", address, port: portNumber, ...(custom ? { confirm: confirmWord } : {}) });
  };

  const submit = async () => {
    if (!ready) return;
    setSaveError(null);
    let credential;
    setSaving(true);
    try {
      credential = await credentialForOpen(account, guestId, false);
    } catch (e) {
      setSaveError(openFailure(e));
      return;
    } finally {
      setSaving(false);
    }
    const body = {
      kind: "guest_rdp" as const,
      address,
      port: portNumber,
      ...(custom ? { confirm: confirmWord } : {}),
      credential,
      size: displaySize(),
      dpi: 96,
    };
    setAccount((a) => ({ ...a, password: "" }));
    void session.open(body);
  };
  const close = () => {
    session.abandon();
    onClose();
  };
  const phase = session.phase;
  return (
    <Dialog
      open
      onClose={close}
      title={`Remote desktop to ${vm.name} through the host`}
      size="md"
      footer={
        phase.name === "blocked" ? undefined : (
          <>
            <Button variant="ghost" onClick={close}>
              Cancel
            </Button>
            <Button icon={<Monitor className="size-3.5" aria-hidden />} onClick={openInApp} disabled={!targetOk || nativeBusy || busy} loading={nativeBusy}>
              {NATIVE_LABEL}
            </Button>
            <Button variant="primary" onClick={submit} disabled={!ready || busy || nativeBusy} loading={busy}>
              Open
            </Button>
          </>
        )
      }
    >
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          submit();
        }}
      >
        <Alert tone="info">{GUEST_IS_A_DEVICE_NOTE}</Alert>
        {phase.name === "blocked" ? (
          <WindowBlocked result={phase.result} onOpen={() => session.proceed(phase.result)} />
        ) : (
          <>
            <fieldset className="flex flex-col gap-2">
              <legend className="text-sm font-medium text-fg">Address</legend>
              {info.data?.offline ? (
                <p className="text-sm text-muted">The host is offline, so it cannot say which addresses this virtual machine has.</p>
              ) : info.error ? (
                <InlineError error={info.error} />
              ) : info.data?.failure ? (
                <p className="text-sm text-muted">{info.data.failure.message}</p>
              ) : !data ? (
                <Spinner label="Asking the host which addresses it can see…" />
              ) : addresses.length === 0 ? (
                <p className="text-sm text-muted" role="status">{noAddressText(data.guestPath)}</p>
              ) : (
                addresses.map((a) => (
                  <label key={a} className="flex cursor-pointer items-center gap-2 rounded-md border border-line p-2 text-sm has-[:checked]:border-accent/60 has-[:checked]:bg-accent-soft">
                    <input type="radio" name="guest-address" checked={address === a} onChange={() => setPicked(a)} />
                    <span className="font-mono">{a}</span>
                    {suggested.has(a) && <Badge tone="accent" title="The virtual machine reports this address too">Suggested</Badge>}
                  </label>
                ))
              )}
              <p className="text-xs text-muted">Only addresses the host itself can see on this virtual machine's network are offered.</p>
            </fieldset>
            <TextField label="Port" value={port} onChange={(e) => setPort(e.target.value)} inputMode="numeric" autoComplete="off" error={portOk ? undefined : "Use a port from 1 to 65535."} className="w-32" />
            {custom && (
              <TextField label={`Type ${confirmWord} to use this port`} value={confirm} onChange={(e) => setConfirm(e.target.value)} autoComplete="off" spellCheck={false} />
            )}
            <AccountChooser saved={saved} value={account} onChange={setAccount} typedLabel="Type an account of the virtual machine" disabled={busy} canSave={guestId !== null && can("device.rdp_credentials.save")} />
            {busy && <OpeningNotice />}
            {(saveError ?? session.error) && <Alert tone="danger">{saveError ?? session.error}</Alert>}
            <section aria-label="In the Remote Desktop app" className="flex flex-col gap-2 border-t border-line pt-3">
              <h3 className="text-sm font-medium text-fg">In the Remote Desktop app</h3>
              <p className="text-xs text-muted">{NATIVE_ASKS.guest}</p>
              {native.error && <Alert tone="danger">{native.error}</Alert>}
              {native.phase.name === "done" && <NativeResultPanel shown={native.phase.shown} again onAgain={native.clear} />}
            </section>
          </>
        )}
      </form>
    </Dialog>
  );
}
