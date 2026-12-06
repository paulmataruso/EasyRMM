import { useEffect, useMemo, useState } from "react";
import { useFwLibrary, type FwLibraryEntry, type FwPlatform } from "../../../api/fwLibrary";
import { ApiError } from "../../../api/client";
import {
  useMyAddress,
  usePolicyApply,
  usePolicyPorts,
  usePolicyPreview,
  usePolicyState,
  usePolicyUndo,
  type PolicyFrom,
  type PolicyPreview,
} from "../../../api/fwPolicy";
import type { Device } from "../../../api/types";
import { Dialog } from "../../Dialog";
import { RevertBanner } from "../../RevertBanner";
import { Alert, Badge, Button, InlineError, SelectField, Spinner, TextField } from "../../ui";
import { portUnknown } from "../LibraryPicker";
import { AddressChips } from "../AddressChips";
import {
  BLANK_FORM,
  PROFILES,
  VIRTUAL_ACK,
  accessService,
  blockText,
  bridgeNames,
  buildSpec,
  formProblems,
  initialServices,
  offered,
  refusalText,
  splitList,
  type ExtraPortRow,
  type WizardForm,
} from "./policy";

const STEPS = ["Policy", "Services", "Networks", "Existing rules", "Review"] as const;
const PREVIEW_WAIT_MS = 90_000;

const FROM_CHOICES: { value: PolicyFrom; label: string }[] = [
  { value: "any", label: "Anywhere" },
  { value: "local", label: "Local networks" },
  { value: "management", label: "Management networks" },
  { value: "custom", label: "Typed addresses" },
];

/** A refusal from the server or the computer, in plain words. */
export function Refusal({ error }: { error: unknown }) {
  if (!error) return null;
  const code = error instanceof ApiError ? error.code : "";
  const message = error instanceof Error ? error.message : "";
  const r = refusalText(code, message);
  return (
    <Alert tone="danger" title={r.title} className="mt-3">
      <span data-testid={`refusal-${code || "other"}`}>{r.text}</span>
    </Alert>
  );
}

function Stepper({ step }: { step: number }) {
  return (
    <ol className="mb-4 flex flex-wrap items-center gap-2" aria-label="Steps">
      {STEPS.map((name, i) => (
        <li key={name} aria-current={i === step ? "step" : undefined}>
          <Badge tone={i === step ? "accent" : i < step ? "ok" : "neutral"}>
            {i + 1}. {name}
          </Badge>
        </li>
      ))}
    </ol>
  );
}

/**
 * The inbound firewall policy wizard (ADR-0101): block new inbound connections, keep return traffic, allow the picked
 * services on the computer's own ports, fully allow some networks. It previews what the computer will change before
 * anything is applied; existing allow rules stay (each can be turned off, never deleted); applying needs a second
 * factor and the computer's name, and the change goes back by itself unless it is kept.
 */
export function FirewallPolicyWizard({ open, onClose, device }: { open: boolean; onClose: () => void; device: Device }) {
  const platform: FwPlatform = device.platform === "windows" ? "windows" : "linux";
  const lib = useFwLibrary(platform);
  const entries = useMemo(() => offered(lib.data?.items ?? [], platform), [lib.data, platform]);
  const ports = usePolicyPorts(device.id, open);
  const me = useMyAddress(open);
  const [form, setForm] = useState<WizardForm>(BLANK_FORM);
  const [seeded, setSeeded] = useState(false);
  const [step, setStep] = useState(0);
  const [wait, setWait] = useState<{ opId: string; specSha: string; at: number } | null>(null);
  const [timedOut, setTimedOut] = useState(false);
  const [typed, setTyped] = useState("");
  const [applied, setApplied] = useState(false);
  const [undone, setUndone] = useState(false);
  const [typedUndo, setTypedUndo] = useState("");
  const preview = usePolicyPreview(device.id);
  const apply = usePolicyApply(device.id);
  const undo = usePolicyUndo(device.id);
  const state = usePolicyState(device.id, open, open && wait !== null);

  const latestPreview: PolicyPreview | null = useMemo(() => state.data?.recent.find((c) => c.preview)?.preview ?? null, [state.data]);
  const answered = wait ? state.data?.recent.find((c) => c.id === wait.opId && c.preview !== null) : undefined;
  const current: PolicyPreview | null = answered?.preview ?? null;
  const pending = wait !== null && !answered && !timedOut;

  // Start values, once the library and the computer's ports are known.
  useEffect(() => {
    if (!open || seeded || !lib.data || !ports.data) return;
    setForm((f) => ({ ...f, services: initialServices(entries, platform, ports.data, latestPreview?.listening) }));
    setSeeded(true);
  }, [open, seeded, lib.data, ports.data, entries, platform, latestPreview]);

  useEffect(() => {
    if (!wait || answered) return;
    const t = setTimeout(() => setTimedOut(true), Math.max(0, wait.at + PREVIEW_WAIT_MS - Date.now()));
    return () => clearTimeout(t);
  }, [wait, answered]);

  const set = <K extends keyof WizardForm>(k: K, v: WizardForm[K]) => setForm((f) => ({ ...f, [k]: v }));
  const setService = (id: string, patch: Partial<WizardForm["services"][string]>) =>
    setForm((f) => ({ ...f, services: { ...f.services, [id]: { on: false, from: "any", addresses: "", ...f.services[id], ...patch } } }));
  const toggle = (key: "disabled" | "acknowledged" | "profiles", id: string, on: boolean) =>
    setForm((f) => ({ ...f, [key]: on ? [...f[key], id] : f[key].filter((x) => x !== id) }));

  const problems = formProblems(form, platform, ports.data, entries);
  const sessions = current?.sessions ?? [];
  const unparsed = current?.unparsed ?? [];
  const bridges = bridgeNames(current);
  const stale = !!answered && !!wait && answered.specSha !== wait.specSha;
  const blockers = current
    ? [
        ...(current.refusals ?? []).map((r) => refusalText(r.code, r.message)),
        ...sessions.filter((s) => !s.covered).map(() => refusalText("would_cut_session", "")),
        ...(unparsed.some((u) => !form.acknowledged.includes(u.id)) ? [refusalText("unacknowledged_rules", "")] : []),
        ...(!form.virtualNetworks && bridges.length > 0 && !form.acknowledged.includes(VIRTUAL_ACK) ? [refusalText("virtual_networks", "")] : []),
        ...(stale ? [refusalText("spec_changed", "")] : []),
      ]
    : [];
  const uniqueBlockers = blockers.filter((b, i) => blockers.findIndex((x) => x.title === b.title) === i);

  function runPreview(next: number) {
    const opId = crypto.randomUUID();
    setTimedOut(false);
    setWait(null);
    preview.mutate(buildSpec(form, opId, platform), {
      onSuccess: (p) => {
        setWait({ opId: p.opId, specSha: p.specSha, at: Date.now() });
        setStep(next);
      },
    });
  }

  function goNext() {
    if (step === 2) runPreview(3);
    else if (step === 3) runPreview(4);
    else setStep(step + 1);
  }

  const nameOk = typed.trim().toLowerCase() === device.name.toLowerCase();
  const canApply = !!current && !pending && blockers.length === 0 && nameOk && !apply.isPending;
  const accessId = accessService(platform);

  function close() {
    setStep(0);
    setWait(null);
    setTyped("");
    setApplied(false);
    setUndone(false);
    setTypedUndo("");
    undo.reset();
    setSeeded(false);
    setForm(BLANK_FORM);
    preview.reset();
    apply.reset();
    onClose();
  }

  const inPlace = state.data?.current && !state.data.open ? state.data.current : null;
  const undoNameOk = typedUndo.trim().toLowerCase() === device.name.toLowerCase();

  const footer = applied || undone ? (
    <Button variant="primary" onClick={close}>
      Close
    </Button>
  ) : (
    <>
      <Button onClick={close}>Cancel</Button>
      {step > 0 && (
        <Button onClick={() => setStep(step - 1)} disabled={preview.isPending || apply.isPending}>
          Back
        </Button>
      )}
      {step < 4 ? (
        <Button variant="primary" onClick={goNext} loading={preview.isPending} disabled={(step <= 2 && problems.length > 0) || (step === 3 && pending)}>
          {step === 2 || step === 3 ? "Preview" : "Next"}
        </Button>
      ) : (
        <Button variant="danger" loading={apply.isPending} disabled={!canApply} onClick={() => current && wait && apply.mutate({ opId: wait.opId, specSha: wait.specSha, confirm: typed }, { onSuccess: () => setApplied(true) })}>
          Apply the policy
        </Button>
      )}
    </>
  );

  return (
    <Dialog
      open={open}
      onClose={close}
      size="lg"
      title="Firewall policy wizard"
      description={`A sane default inbound policy for ${device.name}. Nothing changes until you apply, and the change goes back by itself unless you keep it.`}
      footer={footer}
    >
      {undone ? (
        <div className="flex flex-col gap-3">
          <Alert tone="ok" title="The policy is being taken away">
            The computer arms the change first, then removes the rules the policy added. Test your connection from where you usually connect, then keep the change below, or it goes back by itself.
          </Alert>
          <RevertBanner deviceId={device.id} />
        </div>
      ) : applied ? (
        <div className="flex flex-col gap-3">
          <Alert tone="ok" title="The policy is being applied">
            The computer arms the change first, then applies it. Test your connection from where you usually connect, then keep the change below, or it goes back by itself.
          </Alert>
          <RevertBanner deviceId={device.id} />
        </div>
      ) : (
        <>
          {inPlace && (
            <Alert tone="info" title="A firewall policy from EasyRMM is in place on this computer" className="mb-3">
              <div className="flex flex-col gap-2" data-testid="policy-in-place">
                <p>
                  It was applied {inPlace.keptAt ? `on ${new Date(inPlace.keptAt).toLocaleString()}` : "earlier"}. Taking it away removes the rules it added and turns back what it changed, as far as that is still as the policy left it. It goes
                  back by itself unless you keep that change too.
                </p>
                <div className="flex flex-wrap items-end gap-2">
                  <TextField label={`Type ${device.name} to take it away`} value={typedUndo} onChange={(e) => setTypedUndo(e.target.value)} autoComplete="off" />
                  <Button variant="danger" loading={undo.isPending} disabled={!undoNameOk || undo.isPending} onClick={() => undo.mutate({ confirm: typedUndo }, { onSuccess: () => setUndone(true) })}>
                    Take the policy away
                  </Button>
                </div>
                <InlineError error={undo.error} />
              </div>
            </Alert>
          )}
          <Stepper step={step} />
          {(lib.isPending || ports.isPending) && <Spinner />}
          {ports.isError && <InlineError error={ports.error} />}
          {step === 0 && (
            <div className="flex flex-col gap-4">
              <div>
                <p className="text-sm font-medium">1. Default inbound action</p>
                <p className="mt-0.5 text-sm text-muted">Block. New inbound connections are refused unless a rule below allows them. Outbound and forwarded traffic is never touched.</p>
              </div>
              <div>
                <p className="text-sm font-medium">2. Allow return traffic</p>
                <p className="mt-0.5 text-sm text-muted">Yes, and it cannot be turned off: answers to what this computer started, DHCP replies and the network's own housekeeping must keep working.</p>
              </div>
              {platform === "windows" && (
                <fieldset>
                  <legend className="text-sm font-medium">Network profiles</legend>
                  <div className="mt-1 flex flex-wrap gap-4 text-sm">
                    {PROFILES.map((p) => (
                      <label key={p} className="inline-flex items-center gap-1.5">
                        <input type="checkbox" className="size-4 accent-accent" checked={form.profiles.includes(p)} onChange={(e) => toggle("profiles", p, e.target.checked)} /> {p}
                      </label>
                    ))}
                  </div>
                </fieldset>
              )}
              <SelectField label="Ping (ICMP echo)" value={form.icmpEcho} onChange={(e) => set("icmpEcho", e.target.value as WizardForm["icmpEcho"])}>
                <option value="any">Allow from anywhere</option>
                <option value="management">Allow from management networks only</option>
                <option value="block">Block</option>
              </SelectField>
              <TextField label="Keep-or-revert window (minutes)" type="number" min={5} max={30} value={String(form.revertMinutes)} onChange={(e) => set("revertMinutes", Number(e.target.value))} hint="The computer puts the change back by itself after this long unless you keep it. 5 to 30." />
            </div>
          )}

          {step === 1 && (
            <div className="flex flex-col gap-3">
              <p className="text-sm font-medium">3. Services to allow</p>
              <p className="text-sm text-muted">{platform === "linux" ? "SSH" : "Remote Desktop"} is on the computer's own port. Services this computer listens on were ticked from its last preview.</p>
              <ul className="flex flex-col gap-2">
                {entries.map((e) => (
                  <ServiceRow key={e.id} entry={e} accessId={accessId} pick={form.services[e.id]} unknown={portUnknown(e, ports.data)} ports={ports.data} onChange={(patch) => setService(e.id, patch)} />
                ))}
              </ul>
              <div>
                <p className="text-sm font-medium">Extra ports</p>
                {form.extraPorts.map((x, i) => (
                  <ExtraRow key={i} row={x} onChange={(n) => set("extraPorts", form.extraPorts.map((y, j) => (j === i ? n : y)))} onRemove={() => set("extraPorts", form.extraPorts.filter((_, j) => j !== i))} />
                ))}
                <Button size="sm" className="mt-2" onClick={() => set("extraPorts", [...form.extraPorts, { protocol: "tcp", port: "", from: "any", addresses: "" }])}>
                  Add a port
                </Button>
              </div>
            </div>
          )}

          {step === 2 && (
            <div className="flex flex-col gap-4">
              <p className="text-sm font-medium">4. Networks and computers that are fully allowed</p>
              <AddressChips
                id="wizard-management"
                label="Management networks and addresses"
                value={form.management}
                onChange={(v) => set("management", v)}
                networks={[me.data?.address, ...(latestPreview?.sessions ?? []).map((s) => s.from)].filter((x): x is string => !!x).filter((x, i, a) => a.indexOf(x) === i)}
                placeholder="10.20.0.0/24, 192.0.2.7"
                hint="Everything from these is allowed. Your address as EasyRMM sees it is offered: it is a public address and may differ from what this computer sees behind NAT or a VPN. Addresses of people signed in to this computer now are offered too. EasyRMM itself never connects in, so the server is not needed here."
              />
              <label className="inline-flex items-start gap-2 text-sm">
                <input type="checkbox" className="mt-0.5 size-4 accent-accent" checked={form.virtualNetworks} onChange={(e) => set("virtualNetworks", e.target.checked)} />
                <span>
                  Accept DHCP and DNS from virtual networks on this computer
                  <span className="block text-xs text-muted">Bridges such as virbr0, docker0 or lxdbr0 whose DHCP or DNS runs on this computer. Turning this off can cut off their guests.</span>
                </span>
              </label>
            </div>
          )}

          {step < 3 && <Refusal error={preview.error} />}
          {step >= 3 && (
            <>
              <Refusal error={preview.error} />
              {preview.isPending && <Spinner label="Asking the computer…" />}
              {pending && !preview.isPending && <Spinner label="Waiting for the computer to answer…" />}
              {timedOut && !answered && <Refusal error={new ApiError(504, "preview_timeout", "")} />}
            </>
          )}

          {step === 3 && current && (
            <ExistingStep
              preview={current}
              form={form}
              bridges={bridges}
              onDisable={(id, on) => toggle("disabled", id, on)}
              onAck={(id, on) => toggle("acknowledged", id, on)}
            />
          )}

          {step === 4 && current && (
            <ReviewStep preview={current} form={form} blockers={uniqueBlockers} />
          )}
          {step === 4 && current && (
            <div className="mt-4">
              <TextField label={`Type ${device.name} to confirm`} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
              <p className="mt-1 text-xs text-muted">Applying asks for a second factor.</p>
              <Refusal error={apply.error} />
            </div>
          )}

          {step < 3 && problems.length > 0 && (
            <ul className="mt-4 flex flex-col gap-1">
              {problems.map((p) => (
                <li key={p} role="alert" className="text-sm text-danger">
                  {p}
                </li>
              ))}
            </ul>
          )}
        </>
      )}
    </Dialog>
  );
}

function ServiceRow({ entry, accessId, pick, unknown, ports, onChange }: { entry: FwLibraryEntry; accessId: string; pick?: WizardForm["services"][string]; unknown: boolean; ports?: { ssh: string[]; rdp: string[] }; onChange: (p: Partial<WizardForm["services"][string]>) => void }) {
  const real = entry.resolve === "ssh_ports" ? ports?.ssh : entry.resolve === "rdp_port" ? ports?.rdp : undefined;
  const on = !!pick?.on && !unknown;
  return (
    <li className="rounded-md border border-line p-2">
      <div className="flex flex-wrap items-center gap-3">
        <label className="inline-flex min-w-48 flex-1 items-center gap-2 text-sm">
          <input type="checkbox" className="size-4 accent-accent" checked={on} disabled={unknown} onChange={(e) => onChange({ on: e.target.checked })} aria-label={entry.label} />
          <span>{entry.label}</span>
          {real && real.length > 0 && <Badge tone="info">{entry.id === accessId ? "on port " : "port "}{real.join(", ")}</Badge>}
          {unknown && <Badge tone="warn">port not reported yet</Badge>}
        </label>
        {on && (
          <SelectField label="From" className="w-52" value={pick?.from ?? "any"} onChange={(e) => onChange({ from: e.target.value as PolicyFrom })}>
            {FROM_CHOICES.map((c) => (
              <option key={c.value} value={c.value}>
                {c.label}
              </option>
            ))}
          </SelectField>
        )}
      </div>
      {on && pick?.from === "custom" && <TextField className="mt-2" label={`Addresses for ${entry.label}`} value={pick.addresses} onChange={(e) => onChange({ addresses: e.target.value })} placeholder="192.0.2.0/24" />}
      {entry.warning && on && <p className="mt-1 text-xs text-warn">{entry.warning}</p>}
    </li>
  );
}

function ExtraRow({ row, onChange, onRemove }: { row: ExtraPortRow; onChange: (r: ExtraPortRow) => void; onRemove: () => void }) {
  return (
    <div className="mt-2 flex flex-wrap items-end gap-2">
      <SelectField label="Protocol" className="w-28" value={row.protocol} onChange={(e) => onChange({ ...row, protocol: e.target.value as "tcp" | "udp" })}>
        <option value="tcp">TCP</option>
        <option value="udp">UDP</option>
      </SelectField>
      <TextField label="Port" className="w-32" value={row.port} onChange={(e) => onChange({ ...row, port: e.target.value })} placeholder="8443 or 8000-8100" />
      <SelectField label="Port allowed from" className="w-52" value={row.from} onChange={(e) => onChange({ ...row, from: e.target.value as PolicyFrom })}>
        {FROM_CHOICES.map((c) => (
          <option key={c.value} value={c.value}>
            {c.label}
          </option>
        ))}
      </SelectField>
      {row.from === "custom" && <TextField label="Addresses" value={row.addresses} onChange={(e) => onChange({ ...row, addresses: e.target.value })} />}
      <Button size="sm" onClick={onRemove}>
        Remove
      </Button>
    </div>
  );
}

function ExistingStep({ preview, form, bridges, onDisable, onAck }: { preview: PolicyPreview; form: WizardForm; bridges: string[]; onDisable: (id: string, on: boolean) => void; onAck: (id: string, on: boolean) => void }) {
  const allows = preview.existingAllows ?? [];
  const unparsed = preview.unparsed ?? [];
  return (
    <div className="flex flex-col gap-4">
      <p className="text-sm font-medium">Existing allow rules</p>
      <p className="text-sm text-muted">These stay as they are. Turning one off keeps it, switched off: nothing is deleted, and the keep-or-revert puts it back.</p>
      {allows.length === 0 ? (
        <p className="text-sm text-muted">There are no existing allow rules to list.</p>
      ) : (
        <ul className="flex flex-col gap-2">
          {allows.map((r) => (
            <li key={r.id} className="flex flex-col gap-0.5 rounded-md border border-line p-2 text-sm">
              <span className="font-mono text-xs break-words">{r.text ?? r.id}</span>
              {r.offered ? (
                <label className="inline-flex items-center gap-2">
                  <input type="checkbox" className="size-4 accent-accent" checked={form.disabled.includes(r.id)} onChange={(e) => onDisable(r.id, e.target.checked)} aria-label={`Turn off ${r.text ?? r.id}`} />
                  Turn off
                </label>
              ) : (
                <Badge tone="info">Stays{r.why ? `: ${r.why}` : ""}</Badge>
              )}
            </li>
          ))}
        </ul>
      )}
      {unparsed.length > 0 && (
        <div>
          <Alert tone="warn" title="Rules EasyRMM could not read">
            The policy cannot be applied until you acknowledge each one. They may still allow or block traffic.
          </Alert>
          <ul className="mt-2 flex flex-col gap-1">
            {unparsed.map((u) => (
              <li key={u.id}>
                <label className="inline-flex items-center gap-2 text-sm">
                  <input type="checkbox" className="size-4 accent-accent" checked={form.acknowledged.includes(u.id)} onChange={(e) => onAck(u.id, e.target.checked)} aria-label={`Acknowledge ${u.text ?? u.id}`} />
                  <span className="font-mono text-xs break-words">{u.text ?? u.id}</span>
                </label>
              </li>
            ))}
          </ul>
        </div>
      )}
      {bridges.length > 0 && (
        <div>
          <p className="text-sm font-medium">Virtual networks on this computer</p>
          <p className="text-sm text-muted">{bridges.join(", ")}</p>
          {!form.virtualNetworks && (
            <label className="mt-1 inline-flex items-center gap-2 text-sm text-danger">
              <input type="checkbox" className="size-4 accent-accent" checked={form.acknowledged.includes(VIRTUAL_ACK)} onChange={(e) => onAck(VIRTUAL_ACK, e.target.checked)} />
              I know these networks lose DHCP and DNS from this computer.
            </label>
          )}
        </div>
      )}
    </div>
  );
}

function ReviewStep({ preview, form, blockers }: { preview: PolicyPreview; form: WizardForm; blockers: { title: string; text: string }[] }) {
  const changes = preview.changes ?? [];
  const willBlock = preview.willBlock ?? [];
  const warnings = [...(preview.warnings ?? []), ...(preview.reloadDrops ?? []).map((d) => `The firewall reload drops: ${d}`)];
  return (
    <div className="flex flex-col gap-3">
      <p className="text-sm font-medium">What will change</p>
      {blockers.map((b) => (
        <Alert key={b.title} tone="danger" title={b.title}>
          {b.text}
        </Alert>
      ))}
      {changes.length > 0 ? (
        <ul className="list-disc pl-5 text-sm">
          {changes.map((c) => (
            <li key={c} className="break-words">
              {c}
            </li>
          ))}
        </ul>
      ) : (
        <p className="text-sm text-muted">The computer listed no changes.</p>
      )}
      {willBlock.length > 0 && (
        <div>
          <p className="text-sm font-medium text-danger">These will stop being reachable</p>
          <ul data-testid="will-block" className="list-disc pl-5 text-sm text-danger">
            {willBlock.map(blockText).map((w) => (
              <li key={w}>{w}</li>
            ))}
          </ul>
        </div>
      )}
      {form.disabled.length > 0 && <p className="text-sm text-muted">{form.disabled.length} existing {form.disabled.length === 1 ? "rule is" : "rules are"} turned off. None is deleted.</p>}
      {warnings.map((w) => (
        <Alert key={w} tone="warn">
          {w}
        </Alert>
      ))}
      {splitList(form.management).length > 0 && <p className="text-sm text-muted">Fully allowed: {splitList(form.management).join(", ")}</p>}
    </div>
  );
}
