import { useEffect, useRef, useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { Link } from "react-router";
import { adAccountName, SEALED_AD_TEXT, useAdAccountFor, type AdAccountUse } from "../../../../../api/adAccount";
import { ApiError } from "../../../../../api/client";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Badge, Button, InlineError, KeyValueList, Mono, SelectField, Spinner, TextareaField, TextField, type Tone } from "../../../../../components/ui";
import { refusalText } from "../refusals";
import type { VmDialogProps } from "../vmRegistry";
import { cleanup, encodeKey, useCancelInstall, useInstallOptions, useInstallState, type Install, type InstallOptions } from "./api";
import { PHASES, runInstall, stepText, type Cache, type Failure, type Inputs, type Need, type Os, type Phase, type Stop } from "./autoInstall";

/** The first words of the dialog, and the facts the plan puts before any request: what an install needs, and what it cannot reach. */
export const NEEDS_NETWORK = "Needs a network path from the VM to the EasyRMM server.";
export const OUT_OF_REACH = "Out of reach: Windows 7 and Server 2012, Linux without systemd, ARM, nested virtual machines, machines on a private switch, and any machine with no network path to the server.";

/** What the words of a code say here. A code the console knows is its sentence; the install has its own words for two of them. */
const INSTALL_WORDS: Record<string, string> = {
  account_needed: "No saved account applies to this virtual machine. Enter an account of the machine once.",
  already_installed: "This virtual machine already has an EasyRMM agent.",
  already_running: "An install is already running for this virtual machine. Follow it here.",
  check_needed: "Check the virtual machine first. A check is good for five minutes.",
  not_cancelable: "This install has enrolled or ended, so there is nothing to cancel.",
  cleanup_not_offered: "There is nothing to clean up for this install.",
  setup_timeout: "The installer did not start in time. Use Clean up to remove anything it left, then try again.",
  enrollment_failed: "The installer ran, but the agent did not enroll in time. The token was revoked. Use Clean up, then try again.",
  guest_stopped: "The virtual machine stopped during the install. Start it, then use Clean up.",
};

/** One plain sentence for a refusal code: the install's own words, the console's table, or what the server said. */
export function installText(f: { code: string; message?: string }): string {
  return INSTALL_WORDS[f.code] ?? refusalText({ code: f.code, message: f.message ?? "" });
}

function failureOf(e: unknown): string {
  if (e instanceof ApiError) {
    if (e.code === "step_up_required") return "Confirm with your second factor, then press Install again.";
    if (e.status === 403 || e.status === 404) return "You are not allowed to install an agent in this virtual machine, or it is not on this host any more.";
    return installText({ code: e.code, message: e.message });
  }
  return "That did not work. Check that you are online and try again.";
}

/** The steps the dialog shows, in order. The state and the guest's own progress say which one the install is at. */
export const STEPS = ["Checking", "Starting the installer in the VM", "Installing", "Waiting for the agent to enroll", "Done"] as const;

/** Which step an install is at, from its state and the guest's progress. */
export function stepOf(i: Pick<Install, "state" | "step"> & { os?: Install["os"] }): number {
  switch (i.state) {
    case "pending":
    case "preflight":
      return 0;
    case "starting":
      return 1;
    case "installing":
      // A Linux machine tells no progress: once the host started the installer's unit, it is installing.
      if (i.os === "linux") return i.step === "installed" ? 3 : 2;
      return i.step === "installed" ? 3 : i.step && !["start", "folder", "cleanup_task", "script", "install_task", "token"].includes(i.step) ? 2 : 1;
    case "enrolled":
    case "enrolled_waiting_approval":
      return 3;
    default:
      return 4;
  }
}

const stateTone = (s: Install["state"]): Tone => (s === "done" ? "ok" : s === "failed" ? "danger" : s === "canceled" || s === "enrolled_unverified" ? "warn" : "info");

/**
 * "Install EasyRMM agent": one action. The dialog opens and runs (autoInstall.ts): the host reads the machine, the host's agent tries the
 * server's addresses from inside it until one is reachable, and the install starts from that green check, with the saved account and into the
 * host's site. The person is asked only for what no saved value gives. A failure says which step failed, which address was tried and the one fix.
 * Closing the dialog does not stop the install: Tasks and this dialog show it.
 */
export function InstallDialog({ device, vm, onClose }: VmDialogProps) {
  const options = useInstallOptions(device.id, vm.id);
  const [started, setStarted] = useState<string | null>(null);
  const openId = started ?? options.data?.open?.id ?? null;
  return (
    <Dialog open onClose={onClose} title={`Install EasyRMM agent in ${vm.name}`} description={`Virtual machine on ${device.name}`} size="lg">
      <div className="flex flex-col gap-3">
        <Alert tone="info" title={NEEDS_NETWORK}>
          {OUT_OF_REACH}
        </Alert>
        {options.isPending ? (
          <Spinner label="Looking at the virtual machine…" />
        ) : options.isError ? (
          <InlineError error={options.error} />
        ) : openId ? (
          <Progress key={openId} id={openId} vmName={vm.name} onClose={onClose} />
        ) : options.data.blocked ? (
          <Blocked o={options.data} onClose={onClose} />
        ) : (
          <Auto hostId={device.id} vmId={vm.id} o={options.data} onStarted={setStarted} onClose={onClose} />
        )}
      </div>
    </Dialog>
  );
}

function Blocked({ o, onClose }: { o: InstallOptions; onClose: () => void }) {
  const text = installText({ code: o.blocked ?? "" });
  return (
    <>
      <Alert tone="warn">{o.linked && o.online ? `${text} It is the computer ${o.linked.name}.` : text}</Alert>
      <div className="flex justify-end">
        <Button onClick={onClose}>Close</Button>
      </div>
      {o.last && o.last.cleanupOffered && <Leftovers install={o.last} />}
    </>
  );
}

/** The run: its steps while it works, the one question when it needs an answer, or the failure with its fix. */
function Auto({ hostId, vmId, o, onStarted, onClose }: { hostId: string; vmId: string; o: InstallOptions; onStarted: (id: string) => void; onClose: () => void }) {
  const client = useQueryClient();
  const [inputs, setInputs] = useState<Inputs>({});
  const [phase, setPhase] = useState<Phase>(0);
  const [stop, setStop] = useState<Stop | null>(null);
  const [attempt, setAttempt] = useState(0);
  const cache = useRef<Cache>({ keys: {} });
  const addresses = o.addresses.map((a) => a.url);

  useEffect(() => {
    const c = new AbortController();
    setStop(null);
    setPhase(0);
    runInstall({ hostId, vmId, addresses, inputs, cache: cache.current, signal: c.signal, onPhase: setPhase })
      .then((s) => {
        if (c.signal.aborted) return;
        if (s.kind === "started") {
          // The password leaves the page when the install starts: nothing here keeps it.
          setInputs({});
          void client.invalidateQueries({ queryKey: ["/hyperv"] });
          onStarted(s.install.id);
        } else setStop(s);
      })
      .catch((e: unknown) => {
        if (!c.signal.aborted) setStop({ kind: "failed", failure: { step: "", addresses: [], code: "network", message: e instanceof Error ? e.message : "That did not work." } });
      });
    return () => c.abort();
    // The run starts again when the person answers (inputs) or asks for another try (attempt), and not when the server's addresses are read again.
  }, [hostId, vmId, inputs, attempt]);

  return (
    <div className="flex flex-col gap-3">
      <ol className="flex flex-col gap-1 text-sm" aria-label="Steps of the check">
        {PHASES.map((p, i) => {
          const done = i < phase;
          const now = !stop && i === phase;
          const bad = stop?.kind === "failed" && i === phase;
          return (
            <li key={p} className={bad ? "text-danger" : done ? "text-fg" : now ? "font-medium text-fg" : "text-muted"} aria-current={now ? "step" : undefined}>
              {done ? "Done: " : now ? "Now: " : bad ? "Stopped: " : ""}
              {p}
            </li>
          );
        })}
      </ol>
      {!stop && <Spinner label={`${PHASES[phase]}… this can take up to a minute.`} />}
      {stop?.kind === "need" && <Question hostId={hostId} need={stop.need} inputs={inputs} onAnswer={setInputs} onClose={onClose} />}
      {stop?.kind === "failed" && <FailedRun f={stop.failure} onRetry={() => setAttempt((n) => n + 1)} onClose={onClose} />}
      {o.last && o.last.cleanupOffered && <Leftovers install={o.last} />}
    </div>
  );
}

/** One plain statement of a failure: the step, the address that was tried, and the one fix. */
export function FailedRun({ f, onRetry, onClose }: { f: Failure; onRetry: () => void; onClose: () => void }) {
  const tried = f.addresses.length ? f.addresses.join(", ") : null;
  return (
    <div className="flex flex-col gap-2">
      <Alert tone="danger" title={`The install stopped at: ${stepText(f.step)}`}>
        <ul className="flex flex-col gap-1">
          {tried && <li>{f.addresses.length > 1 ? "Server addresses tried: " : "Server address tried: "}<Mono>{tried}</Mono></li>}
          {f.address && <li>The machine tried to reach: <Mono>{f.address}</Mono></li>}
          <li>What to do: {f.message}</li>
        </ul>
      </Alert>
      <p className="text-xs text-muted">Nothing was written in the machine, and no token was made. The failed check is on the audit log.</p>
      <div className="flex justify-end gap-2">
        <Button variant="ghost" onClick={onClose}>
          Close
        </Button>
        <Button variant="primary" onClick={onRetry}>
          Try again
        </Button>
      </div>
    </div>
  );
}

/** The one question: only the fields that nothing saved answers. The answer starts the run again. */
function Question({ hostId, need, inputs, onAnswer, onClose }: { hostId: string; need: Need; inputs: Inputs; onAnswer: (i: Inputs) => void; onClose: () => void }) {
  const stored = useAdAccountFor(need.account ? hostId : null);
  const [useAd, setUseAd] = useState(inputs.useAd ?? false);
  const [os, setOs] = useState<Os>("windows");
  const [user, setUser] = useState(inputs.user ?? "");
  const [password, setPassword] = useState("");
  const [keyed, setKeyed] = useState(false);
  const [privateKey, setPrivateKey] = useState("");
  const [passphrase, setPassphrase] = useState("");
  const [sudo, setSudo] = useState("");
  const [address, setAddress] = useState("");
  const [ticked, setTicked] = useState(false);
  const linux = need.linux === true || (need.os === true && os === "linux");
  const ad = !linux && stored.data?.applies ? stored.data : null;
  const adChosen = useAd && ad !== null;
  const ok =
    (!need.address || address.trim() !== "") &&
    (!need.hostKey || ticked) &&
    (!need.account || adChosen || (user.trim() !== "" && (password !== "" || (keyed && privateKey.trim() !== ""))));
  return (
    <form
      className="flex flex-col gap-3"
      aria-label="One more thing"
      onSubmit={(e) => {
        e.preventDefault();
        if (!ok) return;
        onAnswer({
          ...inputs,
          ...(need.os ? { os } : {}),
          ...(need.address ? { sshAddress: address.trim() } : {}),
          ...(need.hostKey ? { trustedKey: need.hostKey.hostKey } : {}),
          ...(need.account
            ? adChosen
              ? { useAd: true, user: "", password: "" }
              : { useAd: false, user: user.trim(), password, ...(keyed ? { privateKey, passphrase } : {}), ...(linux && sudo !== "" ? { sudo } : {}) }
            : {}),
        });
      }}
    >
      {need.os && (
        <SelectField label="System inside the machine" hint="The machine did not say which it is." value={os} onChange={(e) => setOs(e.target.value as Os)}>
          <option value="windows">Windows</option>
          <option value="linux">Linux</option>
        </SelectField>
      )}
      {need.address && (
        <TextField label="Machine address (SSH)" hint="Numbers only. The host proves the address belongs to this machine." value={address} onChange={(e) => setAddress(e.target.value)} autoComplete="off" spellCheck={false} required />
      )}
      {need.hostKey && (
        <section aria-label="The machine's SSH key" className="flex flex-col gap-2 rounded-lg border border-line px-3 py-2 text-sm">
          <KeyValueList
            narrow
            items={[
              ["Address", `${need.hostKey.address}:${need.hostKey.port}`],
              ["SSH key (SHA-256)", <Mono key="k">{need.hostKey.hostKey}</Mono>],
              ["Software", need.hostKey.banner || "Not reported"],
            ]}
          />
          <p className="text-xs text-muted">
            This key came over the network, so it proves nothing yet. Compare it with the machine's own: open its console and run <Mono>ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub</Mono>. Your password is sent only to a machine that shows this key.
          </p>
          <label className="flex items-center gap-2">
            <input type="checkbox" checked={ticked} onChange={(e) => setTicked(e.target.checked)} />I checked this fingerprint
          </label>
        </section>
      )}
      {need.account && (
        <>
          <Alert tone="info">No saved account applies to this machine. Enter one of its accounts. It is used for this install and not kept.</Alert>
          {ad && <UseAdAccount account={ad} checked={useAd} onChange={setUseAd} />}
          {!adChosen && <div className="grid gap-3 sm:grid-cols-2">
            <TextField
              label="Account inside the machine"
              hint={linux ? "A user that may log in over SSH, such as root or an account with sudo." : "A local or cached-domain account with a password that may sign in, such as .\\Administrator."}
              value={user}
              onChange={(e) => setUser(e.target.value)}
              autoComplete="off"
              spellCheck={false}
              required
            />
            <TextField label="Password" hint={keyed ? "Only if the machine asks for it too." : undefined} type="password" value={password} onChange={(e) => setPassword(e.target.value)} autoComplete="new-password" required={!keyed} />
          </div>}
          {linux && (
            <>
              <label className="flex items-center gap-2 text-sm">
                <input type="checkbox" checked={keyed} onChange={(e) => setKeyed(e.target.checked)} />Log in with a private key instead
              </label>
              {keyed && (
                <div className="grid gap-3">
                  <TextareaField label="Private key" hint="Paste the whole key, starting with -----BEGIN." value={privateKey} onChange={(e) => setPrivateKey(e.target.value)} rows={4} spellCheck={false} autoComplete="off" className="font-mono" />
                  <TextField label="Passphrase of the key" hint="Only if the key is encrypted." type="password" value={passphrase} onChange={(e) => setPassphrase(e.target.value)} autoComplete="new-password" />
                </div>
              )}
              <TextField label="Sudo password" hint="Needed when the account is not root. Leave empty to use the login password." type="password" value={sudo} onChange={(e) => setSudo(e.target.value)} autoComplete="new-password" />
            </>
          )}
        </>
      )}
      <div className="flex justify-end gap-2">
        <Button variant="ghost" type="button" onClick={onClose}>
          Cancel
        </Button>
        <Button variant="primary" type="submit" disabled={!ok || (adChosen && !ad.ready)}>
          Install
        </Button>
      </div>
    </form>
  );
}

/** The choice of the stored Active Directory account, for a domain-joined Windows machine. */
function UseAdAccount({ account, checked, onChange }: { account: AdAccountUse; checked: boolean; onChange: (v: boolean) => void }) {
  return (
    <div className="flex flex-col gap-2 text-sm">
      <label className="flex items-start gap-2">
        <input type="checkbox" className="mt-0.5 size-4 accent-accent" checked={checked} onChange={(e) => onChange(e.target.checked)} />
        <span>
          Use the Active Directory account: {adAccountName(account)}
          <span className="block text-xs text-muted">For a machine joined to the domain. The password is sent to this host, which signs in to the machine with it.</span>
        </span>
      </label>
      {checked && !account.ready && <Alert tone="warn">{SEALED_AD_TEXT}</Alert>}
    </div>
  );
}

/** Follows an install: its steps, what went wrong, and what to do next. Closing the dialog does not stop it. */
function Progress({ id, vmName, onClose }: { id: string; vmName: string; onClose: () => void }) {
  const state = useInstallState(id);
  const cancel = useCancelInstall(() => undefined);
  const x = state.data;
  if (state.isPending) return <Spinner label="Reading the install…" />;
  if (state.isError || !x) return <InlineError error={state.error} />;
  const at = stepOf(x);
  const failed = x.state === "failed" || x.state === "canceled";
  return (
    <div className="flex flex-col gap-3">
      <div className="flex items-center gap-2 text-sm">
        <Badge tone={stateTone(x.state)}>{x.state.replace(/_/g, " ")}</Badge>
        {x.open && <span className="text-muted">You can close this window. The install goes on, and Tasks shows it.</span>}
      </div>
      <ol className="flex flex-col gap-1 text-sm" aria-label="Steps of the install">
        {STEPS.map((s, i) => (
          <li key={s} className={i < at || x.state === "done" ? "text-fg" : i === at && !failed ? "font-medium text-fg" : "text-muted"} aria-current={i === at && x.open ? "step" : undefined}>
            {i < at || x.state === "done" ? "Done: " : i === at && x.open ? "Now: " : ""}
            {s}
          </li>
        ))}
      </ol>
      {x.open && !x.progressKnown && x.state === "installing" && <p className="text-xs text-muted">Progress inside the machine is not available. The install is judged by the agent enrolling, within ten minutes.</p>}
      {x.state === "failed" && <Alert tone="danger" title="The install failed">{installText({ code: x.failureCode ?? "install_failed" })}</Alert>}
      {x.state === "canceled" && <Alert tone="warn">The install was canceled. The token was revoked, and the machine removes what was written within two hours.</Alert>}
      {(x.state === "enrolled" || x.state === "done") && <Enrolled x={x} />}
      {x.state === "enrolled_unverified" && (
        <Alert tone="warn" title="Needs a check">
          {installText({ code: "enrolled_unverified" })}
          {x.device && (
            <>
              {" "}
              The computer is{" "}
              <Link to={`/devices/${x.device.id}`} className="font-medium text-accent hover:underline">
                {x.device.name}
              </Link>
              . Decide in <em>EasyRMM device</em> in the machine's menu.
            </>
          )}
        </Alert>
      )}
      <InlineError error={cancel.error} />
      <div className="flex justify-end gap-2">
        {x.state === "installing" || x.state === "starting" || x.state === "pending" ? (
          <Button variant="danger-ghost" onClick={() => cancel.mutate(x.id)} loading={cancel.isPending}>
            Cancel install
          </Button>
        ) : null}
        <Button onClick={onClose}>Close</Button>
      </div>
      {x.cleanupOffered && <Leftovers install={x} vmName={vmName} />}
    </div>
  );
}

function Enrolled({ x }: { x: Install }) {
  const confirmed = x.linkEvidence === "install_token_confirmed";
  return (
    <Alert tone="ok" title={x.state === "done" ? "The agent is installed" : "The agent enrolled"}>
      {x.device ? (
        <>
          The computer is{" "}
          <Link to={`/devices/${x.device.id}`} className="font-medium text-accent hover:underline">
            {x.device.name}
          </Link>
          .{" "}
        </>
      ) : null}
      {confirmed ? "It is linked to this machine, and its serial number or adapters match." : "It is linked to this machine because it enrolled with this install's token. The link needs a check until its serial number or adapters match."}
    </Alert>
  );
}

/** Clean up: removes only this install's leftovers from the machine, with the account typed again. Never a working agent. */
function Leftovers({ install, vmName }: { install: Install; vmName?: string }) {
  const name = vmName ?? install.vmName;
  const [open, setOpen] = useState(false);
  const [user, setUser] = useState("");
  const [password, setPassword] = useState("");
  const [sudo, setSudo] = useState("");
  const [privateKey, setPrivateKey] = useState("");
  const [confirm, setConfirm] = useState("");
  const [busy, setBusy] = useState(false);
  const linux = install.os === "linux";
  const stored = useAdAccountFor(open && !linux ? install.hostId : null);
  const [useAd, setUseAd] = useState(false);
  const ad = !linux && stored.data?.applies ? stored.data : null;
  const adChosen = useAd && ad !== null;
  const [message, setMessage] = useState<{ tone: "ok" | "danger"; text: string } | null>(null);
  const run = async () => {
    setBusy(true);
    setMessage(null);
    try {
      const out = await cleanup(
        install.id,
        adChosen
          ? { useAdAccount: true }
          : { guestUser: user.trim(), guestPassword: password, ...(linux && sudo !== "" ? { sudoPassword: sudo } : {}), ...(linux && privateKey.trim() !== "" ? { sshPrivateKey: encodeKey(privateKey) } : {}) },
        confirm,
      );
      setPassword("");
      setSudo("");
      setPrivateKey("");
      if (out.data?.ok) setMessage({ tone: "ok", text: "Cleaned up. Only what this install made was removed." });
      else setMessage({ tone: "danger", text: out.failure ? installText(out.failure) : (out.lost ?? "The host did not answer.") });
    } catch (e) {
      setMessage({ tone: "danger", text: failureOf(e) });
    } finally {
      setBusy(false);
    }
  };
  return (
    <section aria-label="Clean up" className="flex flex-col gap-2 border-t border-line pt-3">
      <h3 className="text-sm font-medium text-fg">Leftovers of the install</h3>
      <p className="text-xs text-muted">
        {linux
          ? "The machine may hold a script, a token file and a timer of this install, in its temporary run folder. The timer removes them within 35 minutes; Clean up does it now, over SSH to the same machine and the same key. It never touches a working agent."
          : "The machine may hold a folder, two tasks and a progress note of this install. A timer in the machine removes them within two hours; Clean up does it now. It never touches a working agent."}
      </p>
      {!open ? (
        <div>
          <Button onClick={() => setOpen(true)}>Clean up…</Button>
        </div>
      ) : (
        <div className="grid gap-2 sm:grid-cols-2">
          {ad && (
            <div className="sm:col-span-2">
              <UseAdAccount account={ad} checked={useAd} onChange={setUseAd} />
            </div>
          )}
          {!adChosen && (
            <>
              <TextField label="Account inside the machine" value={user} onChange={(e) => setUser(e.target.value)} autoComplete="off" spellCheck={false} />
              <TextField label="Password" type="password" value={password} onChange={(e) => setPassword(e.target.value)} autoComplete="new-password" />
            </>
          )}
          {linux && <TextField label="Sudo password" hint="Leave empty to use the login password." type="password" value={sudo} onChange={(e) => setSudo(e.target.value)} autoComplete="new-password" />}
          {linux && <TextareaField label="Private key (instead of a password)" value={privateKey} onChange={(e) => setPrivateKey(e.target.value)} rows={3} spellCheck={false} autoComplete="off" className="font-mono sm:col-span-2" />}
          <TextField label={`Type cleanup:${name} to confirm`} value={confirm} onChange={(e) => setConfirm(e.target.value)} autoComplete="off" spellCheck={false} className="sm:col-span-2" />
          <div className="sm:col-span-2">
            <Button variant="danger" onClick={() => void run()} loading={busy} disabled={busy || (!adChosen && (user.trim() === "" || (password === "" && privateKey.trim() === ""))) || (adChosen && !ad.ready) || confirm !== `cleanup:${name}`}>
              Clean up
            </Button>
          </div>
        </div>
      )}
      {message && <Alert tone={message.tone}>{message.text}</Alert>}
    </section>
  );
}
