import { useState } from "react";
import { Download } from "lucide-react";
import { download, saveDownload } from "../../../../../api/client";
import { useApi } from "../../../../../api/hooks";
import type { RdpCredentialList } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Button, InlineError, SelectField, Spinner, TextField } from "../../../../../components/ui";
import { useAuth } from "../../../../../auth/AuthContext";
import { rdpCredentialsPath } from "../../../RdpCredentials";
import { refusalText } from "../refusals";
import type { VmDialogProps } from "../vmRegistry";
import { AccountChooser, accountName, accountReady, EMPTY_ACCOUNT, type AccountValue } from "./AccountChooser";
import { CONSOLE_PORT } from "./contract.gen";
import { hostAddressChoices, hostAddressLabel } from "./hostAddress";
import { credentialForOpen } from "./saveAccount";
import { ReachabilityPanel, useConsoleInfo } from "./ReachabilityPanel";
import { OpeningNotice, TakeOverWarning, WindowBlocked } from "./SessionNotices";
import { clearNoTemp, isTempFallback, readNoTemp, TEMP_NOTE, writeNoTemp } from "./tempAccount";
import { displaySize, openFailure, useOpenSession } from "./useOpenSession";

/** The account the console signs in with is of the Hyper-V host, not of the VM. The words are the plan's. */
export const HOST_ACCOUNT_NOTE = "This is an account of the Hyper-V host in the Hyper-V Administrators group, not an account inside the VM.";
export const RDP_FILE_NOTE = `Works only where your network allows port ${CONSOLE_PORT} to the host.`;

/** The path the server serves the `.rdp` file from (the contract's console route, relative to the API root). */
export const rdpFilePath = (deviceId: string, vmId: string) => `/hyperv/hosts/${encodeURIComponent(deviceId)}/vms/${encodeURIComponent(vmId)}/console.rdp`;

export const USE_ANOTHER_ACCOUNT = "Use another account";
export const USE_TEMPORARY_ACCOUNT = "Use a temporary account";

/**
 * The VM's console, like Hyper-V Manager's (ADR-0104): one click opens the screen in a window of its own, at the sign-in
 * screen or the desktop, with no account to type. The host's agent makes an account for the session and removes it after.
 * When it cannot, or the person prefers, the dialog asks for an account of the host's Hyper-V Administrators group as before.
 * Or download a `.rdp` file for your own Remote Desktop program.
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
  const [address, setAddress] = useState<string | null>(null);
  const [fileError, setFileError] = useState<string | null>(null);
  const [fileBusy, setFileBusy] = useState(false);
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
  // The host's main address (the default-route adapter's) is the default; addresses on internal or NAT virtual switches come last.
  const choices = hostAddressChoices(info.data?.data);
  const fileAddress = (address ?? choices[0]?.address ?? device.hostname ?? "").trim();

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

  const getFile = async () => {
    setFileError(null);
    setFileBusy(true);
    try {
      const params: Record<string, string> = { address: fileAddress };
      if (name) params.username = name;
      saveDownload(await download(rdpFilePath(device.id, vm.id), params));
    } catch (e) {
      setFileError(openFailure(e));
    } finally {
      setFileBusy(false);
    }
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
            <Button variant="primary" onClick={submit} disabled={!ready || busy} loading={busy}>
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
            <ReachabilityPanel device={device} vmId={vm.id} />
            <section aria-label="Download a Remote Desktop file" className="flex flex-col gap-2 border-t border-line pt-3">
              <h3 className="text-sm font-medium text-fg">Direct, not using EasyRMM</h3>
              {choices.length > 1 && (
                <SelectField label="Host addresses" hint="The first is the host's main address on your network." value={choices.some((c) => c.address === fileAddress) ? fileAddress : ""} onChange={(e) => e.target.value !== "" && setAddress(e.target.value)}>
                  {!choices.some((c) => c.address === fileAddress) && <option value="">Another address</option>}
                  {choices.map((c) => (
                    <option key={c.address} value={c.address}>
                      {hostAddressLabel(c)}
                    </option>
                  ))}
                </SelectField>
              )}
              <TextField
                label="Host address in the file"
                hint="The address your computer uses to reach the host."
                value={fileAddress}
                onChange={(e) => setAddress(e.target.value)}
                autoComplete="off"
                spellCheck={false}
              />
              <div className="flex flex-wrap items-center gap-2">
                <Button type="button" icon={<Download className="size-3.5" aria-hidden />} onClick={getFile} loading={fileBusy} disabled={fileAddress === "" || fileBusy}>
                  Download .rdp file
                </Button>
                <span className="text-xs text-muted">{RDP_FILE_NOTE}</span>
              </div>
              <p className="text-xs text-muted">The file holds no password. Your Remote Desktop program warns that its publisher is unknown, because the file is not signed.</p>
              {fileError && <Alert tone="danger">{fileError}</Alert>}
            </section>
          </>
        )}
      </form>
    </Dialog>
  );
}
