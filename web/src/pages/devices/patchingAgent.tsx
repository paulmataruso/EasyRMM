import { useId } from "react";
import type { Device, PatchingAgentCheck, PatchingAgentState, RepairStepState } from "../../api/types";
import { Alert, Badge, Field, Select } from "../../components/ui";
import { StepIcon } from "./remoteRepair";

// The both-agents check (ADR-0098): every managed computer has the EasyRMM agent and the EasyPatch agent, linked to it.
// The device page says what is missing, and the Devices list shows and filters it.

/** True when the device should have a linked EasyPatch agent and does not (an install under way counts). */
export function patchingMissing(p: PatchingAgentCheck | undefined): boolean {
  return p !== undefined && ["missing", "not_linked", "installing", "install_failed"].includes(p.state);
}

const LABELS: Record<PatchingAgentState, string> = {
  linked: "Both agents",
  not_linked: "Not linked",
  installing: "Installing",
  install_failed: "Install failed",
  missing: "No patching agent",
  not_applicable: "—",
};

/** The Devices list's column: a short word, with the reason on hover. */
export function PatchingAgentCell({ device: d }: { device: Pick<Device, "patchingAgent" | "agent"> }) {
  const p = d.patchingAgent;
  if (!d.agent || p.state === "not_applicable") {
    return (
      <span className="text-muted" title={p.reason || undefined}>
        —
      </span>
    );
  }
  const tone = p.state === "linked" ? "ok" : p.state === "installing" ? "info" : p.state === "install_failed" ? "danger" : "warn";
  return (
    <Badge tone={tone} title={p.reason || "The EasyRMM agent and the EasyPatch agent are both there, and the EasyPatch agent is linked to the device."}>
      {LABELS[p.state]}
    </Badge>
  );
}

/** Devices that lack a linked EasyPatch agent. */
export function PatchingAgentSelect({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const id = useId();
  return (
    <Field label="Both agents" htmlFor={id} className="min-w-40">
      <Select id={id} value={value} onChange={(e) => onChange(e.target.value)}>
        <option value="">Any device</option>
        <option value="missing">Patching agent missing</option>
      </Select>
    </Field>
  );
}

/** The state of the install as a step, in the words of a repair's other steps. */
function stepOf(state: PatchingAgentState): { step: RepairStepState; text: string } {
  switch (state) {
    case "installing":
      return { step: "sent", text: "Waiting for the device, or installing now" };
    case "install_failed":
      return { step: "failed", text: "Failed" };
    case "not_linked":
      return { step: "pending", text: "Not linked; Repair checks the link again" };
    default:
      return { step: "pending", text: "Not started; Repair starts it" };
  }
}

/** On the device page while the device lacks a linked EasyPatch agent: what is missing, and where the fix stands. */
export function PatchingAgentCard({ device: d }: { device: Device }) {
  const p = d.patchingAgent;
  if (!d.agent || !patchingMissing(p)) return null;
  const s = stepOf(p.state);
  return (
    <Alert tone={p.state === "installing" ? "info" : p.state === "install_failed" ? "danger" : "warn"} className="mb-5" title="This device has no linked EasyPatch agent">
      <span className="block text-muted" data-testid="patching-agent-reason">
        {p.reason}
      </span>
      <ol className="mt-1.5 space-y-1">
        <li className="flex items-start gap-2">
          <StepIcon state={s.step} />
          <span className="min-w-0">
            <span className="font-medium">{p.state === "not_linked" ? "Link the EasyPatch agent" : "Install the EasyPatch agent"}</span>
            <span className="text-muted"> · {s.text}</span>
          </span>
        </li>
      </ol>
      {d.canInstallPatching && p.state !== "installing" && <span className="mt-1.5 block text-muted">Press Repair to put it right.</span>}
    </Alert>
  );
}
