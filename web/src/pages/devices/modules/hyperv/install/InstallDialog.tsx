import { useEffect, useRef, useState } from "react";
import { Link } from "react-router";
import { ApiError } from "../../../../../api/client";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Badge, Button, InlineError, KeyValueList, SelectField, Spinner, TextField, type Tone } from "../../../../../components/ui";
import { refusalText } from "../refusals";
import type { VmDialogProps } from "../vmRegistry";
import { check, cleanup, probe, useCancelInstall, useInstallOptions, useInstallState, useStartInstall, type Install, type InstallOptions, type Outcome, type Preflight, type Probe } from "./api";

/** The first words of the dialog, and the facts the plan puts before any request: what an install needs, and what it cannot reach. */
export const NEEDS_NETWORK = "Needs a network path from the VM to the EasyRMM server.";
export const OUT_OF_REACH = "Out of reach: Windows 7 and Server 2012, Linux without systemd, ARM, nested virtual machines, machines on a private switch, and any machine with no network path to the server.";

/** What the words of a code say here. A code the console knows is its sentence; the install has its own words for two of them. */
const INSTALL_WORDS: Record<string, string> = {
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
export function stepOf(i: Pick<Install, "state" | "step">): number {
  switch (i.state) {
    case "pending":
    case "preflight":
      return 0;
    case "starting":
      return 1;
    case "installing":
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
 * "Install EasyRMM agent": one dialog, in the plan's order (section 7.1). It says first that the VM needs a network path to the server;
 * it probes with no credential; the person picks the site and types the guest's account; Check runs the preflight; Install (the VM's
 * name typed, step-up) starts it. Closing the dialog does not stop the install: Tasks and this dialog show it.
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
        ) : (
          <Form hostId={device.id} vmId={vm.id} vmName={vm.name} o={options.data} onStarted={setStarted} onClose={onClose} />
        )}
      </div>
    </Dialog>
  );
}

function osText(p: Probe): string {
  if (p.osHint === "windows") return "Windows";
  if (p.osHint === "linux") return "Linux (this release installs in Windows machines only)";
  return "Not known yet (the machine is not answering through its integration services)";
}

function Form({ hostId, vmId, vmName, o, onStarted, onClose }: { hostId: string; vmId: string; vmName: string; o: InstallOptions; onStarted: (id: string) => void; onClose: () => void }) {
  const [probed, setProbed] = useState<Outcome<Probe> | null>(null);
  const [site, setSite] = useState(o.sites[0]?.id ?? "");
  const [address, setAddress] = useState(o.addresses.find((a) => a.default)?.url ?? o.addresses[0]?.url ?? "");
  const [user, setUser] = useState("");
  const [password, setPassword] = useState("");
  const [confirm, setConfirm] = useState("");
  const [checking, setChecking] = useState(false);
  const [checked, setChecked] = useState<{ runId: string; outcome: Outcome<Preflight> } | null>(null);
  const [error, setError] = useState<string | null>(null);
  const abort = useRef<AbortController | null>(null);

  // The probe needs no credential and changes nothing: it runs as the dialog opens.
  useEffect(() => {
    const c = new AbortController();
    probe(hostId, vmId, c.signal)
      .then(setProbed)
      .catch((e: unknown) => {
        if (!c.signal.aborted) setProbed({ data: null, failure: null, lost: failureOf(e) });
      });
    return () => c.abort();
  }, [hostId, vmId]);
  useEffect(() => () => abort.current?.abort(), []);

  const start = useStartInstall(hostId, vmId, (i) => {
    setPassword("");
    onStarted(i.id);
  });
  const green = checked?.outcome.data?.ok === true;
  const hint = probed?.data;
  const linux = hint?.osHint === "linux";
  const ready = site !== "" && address !== "" && user.trim() !== "" && password !== "";
  const doCheck = async () => {
    setError(null);
    setChecked(null);
    setChecking(true);
    abort.current = new AbortController();
    try {
      setChecked(await check(hostId, vmId, address, { guestUser: user.trim(), guestPassword: password }, abort.current.signal));
    } catch (e) {
      setError(failureOf(e));
    } finally {
      setChecking(false);
    }
  };
  const blocked = o.blocked ? installText({ code: o.blocked }) : null;

  if (blocked) {
    return (
      <>
        <Alert tone="warn">{o.linked && o.online ? `${blocked} It is the computer ${o.linked.name}.` : blocked}</Alert>
        <div className="flex justify-end">
          <Button onClick={onClose}>Close</Button>
        </div>
        {o.last && o.last.cleanupOffered && <Leftovers install={o.last} />}
      </>
    );
  }
  return (
    <form
      className="flex flex-col gap-3"
      onSubmit={(e) => {
        e.preventDefault();
        if (green && confirm === `install:${vmName}`) {
          const c = { checkRunId: checked.runId, siteId: site, serverUrl: address, guestUser: user.trim(), guestPassword: password, confirm };
          // The password leaves the form when it is sent: the page never keeps it.
          start.mutate(c);
        }
      }}
    >
      <section aria-label="What the host sees" className="flex flex-col gap-1 rounded-lg border border-line px-3 py-2 text-sm">
        <h3 className="font-medium text-fg">What the host can see</h3>
        {!probed ? (
          <Spinner label="Asking the host…" />
        ) : hint ? (
          <KeyValueList
            narrow
            items={[
              ["System", osText(hint)],
              ["Name", hint.guestName || "Not reported"],
              ["Addresses the host can prove", hint.verifiedAddresses.length ? hint.verifiedAddresses.join(", ") : hint.hostPath ? "None yet" : "None: the host has no network on this machine's switch"],
              ["Addresses the machine reports", hint.addresses.length ? hint.addresses.join(", ") : "None"],
            ]}
          />
        ) : (
          <p className="text-muted">{probed.failure ? installText(probed.failure) : (probed.lost ?? "The host could not read the machine.")}</p>
        )}
        <p className="text-xs text-muted">Everything the machine reports about itself is only a hint. You can correct it.</p>
      </section>
      {linux && <Alert tone="warn">This machine looks like Linux. This release installs the agent in Windows machines only; the Linux install comes with its own release.</Alert>}
      {o.sites.length === 0 ? (
        <Alert tone="warn">You may not enroll computers into any site of this organization, so you cannot install the agent here.</Alert>
      ) : (
        <div className="grid gap-3 sm:grid-cols-2">
          <SelectField label="Site the computer joins" hint="Only sites of this host's organization where you may enroll computers." value={site} onChange={(e) => { setSite(e.target.value); setChecked(null); }}>
            {o.sites.map((s) => (
              <option key={s.id} value={s.id}>
                {s.name}
              </option>
            ))}
          </SelectField>
          {o.addresses.length > 1 ? (
            <SelectField label="Server address the machine uses" hint="The address the machine can reach." value={address} onChange={(e) => { setAddress(e.target.value); setChecked(null); }}>
              {o.addresses.map((a) => (
                <option key={a.url} value={a.url}>
                  {a.url}
                </option>
              ))}
            </SelectField>
          ) : (
            <TextField label="Server address the machine uses" value={address} readOnly />
          )}
          <TextField label="Account inside the machine" hint="A local or cached-domain account with a password that may sign in, such as .\Administrator." value={user} onChange={(e) => { setUser(e.target.value); setChecked(null); }} autoComplete="off" spellCheck={false} required />
          <TextField label="Password" type="password" value={password} onChange={(e) => { setPassword(e.target.value); setChecked(null); }} autoComplete="new-password" required />
        </div>
      )}
      <p className="text-xs text-muted">The account and password are used once, for this install, and are not kept.</p>
      <div className="flex flex-wrap items-center gap-2">
        <Button type="button" onClick={() => void doCheck()} disabled={!ready || checking || linux} loading={checking}>
          Check
        </Button>
        {checking && <span className="text-sm text-muted">Checking the machine… this can take up to a minute.</span>}
      </div>
      {error && <Alert tone="danger">{error}</Alert>}
      {checked && <CheckResult o={checked.outcome} />}
      {green && (
        <TextField label={`Type install:${vmName} to confirm`} value={confirm} onChange={(e) => setConfirm(e.target.value)} autoComplete="off" spellCheck={false} />
      )}
      <InlineError error={start.error} />
      {start.error && <Alert tone="danger">{failureOf(start.error)}</Alert>}
      <div className="flex justify-end gap-2">
        <Button variant="ghost" type="button" onClick={onClose}>
          Cancel
        </Button>
        <Button variant="primary" type="submit" disabled={!green || confirm !== `install:${vmName}` || start.isPending} loading={start.isPending}>
          Install
        </Button>
      </div>
      {o.last && o.last.cleanupOffered && <Leftovers install={o.last} />}
    </form>
  );
}

function CheckResult({ o }: { o: Outcome<Preflight> }) {
  if (o.data?.ok) return <Alert tone="ok" title="The machine is ready">It can reach the server, has no agent, and the host can start the installer in it.</Alert>;
  if (o.data) {
    const where = [o.data.step ? `Step: ${o.data.step.replace(/_/g, " ")}.` : "", o.data.address ? `Address: ${o.data.address}.` : ""].filter(Boolean).join(" ");
    return (
      <Alert tone="danger" title="The check failed. Install stays off.">
        {installText({ code: o.data.code ?? "" }) || "The machine is not ready."} {where}
      </Alert>
    );
  }
  if (o.failure) return <Alert tone="danger">{installText(o.failure)}</Alert>;
  return <Alert tone="danger">{o.lost ?? "The host did not answer."}</Alert>;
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
  const [confirm, setConfirm] = useState("");
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<{ tone: "ok" | "danger"; text: string } | null>(null);
  const run = async () => {
    setBusy(true);
    setMessage(null);
    try {
      const out = await cleanup(install.id, { guestUser: user.trim(), guestPassword: password }, confirm);
      setPassword("");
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
      <p className="text-xs text-muted">The machine may hold a folder, two tasks and a progress note of this install. A timer in the machine removes them within two hours; Clean up does it now. It never touches a working agent.</p>
      {!open ? (
        <div>
          <Button onClick={() => setOpen(true)}>Clean up…</Button>
        </div>
      ) : (
        <div className="grid gap-2 sm:grid-cols-2">
          <TextField label="Account inside the machine" value={user} onChange={(e) => setUser(e.target.value)} autoComplete="off" spellCheck={false} />
          <TextField label="Password" type="password" value={password} onChange={(e) => setPassword(e.target.value)} autoComplete="new-password" />
          <TextField label={`Type cleanup:${name} to confirm`} value={confirm} onChange={(e) => setConfirm(e.target.value)} autoComplete="off" spellCheck={false} className="sm:col-span-2" />
          <div className="sm:col-span-2">
            <Button variant="danger" onClick={() => void run()} loading={busy} disabled={busy || user.trim() === "" || password === "" || confirm !== `cleanup:${name}`}>
              Clean up
            </Button>
          </div>
        </div>
      )}
      {message && <Alert tone={message.tone}>{message.text}</Alert>}
    </section>
  );
}
