import { useId, useState, type FormEvent } from "react";
import { useApi, useApiMutation } from "../../api/hooks";
import { api, ApiError } from "../../api/client";
import type { KeystoreInitResponse, KeystoreKekVersion, KeystoreStatus } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { Dialog } from "../../components/Dialog";
import { KeystoreAlerts } from "../../components/KeystoreAlerts";
import { keystoreNotice } from "../devices/DeviceRecoveryKeys";
import { Alert, Badge, Button, Card, ErrorState, InlineError, Spinner, TableWrap, TextField } from "../../components/ui";
import { formatDateTime } from "../../lib/format";
import { useKeystoreSetup, type KeystoreSetup } from "./keystoreSetup";

// Settings > Keystore (ADR-0081, amended 2026-11-30): the keystore is set up, opened after a restart and kept from
// here, with no command at the host. The server asks for a step-up before each of these; the API client shows it.

const STATE_TONE = {
  unsealed: "ok",
  sealed: "danger",
  unavailable: "danger",
  uninitialised: "warn",
} as const;

const MODE_WORDS: Record<string, string> = {
  tpm: "this server's security chip (TPM)",
  passphrase: "a passphrase",
  file: "a key file on this server",
};

const MIN_PASSPHRASE = 16;

type Mode = "tpm" | "passphrase" | "file";

function fieldError(error: unknown, field: string): string | undefined {
  return error instanceof ApiError ? error.fields[field] : undefined;
}

/** Fetches a version's recovery bundle and hands it to the browser as a file. */
async function downloadBundle(version: number): Promise<void> {
  const text = await api.get<string>(`/keystore/bundles/${version}`);
  const url = URL.createObjectURL(new Blob([text], { type: "application/octet-stream" }));
  const a = document.createElement("a");
  a.href = url;
  a.download = `easyrmm-keystore-kek-v${version}.bundle`;
  document.body.append(a);
  a.click();
  a.remove();
  // Not at once: a browser that has not started the download yet would lose the file.
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}

function BundleButton({ version, onDone, primary = false }: { version: number; onDone?: () => void; primary?: boolean }) {
  // The keystore records that the bundle was downloaded, which is what lets a version be finished: its status is asked again.
  const dl = useApiMutation((v: number) => downloadBundle(v), { invalidate: ["/keystore"], onSuccess: () => onDone?.() });
  return (
    <div className="flex flex-col gap-2">
      <div>
        <Button variant={primary ? "primary" : "secondary"} onClick={() => dl.mutate(version)} disabled={dl.isPending}>
          {dl.isPending ? "Downloading…" : `Download the recovery bundle (version ${version})`}
        </Button>
      </div>
      <InlineError error={dl.error} />
    </div>
  );
}

/** Step 1: how the keystore's key is protected on this server. */
function Choose({ tpmAvailable, onMade }: { tpmAvailable: boolean; onMade: (code: string, version: number) => void }) {
  const name = useId();
  const [mode, setMode] = useState<Mode>(tpmAvailable ? "tpm" : "passphrase");
  const [passphrase, setPassphrase] = useState("");
  const [confirm, setConfirm] = useState("");
  const [fileAccepted, setFileAccepted] = useState(false);
  const [problem, setProblem] = useState("");
  const init = useApiMutation(
    (vars: { mode: Mode; passphrase: string }) => api.post<KeystoreInitResponse>("/keystore/init", vars),
    { onSuccess: (r) => onMade(r.recoveryCode, r.version) },
  );

  const submit = (e: FormEvent) => {
    e.preventDefault();
    setProblem("");
    if (mode === "passphrase") {
      if (passphrase.length < MIN_PASSPHRASE) return setProblem(`The passphrase must be at least ${MIN_PASSPHRASE} characters.`);
      if (passphrase !== confirm) return setProblem("The two passphrases are not the same.");
    }
    if (mode === "file" && !fileAccepted) return setProblem("Tick the box to choose the key file.");
    init.mutate({ mode, passphrase: mode === "passphrase" ? passphrase : "" });
  };

  const option = (value: Mode, title: string, text: string) => (
    <label className="flex cursor-pointer items-start gap-3 rounded border border-line p-3">
      <input
        type="radio"
        name={name}
        className="mt-1 size-4 accent-accent"
        checked={mode === value}
        onChange={() => setMode(value)}
      />
      <span className="flex flex-col gap-1">
        <span className="text-sm font-medium">{title}</span>
        <span className="text-sm text-muted">{text}</span>
      </span>
    </label>
  );

  return (
    <form className="flex flex-col gap-4" onSubmit={submit}>
      <p className="text-sm text-muted">
        The keystore holds the key that protects BitLocker and LUKS recovery keys. It is not set up yet, so recovery keys are
        not being kept. Setting it up takes two steps: choose how its key is protected, then save the recovery code and the
        recovery bundle.
      </p>
      <fieldset className="flex flex-col gap-2">
        <legend className="mb-2 text-sm font-medium">How the keystore's key is protected on this server</legend>
        {tpmAvailable &&
          option(
            "tpm",
            "This server's security chip (TPM)",
            "Recommended. The keystore opens by itself after a restart, and its key cannot be used on another machine.",
          )}
        {option(
          "passphrase",
          "A passphrase",
          "After every restart of the server, a platform administrator types it on this page. Until then no recovery key can be read or checked.",
        )}
        {option(
          "file",
          "A key file on this server",
          "The keystore opens by itself after a restart. Weaker: anyone who gets a copy of this server's disk can open it.",
        )}
      </fieldset>
      {!tpmAvailable && (
        <p className="text-sm text-muted">This server has no security chip (TPM) the keystore can use, so that protection is not offered.</p>
      )}
      {mode === "passphrase" && (
        <div className="flex flex-col gap-3">
          <TextField
            type="password"
            label="Passphrase"
            hint={`At least ${MIN_PASSPHRASE} characters. It is stored nowhere: keep it in a password manager.`}
            value={passphrase}
            onChange={(e) => setPassphrase(e.target.value)}
            error={fieldError(init.error, "passphrase")}
            autoComplete="new-password"
          />
          <TextField
            type="password"
            label="Passphrase again"
            value={confirm}
            onChange={(e) => setConfirm(e.target.value)}
            autoComplete="new-password"
          />
        </div>
      )}
      {mode === "file" && (
        <label className="flex items-start gap-2 text-sm">
          <input type="checkbox" className="mt-1 size-4 accent-accent" checked={fileAccepted} onChange={(e) => setFileAccepted(e.target.checked)} />
          <span>I understand that a copy of this server's disk opens the keystore.</span>
        </label>
      )}
      {problem && <Alert tone="danger">{problem}</Alert>}
      <InlineError error={init.error} fields={["passphrase"]} />
      <div>
        <Button type="submit" variant="primary" disabled={init.isPending}>
          {init.isPending ? "Setting up…" : "Set up the keystore"}
        </Button>
      </div>
    </form>
  );
}

/** The recovery code typed back: shows that the code that was saved opens the bundle. Never needed to finish a new setup. */
function Prove({ version, onDone, submitLabel = "Prove the recovery" }: { version: number; onDone: () => void; submitLabel?: string }) {
  const [code, setCode] = useState("");
  const verify = useApiMutation((vars: { version: number; code: string }) => api.post<{ version: number }>("/keystore/verify-recovery", vars), {
    invalidate: ["/keystore"],
    onSuccess: () => onDone(),
  });
  return (
    <form
      className="flex flex-col gap-3"
      onSubmit={(e) => {
        e.preventDefault();
        verify.mutate({ version, code: code.trim() });
      }}
    >
      <TextField
        label="Recovery code"
        hint="Type the code you saved. Dashes and spaces do not matter."
        value={code}
        onChange={(e) => setCode(e.target.value)}
        error={fieldError(verify.error, "code")}
        autoComplete="off"
        spellCheck={false}
      />
      <InlineError error={verify.error} fields={["code"]} />
      <div>
        <Button type="submit" variant="primary" disabled={verify.isPending || code.trim() === ""}>
          {verify.isPending ? "Checking…" : submitLabel}
        </Button>
      </div>
    </form>
  );
}

/**
 * Finishes a key version's setup on its administrator's word that the code and the bundle are saved. No code is typed
 * back: the keystore opened the bundle with the code itself when it made them, and asks only that the bundle was
 * downloaded.
 */
function useFinish(onDone: () => void) {
  return useApiMutation((version: number) => api.post<{ version: number }>("/keystore/confirm-recovery", { version }), {
    invalidate: ["/keystore"],
    onSuccess: () => onDone(),
  });
}

/** The tick and the button that finish a setup, with what the button waits for said beside it. */
function SavedAndFinish({
  version,
  downloaded,
  saved,
  onSaved,
  onDone,
}: {
  version: number;
  downloaded: boolean;
  saved: boolean;
  onSaved: (yes: boolean) => void;
  onDone: () => void;
}) {
  const finish = useFinish(onDone);
  return (
    <>
      <label className="flex items-start gap-2 text-sm">
        <input type="checkbox" className="mt-1 size-4 accent-accent" checked={saved} onChange={(e) => onSaved(e.target.checked)} />
        <span>I saved the recovery code and the bundle in two different places.</span>
      </label>
      <InlineError error={finish.error} />
      <div className="flex flex-wrap items-center gap-3">
        <Button variant="primary" onClick={() => finish.mutate(version)} disabled={!downloaded || !saved || finish.isPending}>
          {finish.isPending ? "Finishing…" : "Finish setting up"}
        </Button>
        {(!downloaded || !saved) && (
          <span className="text-sm text-muted">
            {!downloaded ? "Download the recovery bundle first." : "Tick the box once both are saved."}
          </span>
        )}
      </div>
    </>
  );
}

/**
 * Step 2 of a setup that was just made: save the code and the bundle, then finish. Where it stands is the kept
 * setup's, so leaving the tab and coming back finds the code still shown.
 */
function Save({
  setup,
  change,
  onDone,
}: {
  setup: KeystoreSetup;
  change: (patch: Partial<Pick<KeystoreSetup, "downloaded" | "saved">>) => void;
  onDone: () => void;
}) {
  const { downloaded, saved } = setup;
  return (
    <div className="flex flex-col gap-4">
      <h3 className="text-sm font-medium">Step 2 of 2: save the recovery code and the recovery bundle</h3>
      <Alert tone="warn" title="This is the only time the recovery code is shown">
        It is stored nowhere, and it is not inside the bundle. If this server is lost, the code and the bundle together are
        the only way to get the recovery keys back.
      </Alert>
      <div>
        <p className="mb-1 text-sm font-medium">Recovery code</p>
        <div className="select-all break-all rounded border border-line bg-surface-sunken p-4 font-mono text-lg" data-testid="recovery-code">
          {setup.code}
        </div>
      </div>
      <BundleButton version={setup.version} onDone={() => change({ downloaded: true })} primary={!downloaded} />
      <p className="text-sm text-muted">
        Keep them in two different places, and neither with this server's backups: the code in a password manager or a safe,
        the bundle file on offline storage. The bundle is locked with the code, so either one alone opens nothing.
      </p>
      <SavedAndFinish
        version={setup.version}
        downloaded={downloaded}
        saved={saved}
        onSaved={(yes) => change({ saved: yes })}
        onDone={onDone}
      />
      <p className="text-sm text-muted">
        You can look at other pages meanwhile and come back; reloading or closing this page loses the code.
      </p>
    </div>
  );
}

function StartOver({ onDone }: { onDone: () => void }) {
  const [open, setOpen] = useState(false);
  const reset = useApiMutation(() => api.post<KeystoreStatus>("/keystore/start-over"), {
    invalidate: ["/keystore"],
    onSuccess: () => {
      setOpen(false);
      onDone();
    },
  });
  return (
    <>
      <Button variant="danger-ghost" onClick={() => setOpen(true)}>
        Start over
      </Button>
      <Dialog
        open={open}
        onClose={() => setOpen(false)}
        title="Start the keystore's setup over?"
        description="This deletes the keystore's key and its recovery bundle. Its setup was never finished, so it has protected nothing and nothing is lost. You then set it up again and get a new recovery code."
        footer={
          <>
            <Button variant="ghost" onClick={() => setOpen(false)}>
              Cancel
            </Button>
            <Button variant="danger" onClick={() => reset.mutate()} disabled={reset.isPending}>
              {reset.isPending ? "Starting over…" : "Start over"}
            </Button>
          </>
        }
      >
        <InlineError error={reset.error} />
      </Dialog>
    </>
  );
}

/** A keystore that was set up but never finished: finish it, or start over. */
function Finish({ status, onDone }: { status: KeystoreStatus; onDone: () => void }) {
  const pending = status.versions[0];
  const version = pending?.version ?? 1;
  const [downloaded, setDownloaded] = useState(false);
  const [saved, setSaved] = useState(false);
  return (
    <div className="flex flex-col gap-4">
      <Alert tone="warn" title="The keystore's setup is not finished">
        It was set up{status.mode ? `, protected by ${MODE_WORDS[status.mode] ?? status.mode},` : ""} but the setup was never
        finished, so it protects nothing yet and no recovery key is being kept.
      </Alert>
      <div className="flex flex-col gap-3">
        <h3 className="text-sm font-medium">If you saved the recovery code</h3>
        {pending?.canConfirm ? (
          <>
            <p className="text-sm text-muted">
              Download the recovery bundle if you did not keep it, then finish. The code is not asked for again.
            </p>
            <BundleButton version={version} onDone={() => setDownloaded(true)} />
            <SavedAndFinish
              version={version}
              downloaded={downloaded || Boolean(pending.bundleTakenAt)}
              saved={saved}
              onSaved={setSaved}
              onDone={onDone}
            />
          </>
        ) : (
          <>
            <p className="text-sm text-muted">
              This keystore was set up by an earlier version of EasyRMM, which did not check its recovery bundle itself, so
              the code is asked for once: type it to finish. Download the bundle first if you did not keep it.
            </p>
            <BundleButton version={version} />
            <Prove version={version} onDone={onDone} submitLabel="Finish setting up" />
          </>
        )}
      </div>
      <div className="flex flex-col gap-3 border-t border-line pt-4">
        <h3 className="text-sm font-medium">If you do not have the recovery code</h3>
        <p className="text-sm text-muted">
          The code was shown once and is stored nowhere. Start over to set the keystore up again with a new code. Nothing is
          lost: this keystore has protected nothing.
        </p>
        <div>
          <StartOver onDone={onDone} />
        </div>
      </div>
    </div>
  );
}

function Unseal({ status, onDone }: { status: KeystoreStatus; onDone: () => void }) {
  const [passphrase, setPassphrase] = useState("");
  const unseal = useApiMutation((vars: { passphrase: string }) => api.post<KeystoreStatus>("/keystore/unseal", vars), {
    invalidate: ["/keystore"],
    onSuccess: () => {
      setPassphrase("");
      onDone();
    },
  });
  return (
    <form
      className="flex flex-col gap-4"
      onSubmit={(e) => {
        e.preventDefault();
        unseal.mutate({ passphrase });
      }}
    >
      <Alert tone="warn" title="The keystore is closed">
        The server restarted{status.sealedSince ? ` (${formatDateTime(status.sealedSince)})` : ""}, and a keystore protected by a
        passphrase stays closed until the passphrase is typed. Recovery keys already kept are safe; none can be read or checked
        until it is open.
      </Alert>
      <TextField
        type="password"
        label="Keystore passphrase"
        value={passphrase}
        onChange={(e) => setPassphrase(e.target.value)}
        error={fieldError(unseal.error, "passphrase")}
        autoComplete="off"
      />
      <InlineError error={unseal.error} fields={["passphrase"]} />
      <div>
        <Button type="submit" variant="primary" disabled={unseal.isPending || passphrase === ""}>
          {unseal.isPending ? "Opening…" : "Open the keystore"}
        </Button>
      </div>
    </form>
  );
}

/** The recovery code typed back for a version that is in use: shows that the code that was saved is the right one. */
function CheckDialog({ version, onClose }: { version: KeystoreKekVersion | null; onClose: () => void }) {
  return (
    <Dialog
      open={version !== null}
      onClose={onClose}
      title={version ? `Check the recovery code against version ${version.version}` : ""}
      description="Type the keystore's recovery code. The keystore opens this version's bundle with it, which shows that the code you saved is the right one."
    >
      {version && <Prove version={version.version} onDone={onClose} submitLabel="Check the code" />}
    </Dialog>
  );
}

/** Puts a new key version to use once its bundle was downloaded. No code is typed: its bundle is locked with the same one. */
function StartUsing({ version }: { version: KeystoreKekVersion }) {
  const finish = useFinish(() => undefined);
  return (
    <div className="flex flex-col gap-1">
      <div>
        <Button variant="primary" onClick={() => finish.mutate(version.version)} disabled={!version.bundleTakenAt || finish.isPending}>
          {finish.isPending ? "Starting…" : `Start using version ${version.version}`}
        </Button>
      </div>
      {!version.bundleTakenAt && <span className="text-xs text-muted">Download its bundle first.</span>}
      <InlineError error={finish.error} />
    </div>
  );
}

function NewVersion() {
  const [open, setOpen] = useState(false);
  const make = useApiMutation(() => api.post<{ version: number }>("/keystore/versions"), {
    invalidate: ["/keystore"],
    onSuccess: () => setOpen(false),
  });
  return (
    <>
      <Button variant="secondary" onClick={() => setOpen(true)}>
        Make a new key version
      </Button>
      <Dialog
        open={open}
        onClose={() => setOpen(false)}
        title="Make a new key version?"
        description="The keystore makes a new key and its recovery bundle. Download the new bundle and keep it with the others, then start using the version: from then on it protects new keys, and the older one stays for what it already protects. Your recovery code stays the same."
        footer={
          <>
            <Button variant="ghost" onClick={() => setOpen(false)}>
              Cancel
            </Button>
            <Button variant="primary" onClick={() => make.mutate()} disabled={make.isPending}>
              {make.isPending ? "Making…" : "Make the version"}
            </Button>
          </>
        }
      >
        <InlineError error={make.error} />
      </Dialog>
    </>
  );
}

function Overview({ status, canSetUp }: { status: KeystoreStatus; canSetUp: boolean }) {
  const [checking, setChecking] = useState<KeystoreKekVersion | null>(null);
  const notice = keystoreNotice({
    state: status.state,
    recoveryVerified: status.recoveryVerified,
    detail: status.detail,
    fileMode: status.mode === "file",
  });
  return (
    <div className="flex flex-col gap-3">
      <div className="flex flex-wrap items-center gap-2 text-sm">
        <Badge tone={STATE_TONE[status.state]}>{status.state === "unsealed" ? "open" : status.state}</Badge>
        {status.mode && <span className="text-muted">protected by {MODE_WORDS[status.mode] ?? status.mode}</span>}
        {status.detail && <span className="text-muted">({status.detail})</span>}
      </div>
      {notice && <Alert tone="warn">{notice}</Alert>}
      {status.versions.length > 0 && (
        <TableWrap>
          <table className="w-full text-sm">
            <caption className="sr-only">Key versions</caption>
            <thead>
              <tr className="border-b border-line text-left text-xs text-muted">
                <th className="px-3 py-2 font-medium">Version</th>
                <th className="px-3 py-2 font-medium">Made</th>
                <th className="px-3 py-2 font-medium">Recovery</th>
                <th className="px-3 py-2 font-medium">In use</th>
                <th className="px-3 py-2 font-medium">Keys it wraps</th>
                {canSetUp && <th className="px-3 py-2 font-medium">Recovery bundle</th>}
              </tr>
            </thead>
            <tbody>
              {status.versions.map((v) => (
                <tr key={v.version} className="border-b border-line last:border-0">
                  <td className="px-3 py-2">
                    v{v.version}
                    {v.version === status.primary && <span className="ml-2 text-xs text-muted">primary</span>}
                  </td>
                  <td className="px-3 py-2">{formatDateTime(v.createdAt)}</td>
                  <td className="px-3 py-2">
                    {!v.recoveryVerifiedAt ? (
                      <Badge tone="warn">not in use yet</Badge>
                    ) : v.proof === "self_check" ? (
                      <Badge tone="ok" title="The recovery code has not been typed back since the setup.">
                        saved {formatDateTime(v.recoveryVerifiedAt)}
                      </Badge>
                    ) : (
                      <Badge tone="ok">verified {formatDateTime(v.recoveryVerifiedAt)}</Badge>
                    )}
                  </td>
                  <td className="px-3 py-2">{v.open ? "yes" : "no"}</td>
                  <td className="px-3 py-2">{status.kekUsage?.find((u) => u.version === v.version)?.keys ?? 0}</td>
                  {canSetUp && (
                    <td className="px-3 py-2">
                      <div className="flex flex-wrap items-start gap-2">
                        <BundleButton version={v.version} />
                        {!v.recoveryVerifiedAt && <StartUsing version={v} />}
                        {v.recoveryVerifiedAt && v.proof === "self_check" && (
                          <Button variant="ghost" onClick={() => setChecking(v)}>
                            Check the recovery code (version {v.version})
                          </Button>
                        )}
                      </div>
                    </td>
                  )}
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {canSetUp && status.state === "unsealed" && status.recoveryVerified && (
        <div>
          <NewVersion />
        </div>
      )}
      <CheckDialog version={checking} onClose={() => setChecking(null)} />
    </div>
  );
}

export function KeystoreTab() {
  const q = useApi<KeystoreStatus>("/keystore", undefined, {
    refetchInterval: 30_000,
    staleTime: 10_000,
  });
  // A setup under way stays until it is finished, whatever the keystore's status becomes meanwhile and wherever in
  // the console its administrator goes: the recovery code is shown once, and losing the step would lose it.
  const { session } = useAuth();
  const { setup, begin, change, forget } = useKeystoreSetup(session?.user.id ?? "");
  const refresh = () => void q.refetch();
  const finished = () => {
    forget();
    refresh();
  };

  let body;
  if (setup) {
    body = <Save setup={setup} change={change} onDone={finished} />;
  } else if (q.isPending) {
    body = <Spinner />;
  } else if (q.isError) {
    body = <ErrorState error={q.error} onRetry={refresh} compact />;
  } else {
    const st = q.data;
    const canSetUp = st.consoleSetup !== false;
    if (st.state === "unavailable") {
      body = (
        <Alert tone="danger" title="The keystore does not answer">
          Its container may be stopped or still starting. Recovery keys already kept are safe; nothing new is checked until it
          answers.
        </Alert>
      );
    } else if (!canSetUp && (st.state === "uninitialised" || !st.recoveryVerified || st.state === "sealed")) {
      body = (
        <div className="flex flex-col gap-3">
          <Alert tone="warn" title="This server keeps the keystore's setup at the host">
            Setting up and opening the keystore from the console is turned off on this server
            (EASYRMM_KEYSTORE_CONSOLE_SETUP=off). It is done with the easyrmm-keystore command at the host.
          </Alert>
          <Overview status={st} canSetUp={false} />
        </div>
      );
    } else if (st.state === "uninitialised") {
      body = <Choose tpmAvailable={st.tpmAvailable === true} onMade={begin} />;
    } else if (!st.recoveryVerified) {
      body = <Finish status={st} onDone={finished} />;
    } else if (st.state === "sealed" && st.mode === "passphrase") {
      body = <Unseal status={st} onDone={refresh} />;
    } else {
      body = <Overview status={st} canSetUp={canSetUp} />;
    }
  }
  return (
    <div className="flex flex-col gap-4">
      <Card title="Keystore">{body}</Card>
      <Card title="Keystore alerts">
        <KeystoreAlerts canResolve />
      </Card>
    </div>
  );
}
