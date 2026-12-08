import { useState } from "react";
import { Monitor } from "lucide-react";
import { useApi } from "../../../../../api/hooks";
import type { RdpCredentialList } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Button, InlineError, Spinner } from "../../../../../components/ui";
import { useAuth } from "../../../../../auth/AuthContext";
import { rdpCredentialsPath } from "../../../RdpCredentials";
import { refusalText } from "../refusals";
import type { VmDialogProps } from "../vmRegistry";
import { AccountChooser, accountName, accountReady, EMPTY_ACCOUNT, type AccountValue } from "./AccountChooser";
import { credentialForOpen } from "./saveAccount";
import { useConsoleInfo } from "./useConsoleInfo";
import { NATIVE_ASKS, NATIVE_LABEL, useNativeDownload } from "../../../remoteApp/nativeApp";
import { NativeResultPanel } from "../../../remoteApp/NativePanels";
import { OpeningNotice, TakeOverWarning, WindowBlocked } from "./SessionNotices";
import { clearNoTemp, isTempFallback, readNoTemp, TEMP_NOTE, writeNoTemp } from "./tempAccount";
import { displaySize, openFailure, sessionsPath, useOpenSession } from "./useOpenSession";

/** The account the console signs in with is of the Hyper-V host, not of the VM. The words are the plan's. */
export const HOST_ACCOUNT_NOTE = "This is an account of the Hyper-V host in the Hyper-V Administrators group, not an account inside the VM.";

export const USE_ANOTHER_ACCOUNT = "Use another account";
export const USE_TEMPORARY_ACCOUNT = "Use a temporary account";

/**
 * The VM's console, like Hyper-V Manager's (ADR-0104): one click opens the screen in a window of its own, at the sign-in
 * screen or the desktop, with no account to type. The host's agent makes an account for the session and removes it after.
 * When it cannot, or the person prefers, the dialog asks for an account of the host's Hyper-V Administrators group as before.
 * Or open it in the operator's own Remote Desktop app (ADR-0107): a `.rdp` file that connects through the EasyRMM server and the
 * host's agent, so it works off-net. The same two choices sit side by side as on a device.
 */
export function ConsoleDialog({ device, vm, onClose }: VmDialogProps) {
  const { can } = useAuth();
  const creds = useApi<RdpCredentialList>(rdpCredentialsPath(device.id));
  const info = useConsoleInfo(device, vm.id);
  const [account, setAccount] = useState<AccountValue>(EMPTY_ACCOUNT);
  const saved = (creds.data?.credentials ?? []).filter((c) => c.allowedForVmConsole);
  const [pickedOnce, setPickedOnce] = useState(false);
  // A saved credential marked for consoles is the default choice, as in a device's remote desktop.
  if (!pickedOnce && saved.length > 0) {
    setPickedOnce(true);
    setAccount((a) => ({ ...a, picked: saved[0]!.id }));
  }
  // The one-click choice is the default. The form shows when the person asks for it, or the host cannot make a temporary account:
  // the host's own facts say so (a domain controller, no grant cmdlet), or an earlier try did (kept in this browser), or this try.
  const [asked, setAsked] = useState(false);
  const [refused, setRefused] = useState<string | null>(() => readNoTemp(device.id));
  const hostCode = info.data?.data?.tempAccountOk === false ? (info.data.data.tempAccountCode ?? "account_refused") : null;
  const whyCode = refused ?? hostCode;
  const typed = asked || whyCode !== null;
  const typedName = accountName(account, saved);
  const name = typed ? typedName : "";
  const session = useOpenSession({ device, vm, kind: "console", account: typed ? typedName : "a temporary account" }, onClose);
  const [saving, setSaving] = useState(false);
  const busy = session.phase.name === "opening" || saving;
  const native = useNativeDownload(sessionsPath(device.id, vm.id));
  const nativeBusy = native.phase.name === "busy";

  const ready = !typed || accountReady(account);
  const [saveError, setSaveError] = useState<string | null>(null);
  const submit = async () => {
    if (!ready) return;
    if (!typed) {
      // One click: nothing is typed or sent but the request for a temporary account. If the host cannot make one, the form shows.
      void session.open({ kind: "console", credential: { temporary: true }, size: displaySize(), dpi: 96 }, (code) => {
        if (!isTempFallback(code)) return false;
        setRefused(code);
        if (code !== "agent_too_old") writeNoTemp(device.id, code);
        return true;
      });
      return;
    }
    setSaveError(null);
    let credential;
    setSaving(true);
    try {
      credential = await credentialForOpen(account, device.id, true);
    } catch (e) {
      setSaveError(openFailure(e));
      return;
    } finally {
      setSaving(false);
    }
    const body = { kind: "console" as const, credential, size: displaySize(), dpi: 96 };
    // The form clears when it is sent: the page never keeps a password.
    setAccount((a) => ({ ...a, password: "" }));
    void session.open(body);
  };

  const tryTemporaryAgain = () => {
    clearNoTemp(device.id);
    setRefused(null);
    setAsked(false);
  };

  // The app signs in with the temporary account unless the person asked for a host account or the host cannot make one.
  const openInApp = () => {
    const body = { front: "native", kind: "console" } as Record<string, unknown>;
    if (typed) {
      void native.start(body);
      return;
    }
    void native.start({ ...body, credential: { temporary: true } }, (code) => {
      if (!isTempFallback(code)) return false;
      setRefused(code);
      return true;
    });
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
      title={`Console of ${vm.name}`}
      size="md"
      footer={
        phase.name === "confirm" || phase.name === "blocked" ? undefined : (
          <>
            <Button variant="ghost" onClick={close}>
              Cancel
            </Button>
            <Button icon={<Monitor className="size-3.5" aria-hidden />} onClick={openInApp} disabled={nativeBusy || busy} loading={nativeBusy}>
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
        {typed ? <Alert tone="info">{HOST_ACCOUNT_NOTE}</Alert> : <p className="text-sm text-fg">{TEMP_NOTE}</p>}
        {typed && whyCode !== null && <Alert tone="warn">{refusalText({ code: whyCode, message: "" })}</Alert>}
        {phase.name === "confirm" ? (
          <TakeOverWarning result={phase.result} onOpen={() => session.proceed(phase.result)} onCancel={() => session.decline()} onExpired={() => session.decline("That took too long, so the console was not opened. Open it again.")} />
        ) : phase.name === "blocked" ? (
          <WindowBlocked result={phase.result} onOpen={() => session.proceed(phase.result)} />
        ) : (
          <>
            {!typed ? (
              <div>
                <Button variant="ghost" size="sm" type="button" onClick={() => setAsked(true)} disabled={busy}>
                  {USE_ANOTHER_ACCOUNT}
                </Button>
              </div>
            ) : (
              <>
                {creds.isPending ? (
                  <Spinner label="Looking for saved accounts…" />
                ) : creds.error ? (
                  <InlineError error={creds.error} />
                ) : (
                  <AccountChooser saved={saved} value={account} onChange={setAccount} typedLabel="Type an account of the host" disabled={busy} canSave={can("device.rdp_credentials.save")} />
                )}
                {(whyCode === null ? asked : refused !== null && hostCode === null) && (
                  <div>
                    <Button variant="ghost" size="sm" type="button" onClick={tryTemporaryAgain} disabled={busy}>
                      {USE_TEMPORARY_ACCOUNT}
                    </Button>
                  </div>
                )}
              </>
            )}
            {busy && <OpeningNotice />}
            {(saveError ?? session.error) && <Alert tone="danger">{saveError ?? session.error}</Alert>}
            <section aria-label="In the Remote Desktop app" className="flex flex-col gap-2 border-t border-line pt-3">
              <h3 className="text-sm font-medium text-fg">In the Remote Desktop app</h3>
              <p className="text-xs text-muted">{typed ? NATIVE_ASKS.hostAccount : NATIVE_ASKS.console}</p>
              {native.error && <Alert tone="danger">{native.error}</Alert>}
              {native.phase.name === "done" && <NativeResultPanel shown={native.phase.shown} again onAgain={native.clear} />}
            </section>
          </>
        )}
      </form>
    </Dialog>
  );
}
