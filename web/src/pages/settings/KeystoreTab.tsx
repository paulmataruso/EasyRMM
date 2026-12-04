import { useId, useState, type FormEvent, type ReactNode } from "react";
import { useApi, useApiMutation } from "../../api/hooks";
import { api, ApiError } from "../../api/client";
import type { KeystoreInitResponse, KeystoreKekRetention, KeystoreKekVersion, KeystoreRecoveryFile, KeystoreStatus } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { Dialog } from "../../components/Dialog";
import { KeystoreAlerts } from "../../components/KeystoreAlerts";
import { keystoreNotice } from "../devices/DeviceRecoveryKeys";
import { Alert, Badge, Button, Card, ErrorState, Field, InlineError, Spinner, TableWrap, TextField } from "../../components/ui";
import { formatDateTime } from "../../lib/format";
import { KeystoreEscrowCheck } from "./KeystoreEscrowCheck";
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

const RECOVERY_FILE_FORMAT = "easyrmm-keystore-recovery-file-v1";
const BUNDLE_FORMAT = "easyrmm-kek-bundle-v1";

/** Hands text to the browser as a file to save. */
function saveFile(name: string, text: string): void {
  const url = URL.createObjectURL(new Blob([text], { type: "application/octet-stream" }));
  const a = document.createElement("a");
  a.href = url;
  a.download = name;
  document.body.append(a);
  a.click();
  a.remove();
  // Not at once: a browser that has not started the download yet would lose the file.
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}

/** Fetches a version's recovery bundle and hands it to the browser as a file. */
async function downloadBundle(version: number): Promise<void> {
  saveFile(`easyrmm-keystore-kek-v${version}.bundle`, await api.get<string>(`/keystore/bundles/${version}`));
}

/**
 * The recovery file: one file that restores the keystore. The keystore gives every key version's bundle and the salt
 * the code is stretched with; the code is added here, in the browser, so that the server never holds the two together.
 */
async function downloadRecoveryFile(code: string): Promise<void> {
  const part = await api.get<KeystoreRecoveryFile>("/keystore/recovery-file");
  const file = {
    format: part.format,
    notice:
      "This one file restores the EasyRMM keystore: with a backup of the database it opens every BitLocker and LUKS recovery key. Keep it offline, and never on the EasyRMM server.",
    server: window.location.host,
    madeAt: new Date().toISOString(),
    recoveryCode: code,
    recoverySalt: part.recoverySalt,
    bundles: part.bundles,
  };
  saveFile(`easyrmm-keystore-recovery-${file.madeAt.slice(0, 10)}.json`, JSON.stringify(file, null, 2) + "\n");
}

function readText(file: File): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result ?? ""));
    reader.onerror = () => reject(new Error("The file could not be read."));
    reader.readAsText(file);
  });
}

/** A recovery file (or one recovery bundle) chosen for a restore. Its code, when it carries one, is sent beside it. */
interface ChosenFile {
  name: string;
  doc: Record<string, unknown>;
  code: string;
  versions: number;
}

async function readRecoveryFile(file: File): Promise<ChosenFile> {
  const not = new Error("That is not a keystore recovery file.");
  if (file.size > 30_000) throw new Error("That file is too large to be a keystore recovery file.");
  let parsed: unknown;
  try {
    parsed = JSON.parse(await readText(file));
  } catch {
    throw not;
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) throw not;
  const { recoveryCode, ...doc } = parsed as Record<string, unknown>;
  if (doc.format !== RECOVERY_FILE_FORMAT && doc.format !== BUNDLE_FORMAT) throw not;
  return {
    name: file.name,
    doc,
    code: typeof recoveryCode === "string" ? recoveryCode : "",
    versions: Array.isArray(doc.bundles) ? doc.bundles.length : 1,
  };
}

function BundleButton({
  version,
  onDone,
  primary = false,
  label,
}: {
  version: number;
  onDone?: () => void;
  primary?: boolean;
  label?: string;
}) {
  // The keystore records that the bundle was downloaded, which is what lets a version be finished: its status is asked again.
  const dl = useApiMutation((v: number) => downloadBundle(v), { invalidate: ["/keystore"], onSuccess: () => onDone?.() });
  return (
    <div className="flex flex-col gap-2">
      <div>
        <Button variant={primary ? "primary" : "secondary"} onClick={() => dl.mutate(version)} disabled={dl.isPending}>
          {dl.isPending ? "Downloading…" : (label ?? `Download the recovery bundle (version ${version})`)}
        </Button>
      </div>
      <InlineError error={dl.error} />
    </div>
  );
}

/** How the keystore's key is protected on this server, as its administrator is choosing it. */
function useProtection(tpmAvailable: boolean) {
  const [mode, setMode] = useState<Mode>(tpmAvailable ? "tpm" : "passphrase");
  const [passphrase, setPassphrase] = useState("");
  const [confirm, setConfirm] = useState("");
  const [fileAccepted, setFileAccepted] = useState(false);
  /** The generated six-word passphrase, while it is the one in the field. */
  const [generated, setGenerated] = useState("");
  const generate = useApiMutation(() => api.post<{ passphrase: string }>("/keystore/passphrase", {}), {
    onSuccess: (r) => {
      setPassphrase(r.passphrase);
      setConfirm(r.passphrase);
      setGenerated(r.passphrase);
    },
  });
  return {
    generate,
    generated: generated !== "" && generated === passphrase ? generated : "",
    mode,
    setMode,
    passphrase,
    setPassphrase,
    confirm,
    setConfirm,
    fileAccepted,
    setFileAccepted,
    /** The passphrase to send: only the passphrase protection has one. */
    sent: mode === "passphrase" ? passphrase : "",
    /** What is wrong with the choice as it stands, or "". */
    problem: (): string => {
      if (mode === "passphrase") {
        if (passphrase.length < MIN_PASSPHRASE) return `The passphrase must be at least ${MIN_PASSPHRASE} characters.`;
        if (passphrase !== confirm) return "The two passphrases are not the same.";
      }
      if (mode === "file" && !fileAccepted) return "Tick the box to choose the key file.";
      return "";
    },
  };
}

function ProtectionFields({
  p,
  tpmAvailable,
  legend,
  passphraseError,
}: {
  p: ReturnType<typeof useProtection>;
  tpmAvailable: boolean;
  legend: string;
  passphraseError?: string;
}) {
  const name = useId();
  const option = (value: Mode, title: string, text: string) => (
    <label className="flex cursor-pointer items-start gap-3 rounded border border-line p-3">
      <input type="radio" name={name} className="mt-1 size-4 accent-accent" checked={p.mode === value} onChange={() => p.setMode(value)} />
      <span className="flex flex-col gap-1">
        <span className="text-sm font-medium">{title}</span>
        <span className="text-sm text-muted">{text}</span>
      </span>
    </label>
  );
  return (
    <>
      <fieldset className="flex flex-col gap-2">
        <legend className="mb-2 text-sm font-medium">{legend}</legend>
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
      {p.mode === "passphrase" && (
        <div className="flex flex-col gap-3">
          <TextField
            type="password"
            label="Passphrase"
            hint={`At least ${MIN_PASSPHRASE} characters. It is stored nowhere: keep it in a password manager.`}
            value={p.passphrase}
            onChange={(e) => p.setPassphrase(e.target.value)}
            error={passphraseError}
            autoComplete="new-password"
          />
          <div className="flex flex-col gap-2">
            <div>
              <Button variant="secondary" onClick={() => p.generate.mutate(undefined)} disabled={p.generate.isPending}>
                {p.generate.isPending ? "Generating…" : "Generate six words for me"}
              </Button>
            </div>
            <InlineError error={p.generate.error} />
            {p.generated && (
              <Alert tone="warn">
                Write this passphrase down now. It is shown here once and stored nowhere:{" "}
                <code className="font-mono text-base" data-testid="generated-passphrase">
                  {p.generated}
                </code>
              </Alert>
            )}
          </div>
          <TextField
            type="password"
            label="Passphrase again"
            value={p.confirm}
            onChange={(e) => p.setConfirm(e.target.value)}
            autoComplete="new-password"
          />
        </div>
      )}
      {p.mode === "file" && (
        <label className="flex items-start gap-2 text-sm">
          <input type="checkbox" className="mt-1 size-4 accent-accent" checked={p.fileAccepted} onChange={(e) => p.setFileAccepted(e.target.checked)} />
          <span>I understand that a copy of this server's disk opens the keystore.</span>
        </label>
      )}
    </>
  );
}

/** Step 1: how the keystore's key is protected on this server. */
function Choose({
  tpmAvailable,
  onMade,
  onRestore,
}: {
  tpmAvailable: boolean;
  onMade: (code: string, version: number) => void;
  onRestore: () => void;
}) {
  const p = useProtection(tpmAvailable);
  const [problem, setProblem] = useState("");
  const init = useApiMutation(
    (vars: { mode: Mode; passphrase: string }) => api.post<KeystoreInitResponse>("/keystore/init", vars),
    { onSuccess: (r) => onMade(r.recoveryCode, r.version) },
  );

  const submit = (e: FormEvent) => {
    e.preventDefault();
    const wrong = p.problem();
    setProblem(wrong);
    if (!wrong) init.mutate({ mode: p.mode, passphrase: p.sent });
  };

  return (
    <form className="flex flex-col gap-4" onSubmit={submit}>
      <p className="text-sm text-muted">
        The keystore holds the key that protects BitLocker and LUKS recovery keys. It is not set up yet, so recovery keys are
        not being kept. Setting it up takes two steps: choose how its key is protected, then save the recovery file.
      </p>
      <ProtectionFields
        p={p}
        tpmAvailable={tpmAvailable}
        legend="How the keystore's key is protected on this server"
        passphraseError={fieldError(init.error, "passphrase")}
      />
      {problem && <Alert tone="danger">{problem}</Alert>}
      <InlineError error={init.error} fields={["passphrase"]} />
      <div>
        <Button type="submit" variant="primary" disabled={init.isPending}>
          {init.isPending ? "Setting up…" : "Set up the keystore"}
        </Button>
      </div>
      <div className="flex flex-col gap-2 border-t border-line pt-4">
        <h3 className="text-sm font-medium">Replacing a server whose keystore was set up?</h3>
        <p className="text-sm text-muted">
          Restore that keystore from its recovery file, so that the recovery keys in the restored database open again. A new
          setup cannot open them.
        </p>
        <div>
          <Button variant="secondary" onClick={onRestore}>
            Restore from a recovery file
          </Button>
        </div>
      </div>
    </form>
  );
}

/**
 * Gives a keystore its keys back from its recovery file and code, under a protection chosen now: on a server whose
 * keystore was never set up (the file is needed), or for a keystore that is set up and cannot open, such as one whose
 * passphrase is lost (the code alone does: the keystore still has its bundles).
 */
function Restore({
  tpmAvailable,
  needsFile,
  onDone,
  onCancel,
}: {
  tpmAvailable: boolean;
  needsFile: boolean;
  onDone: () => void;
  onCancel: () => void;
}) {
  const fileId = useId();
  const p = useProtection(tpmAvailable);
  const [chosen, setChosen] = useState<ChosenFile | null>(null);
  const [code, setCode] = useState("");
  const [problem, setProblem] = useState("");
  const restore = useApiMutation(
    (vars: { mode: Mode; passphrase: string; code: string; file?: Record<string, unknown> }) => api.post<KeystoreStatus>("/keystore/restore", vars),
    { invalidate: ["/keystore"], onSuccess: () => onDone() },
  );
  const theCode = chosen?.code || code.trim();

  const pick = async (file: File | undefined) => {
    setProblem("");
    setChosen(null);
    if (!file) return;
    try {
      setChosen(await readRecoveryFile(file));
    } catch (e) {
      setProblem(e instanceof Error ? e.message : "The file could not be read.");
    }
  };

  const submit = (e: FormEvent) => {
    e.preventDefault();
    const wrong = (needsFile && !chosen && "Choose the recovery file.") || (!theCode && "Enter the recovery code.") || p.problem();
    setProblem(wrong || "");
    if (!wrong) restore.mutate({ mode: p.mode, passphrase: p.sent, code: theCode, file: chosen?.doc });
  };

  return (
    <form className="flex flex-col gap-4" onSubmit={submit}>
      <h3 className="text-sm font-medium">Restore the keystore</h3>
      <p className="text-sm text-muted">
        {needsFile
          ? "Choose the recovery file of the keystore this server replaces. It gives the keystore's keys back, so that the recovery keys in the restored database open again."
          : "The recovery code opens the keystore again and puts its key under a protection you choose now. The lost passphrase stops working."}
      </p>
      <Field
        label="Recovery file"
        htmlFor={fileId}
        hint={
          needsFile
            ? "The file saved when the keystore was set up, or a recovery bundle downloaded since."
            : "Not needed if you have the recovery code: this keystore still has its bundles."
        }
      >
        <input
          id={fileId}
          type="file"
          accept=".json,.bundle,application/json"
          className="text-sm"
          onChange={(e) => void pick(e.target.files?.[0])}
        />
      </Field>
      {chosen && (
        <p className="text-sm text-muted">
          {chosen.name}: {chosen.versions === 1 ? "1 key version" : `${chosen.versions} key versions`}
          {chosen.code ? ", with its recovery code." : ", without a recovery code."}
        </p>
      )}
      {!chosen?.code && (
        <TextField
          label="Recovery code"
          hint="Dashes and spaces do not matter."
          value={code}
          onChange={(e) => setCode(e.target.value)}
          autoComplete="off"
          spellCheck={false}
        />
      )}
      <ProtectionFields
        p={p}
        tpmAvailable={tpmAvailable}
        legend="How the restored keystore's key is protected on this server"
        passphraseError={fieldError(restore.error, "passphrase")}
      />
      {problem && <Alert tone="danger">{problem}</Alert>}
      <InlineError error={restore.error} fields={["passphrase"]} />
      <div className="flex flex-wrap gap-2">
        <Button type="submit" variant="primary" disabled={restore.isPending}>
          {restore.isPending ? "Restoring…" : "Restore the keystore"}
        </Button>
        <Button variant="ghost" onClick={onCancel}>
          Cancel
        </Button>
      </div>
    </form>
  );
}

/**
 * Brings back KEK versions a partial restore left out, into the open keystore: the recovery file and the recovery code.
 * The file goes to the keystore through the server, which does not keep it. Asks for step-up and is audited.
 */
function RestoreLost({ onDone, onCancel }: { onDone: () => void; onCancel: () => void }) {
  const fileId = useId();
  const [chosen, setChosen] = useState<ChosenFile | null>(null);
  const [code, setCode] = useState("");
  const [problem, setProblem] = useState("");
  const restore = useApiMutation(
    (vars: { code: string; file: Record<string, unknown> }) => api.post<KeystoreStatus>("/keystore/restore-lost", vars),
    { invalidate: ["/keystore", "/audit"], onSuccess: () => onDone() },
  );
  const theCode = chosen?.code || code.trim();
  const pick = async (file: File | undefined) => {
    setProblem("");
    setChosen(null);
    if (!file) return;
    try {
      setChosen(await readRecoveryFile(file));
    } catch (e) {
      setProblem(e instanceof Error ? e.message : "The file could not be read.");
    }
  };
  const submit = (e: FormEvent) => {
    e.preventDefault();
    const wrong = (!chosen && "Choose the recovery file.") || (!theCode && "Enter the recovery code.") || "";
    setProblem(wrong);
    if (!wrong && chosen) restore.mutate({ code: theCode, file: chosen.doc });
  };
  return (
    <form className="flex flex-col gap-3" onSubmit={submit} aria-label="Restore lost versions">
      <Field label="Recovery file" htmlFor={fileId} hint="The file saved when the keystore was set up, with the lost versions in it.">
        <input id={fileId} type="file" accept=".json,.bundle,application/json" className="text-sm" onChange={(e) => void pick(e.target.files?.[0])} />
      </Field>
      {chosen && (
        <p className="text-sm text-muted">
          {chosen.name}: {chosen.versions === 1 ? "1 key version" : `${chosen.versions} key versions`}
          {chosen.code ? ", with its recovery code." : ", without a recovery code."}
        </p>
      )}
      {!chosen?.code && (
        <TextField label="Recovery code" hint="Dashes and spaces do not matter." value={code} onChange={(e) => setCode(e.target.value)} autoComplete="off" spellCheck={false} />
      )}
      {problem && <Alert tone="danger">{problem}</Alert>}
      <InlineError error={restore.error} />
      <div className="flex flex-wrap gap-2">
        <Button type="submit" variant="primary" disabled={restore.isPending}>
          {restore.isPending ? "Restoring…" : "Restore the lost versions"}
        </Button>
        <Button variant="ghost" onClick={onCancel}>
          Cancel
        </Button>
      </div>
    </form>
  );
}

/** Offers a restore where the keystore is set up and cannot open. */
function RestoreOffer({ children, onRestore }: { children: ReactNode; onRestore: () => void }) {
  return (
    <div className="flex flex-col gap-2 border-t border-line pt-4">
      <p className="text-sm text-muted">{children}</p>
      <div>
        <Button variant="secondary" onClick={onRestore}>
          Restore with the recovery code
        </Button>
      </div>
    </div>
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
  what = "the recovery bundle",
  tick = "I saved the recovery code and the bundle in two different places.",
}: {
  version: number;
  downloaded: boolean;
  saved: boolean;
  onSaved: (yes: boolean) => void;
  onDone: () => void;
  what?: string;
  tick?: string;
}) {
  const finish = useFinish(onDone);
  return (
    <>
      <label className="flex items-start gap-2 text-sm">
        <input type="checkbox" className="mt-1 size-4 accent-accent" checked={saved} onChange={(e) => onSaved(e.target.checked)} />
        <span>{tick}</span>
      </label>
      <InlineError error={finish.error} />
      <div className="flex flex-wrap items-center gap-3">
        <Button variant="primary" onClick={() => finish.mutate(version)} disabled={!downloaded || !saved || finish.isPending}>
          {finish.isPending ? "Finishing…" : "Finish setting up"}
        </Button>
        {(!downloaded || !saved) && (
          <span className="text-sm text-muted">
            {!downloaded ? `Download ${what} first.` : "Tick the box once it is saved."}
          </span>
        )}
      </div>
    </>
  );
}

/** Makes the recovery file with a code that is already in hand, and hands it over. */
function RecoveryFileButton({ code, onDone, primary = false }: { code: string; onDone?: () => void; primary?: boolean }) {
  const dl = useApiMutation(() => downloadRecoveryFile(code), { invalidate: ["/keystore"], onSuccess: () => onDone?.() });
  return (
    <div className="flex flex-col gap-2">
      <div>
        <Button variant={primary ? "primary" : "secondary"} onClick={() => dl.mutate()} disabled={dl.isPending}>
          {dl.isPending ? "Downloading…" : "Download the recovery file"}
        </Button>
      </div>
      <InlineError error={dl.error} />
    </div>
  );
}

/**
 * Step 2 of a setup that was just made: save what restores the keystore, then finish. One file with the code and the
 * bundle in it, or the two kept apart. Where it stands is the kept setup's, so leaving the tab and coming back finds
 * the code still shown.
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
      <h3 className="text-sm font-medium">Step 2 of 2: save what restores the keystore</h3>
      <Alert tone="warn" title="This is the only time the recovery code is shown">
        It is stored nowhere. If this server is lost, or the keystore's passphrase is, the recovery code and the recovery
        bundle are the only way to get the recovery keys back.
      </Alert>
      <div>
        <p className="mb-1 text-sm font-medium">Recovery code</p>
        <div className="select-all break-all rounded border border-line bg-surface-sunken p-4 font-mono text-lg" data-testid="recovery-code">
          {setup.code}
        </div>
      </div>
      <div className="flex flex-col gap-2">
        <h4 className="text-sm font-medium">One file</h4>
        <p className="text-sm text-muted">
          The recovery file has the code and the bundle in it, and alone restores the keystore. Whoever has it can open
          every recovery key: keep it offline, on an encrypted stick or in a safe, and never on this server.
        </p>
        <RecoveryFileButton code={setup.code} onDone={() => change({ downloaded: true })} primary={!downloaded} />
      </div>
      <div className="flex flex-col gap-2">
        <h4 className="text-sm font-medium">Or two things, kept apart</h4>
        <p className="text-sm text-muted">
          Write the code down and keep the bundle file somewhere else. Neither opens anything alone.
        </p>
        <BundleButton version={setup.version} onDone={() => change({ downloaded: true })} label="Download the bundle only" />
      </div>
      <SavedAndFinish
        version={setup.version}
        downloaded={downloaded}
        saved={saved}
        onSaved={(yes) => change({ saved: yes })}
        onDone={onDone}
        what="the recovery file or the bundle"
        tick="I saved it off this server: the recovery file, or the code and the bundle in two different places."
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

function Unseal({ status, onDone, onRestore }: { status: KeystoreStatus; onDone: () => void; onRestore: () => void }) {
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
      <RestoreOffer onRestore={onRestore}>
        Lost the passphrase? The recovery code, or the recovery file, opens the keystore again and sets a new passphrase.
      </RestoreOffer>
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

/**
 * The recovery file for a keystore that is already set up: its administrator types the code, which is checked against
 * the keystore before a file is made with it.
 */
function RecoveryFileLater({ version }: { version: number }) {
  const [open, setOpen] = useState(false);
  const [code, setCode] = useState("");
  const make = useApiMutation(
    async (typed: string) => {
      await api.post("/keystore/verify-recovery", { version, code: typed });
      await downloadRecoveryFile(typed);
    },
    {
      invalidate: ["/keystore"],
      onSuccess: () => {
        setCode("");
        setOpen(false);
      },
    },
  );
  return (
    <>
      <Button variant="secondary" onClick={() => setOpen(true)}>
        Download the recovery file
      </Button>
      <Dialog
        open={open}
        onClose={() => setOpen(false)}
        title="Download the recovery file"
        description="One file that restores the keystore: every key version's bundle and the recovery code. Type the code: it is checked against the keystore, then put in the file by this browser. Whoever has the file can open every recovery key, so keep it offline and never on this server."
      >
        <form
          className="flex flex-col gap-3"
          onSubmit={(e) => {
            e.preventDefault();
            make.mutate(code.trim());
          }}
        >
          <TextField
            label="Recovery code"
            hint="Dashes and spaces do not matter."
            value={code}
            onChange={(e) => setCode(e.target.value)}
            error={fieldError(make.error, "code")}
            autoComplete="off"
            spellCheck={false}
          />
          <InlineError error={make.error} fields={["code"]} />
          <div>
            <Button type="submit" variant="primary" disabled={make.isPending || code.trim() === ""}>
              {make.isPending ? "Checking…" : "Check the code and download"}
            </Button>
          </div>
        </form>
      </Dialog>
    </>
  );
}

/**
 * Destroys an old key version: its sealed key and its recovery bundle go, so a backup that holds keys wrapped by it can
 * no longer be opened. Allowed once no key uses the version and 30 days have passed since a newer one took over; the
 * recovery code is typed.
 */
function DestroyVersion({ version, retention }: { version: number; retention: KeystoreKekRetention }) {
  const [open, setOpen] = useState(false);
  const [code, setCode] = useState("");
  const destroy = useApiMutation((vars: { code: string }) => api.post<{ version: number }>(`/keystore/versions/${version}/destroy`, vars), {
    invalidate: ["/keystore"],
    onSuccess: () => {
      setCode("");
      setOpen(false);
    },
  });
  const why = retention.keys > 0
    ? `${retention.keys} organization ${retention.keys === 1 ? "key is" : "keys are"} still wrapped by it.`
    : retention.destroyableAfter
      ? `Kept until ${formatDateTime(retention.destroyableAfter)}, in case a backup needs it.`
      : "";
  return (
    <div className="flex flex-col gap-1">
      <div>
        <Button variant="danger-ghost" onClick={() => setOpen(true)} disabled={!retention.destroyable}>
          Destroy version {version}
        </Button>
      </div>
      {!retention.destroyable && why && <span className="text-xs text-muted">{why}</span>}
      <Dialog
        open={open}
        onClose={() => setOpen(false)}
        title={`Destroy key version ${version}?`}
        description="Its key and recovery bundle are removed for good. A backup made while it was in use can no longer be opened by this keystore. It needs a second factor."
      >
        <form
          className="flex flex-col gap-3"
          onSubmit={(e) => {
            e.preventDefault();
            destroy.mutate({ code: code.trim() });
          }}
        >
          <TextField
            label="Recovery code"
            hint="Type the code you saved. Dashes and spaces do not matter."
            value={code}
            onChange={(e) => setCode(e.target.value)}
            error={fieldError(destroy.error, "code")}
            autoComplete="off"
            spellCheck={false}
          />
          <InlineError error={destroy.error} fields={["code"]} />
          <div>
            <Button type="submit" variant="danger" disabled={destroy.isPending || code.trim() === ""}>
              {destroy.isPending ? "Destroying…" : `Destroy version ${version}`}
            </Button>
          </div>
        </form>
      </Dialog>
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
        description="The keystore makes a new key and its recovery bundle. Download the new bundle, or a new recovery file (an older one does not have the new version), then start using the version: from then on it protects new keys, and the older one stays for what it already protects. Your recovery code stays the same."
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

/**
 * Changes how the keystore's key is protected on this server, with no restore: from the security chip to a passphrase,
 * to a new passphrase, and so on. The keystore must be open, and a passphrase keystore is given its current passphrase.
 * The keys are sealed again inside the keystore and are never shown.
 */
function ChangeProtection({ status }: { status: KeystoreStatus }) {
  const [open, setOpen] = useState(false);
  const p = useProtection(status.tpmAvailable === true);
  const [current, setCurrent] = useState("");
  const [problem, setProblem] = useState("");
  const change = useApiMutation(
    (vars: { mode: Mode; passphrase: string; current: string }) => api.post<KeystoreStatus>("/keystore/change-protection", vars),
    {
      invalidate: ["/keystore"],
      onSuccess: () => {
        setOpen(false);
        setCurrent("");
        p.setPassphrase("");
        p.setConfirm("");
      },
    },
  );
  const needsCurrent = status.mode === "passphrase";

  const submit = (e: FormEvent) => {
    e.preventDefault();
    const wrong =
      (needsCurrent && !current && "Enter the passphrase the keystore has now.") ||
      (p.mode === status.mode && p.mode !== "passphrase" && "The key is protected that way already.") ||
      p.problem();
    setProblem(wrong || "");
    if (!wrong) change.mutate({ mode: p.mode, passphrase: p.sent, current: needsCurrent ? current : "" });
  };

  if (!open) {
    return (
      <Button variant="secondary" onClick={() => setOpen(true)}>
        Change how the key is protected
      </Button>
    );
  }
  return (
    <form className="flex flex-col gap-4 border-t border-line pt-4" onSubmit={submit}>
      <h3 className="text-sm font-medium">Change how the keystore's key is protected</h3>
      <p className="text-sm text-muted">
        The keystore seals its keys again under the protection you choose. The recovery code and the recovery file stay the same and
        still restore it. Nothing is shown or sent: the keys stay inside the keystore.
      </p>
      {needsCurrent && (
        <TextField
          type="password"
          label="Current passphrase"
          hint="Proves that you know what protects the keystore now."
          value={current}
          onChange={(e) => setCurrent(e.target.value)}
          error={fieldError(change.error, "current")}
          autoComplete="current-password"
        />
      )}
      <ProtectionFields
        p={p}
        tpmAvailable={status.tpmAvailable === true}
        legend="How the key is protected from now on"
        passphraseError={fieldError(change.error, "passphrase")}
      />
      {problem && <Alert tone="danger">{problem}</Alert>}
      <InlineError error={change.error} fields={["passphrase", "current"]} />
      <div className="flex flex-wrap gap-2">
        <Button type="submit" variant="primary" disabled={change.isPending}>
          {change.isPending ? "Changing…" : "Change the protection"}
        </Button>
        <Button variant="ghost" onClick={() => setOpen(false)}>
          Cancel
        </Button>
      </div>
    </form>
  );
}

/**
 * A partial restore (done at the host: `easyrmm-keystore restore --versions` or `--partial`) leaves some KEK versions
 * out. What they wrapped cannot be read; the organizations it touches are named, with the way to bring them back.
 */
function LostVersions({ status, canSetUp }: { status: KeystoreStatus; canSetUp: boolean }) {
  const [restoring, setRestoring] = useState(false);
  const lost = status.lostVersions ?? [];
  const missing = (status.kekUsage ?? []).filter((u) => u.missing);
  if (lost.length === 0 && missing.length === 0) return null;
  const orgs = [...new Set(missing.flatMap((u) => u.orgs ?? []))];
  const versions = [...new Set([...lost, ...missing.map((u) => u.version)])].sort((a, b) => a - b);
  return (
    <Alert tone="danger" title={`Key version${versions.length > 1 ? "s" : ""} ${versions.map((v) => `v${v}`).join(", ")} not restored`}>
      <p>
        What {versions.length > 1 ? "they" : "it"} protects cannot be read, and recovery key reads are off
        {orgs.length > 0 ? ` for: ${orgs.join(", ")}` : " for the organizations that use it"}. Escrow of new keys is not affected.
      </p>
      <p className="mt-1">
        To bring {versions.length > 1 ? "them" : "it"} back, choose a recovery file that has{" "}
        {versions.length > 1 ? "their bundles" : "its bundle"}. The keystore stays open while it does. If the server is down, run{" "}
        <code>easyrmm-keystore restore --file</code> at the host instead.
      </p>
      {canSetUp && status.state === "unsealed" && status.consoleSetup !== false && (
        <div className="mt-2">
          {restoring ? (
            <RestoreLost onDone={() => setRestoring(false)} onCancel={() => setRestoring(false)} />
          ) : (
            <Button variant="secondary" onClick={() => setRestoring(true)}>
              Restore lost versions…
            </Button>
          )}
        </div>
      )}
    </Alert>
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
      <LostVersions status={status} canSetUp={canSetUp} />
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
                        {status.kekRetention?.find((r) => r.version === v.version) && (
                          <DestroyVersion version={v.version} retention={status.kekRetention.find((r) => r.version === v.version)!} />
                        )}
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
      {canSetUp && status.recoveryVerified && status.versions.length > 0 && (
        <div className="flex flex-wrap gap-2">
          <RecoveryFileLater version={status.primary || status.versions[0]!.version} />
          {status.state === "unsealed" && <NewVersion />}
          {status.state === "unsealed" && status.mode && <ChangeProtection status={status} />}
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
  // A restore that was asked for: on a keystore that was never set up, or one that is set up and cannot open.
  const [restoring, setRestoring] = useState(false);
  const refresh = () => void q.refetch();
  const finished = () => {
    forget();
    setRestoring(false);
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
    } else if (restoring && (st.state === "uninitialised" || st.state === "sealed")) {
      body = (
        <Restore
          tpmAvailable={st.tpmAvailable === true}
          needsFile={st.state === "uninitialised"}
          onDone={finished}
          onCancel={() => setRestoring(false)}
        />
      );
    } else if (st.state === "uninitialised") {
      body = <Choose tpmAvailable={st.tpmAvailable === true} onMade={begin} onRestore={() => setRestoring(true)} />;
    } else if (!st.recoveryVerified) {
      body = <Finish status={st} onDone={finished} />;
    } else if (st.state === "sealed" && st.mode === "passphrase") {
      body = <Unseal status={st} onDone={refresh} onRestore={() => setRestoring(true)} />;
    } else if (st.state === "sealed" && canSetUp) {
      body = (
        <div className="flex flex-col gap-3">
          <Overview status={st} canSetUp={canSetUp} />
          <RestoreOffer onRestore={() => setRestoring(true)}>
            The keystore cannot open its key on this server. The recovery code, or the recovery file, opens it again and
            puts its key under a protection you choose.
          </RestoreOffer>
        </div>
      );
    } else {
      body = <Overview status={st} canSetUp={canSetUp} />;
    }
  }
  return (
    <div className="flex flex-col gap-4">
      <Card title="Keystore">{body}</Card>
      {!setup && q.data && q.data.state !== "unavailable" && q.data.state !== "uninitialised" && q.data.recoveryVerified && (
        <Card title="Recovery keys after a restore">
          <KeystoreEscrowCheck open={q.data.state === "unsealed"} />
        </Card>
      )}
      <Card title="Keystore alerts">
        <KeystoreAlerts canResolve />
      </Card>
    </div>
  );
}
