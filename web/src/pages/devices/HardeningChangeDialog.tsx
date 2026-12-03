import { useState, type FormEvent } from "react";
import { ShieldCheck, Undo2 } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { Device, HardeningInput, HardeningOptions, Job } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Button, InlineError, TextField } from "../../components/ui";
import { moduleInfo } from "./hardeningText";

/** What the dialog is about: applying or undoing the chosen modules. */
export interface LinuxChange {
  mode: "apply" | "undo";
  modules: string[];
}

const FIELDS = ["modules", "options", "options.allowTcp", "options.allowUdp", "options.trusted", "waitHours"];

/** "22, 9000-9100" as a list. */
function list(text: string): string[] {
  return text.split(/[\s,]+/).filter((s) => s !== "");
}

/**
 * Applies or undoes hardening modules on a Linux device (ADR-0051), the way the Windows dialog does: the chosen
 * modules, what each does and can break, the options an apply takes, and the person's agreement. Undo reverses what
 * the record apply kept on the device says, so it takes no options.
 */
export function HardeningChangeDialog({ change, device, onClose }: { change: LinuxChange | null; device: Device; onClose: () => void }) {
  const title = change?.mode === "undo" ? "Undo hardening" : "Apply hardening";
  return (
    <Dialog open={change !== null} onClose={onClose} size="lg" title={title} description={`On ${device.name}.`}>
      {change && <Form change={change} device={device} onClose={onClose} />}
    </Dialog>
  );
}

function Form({ change, device, onClose }: { change: LinuxChange; device: Device; onClose: () => void }) {
  const toast = useToast();
  const apply = change.mode === "apply";
  const [agreed, setAgreed] = useState(false);
  const [allowTcp, setAllowTcp] = useState("");
  const [allowUdp, setAllowUdp] = useState("");
  const [trusted, setTrusted] = useState("");
  const [flags, setFlags] = useState<Pick<HardeningOptions, "rootPasswordOff" | "passwordOff" | "epel">>({});
  const has = (id: string) => change.modules.includes(id);
  const start = useApiMutation((input: HardeningInput) => api.post<Job>("/jobs/hardening", input), {
    invalidate: ["/jobs", "/job-runs", `/devices/${device.id}/hardening`],
    onSuccess: () => {
      toast.success(`${apply ? "Applying" : "Undoing"} hardening on ${device.name}. The result shows here when the agent reports.`);
      onClose();
    },
  });

  function submit(e: FormEvent) {
    e.preventDefault();
    // Only the options of the chosen modules go: the server refuses an option whose module is not chosen.
    const options: HardeningOptions = {};
    if (apply) {
      if (has("firewall")) {
        if (list(allowTcp).length > 0) options.allowTcp = list(allowTcp);
        if (list(allowUdp).length > 0) options.allowUdp = list(allowUdp);
      }
      if (has("fail2ban")) {
        if (list(trusted).length > 0) options.trusted = list(trusted);
        if (flags.epel) options.epel = true;
      }
      if (has("ssh")) {
        if (flags.rootPasswordOff) options.rootPasswordOff = true;
        if (flags.passwordOff) options.passwordOff = true;
      }
    }
    // A change on an offline device should not wait a day to start.
    start.mutate({ deviceIds: [device.id], mode: change.mode, modules: change.modules, options, waitHours: 1 });
  }

  const flag = (field: "rootPasswordOff" | "passwordOff" | "epel", label: string) => (
    <label key={field} className="flex items-start gap-2 text-sm">
      <input type="checkbox" className="mt-0.5 size-4 accent-accent" checked={flags[field] === true} onChange={(e) => setFlags({ ...flags, [field]: e.target.checked })} />
      <span>{label}</span>
    </label>
  );
  const showOptions = apply && (has("firewall") || has("fail2ban") || has("ssh"));

  return (
    <form onSubmit={submit} noValidate className="flex flex-col gap-3.5">
      <p className="text-sm font-medium">
        {change.modules.length} module{change.modules.length === 1 ? "" : "s"}
      </p>
      <ul className="divide-y divide-line rounded-md border border-line">
        {change.modules.map((id) => {
          const m = moduleInfo(id);
          return (
            <li key={id} className="px-3 py-2 text-sm">
              <span className="font-medium">{m.name}</span>
              <span className="block text-muted">{m.does}</span>
              {apply && m.risk && <span className="block text-warn">Can break: {m.risk}</span>}
            </li>
          );
        })}
      </ul>

      {showOptions && (
        <fieldset className="flex flex-col gap-2">
          <legend className="text-sm font-medium">Options</legend>
          {has("firewall") && (
            <>
              <TextField
                label="Extra TCP ports to leave open"
                hint="Ports and ranges, such as 8080 or 9000-9100. Ports in use are left open already."
                value={allowTcp}
                onChange={(e) => setAllowTcp(e.target.value)}
                error={fieldError(start.error, "options.allowTcp")}
                autoComplete="off"
              />
              <TextField
                label="Extra UDP ports to leave open"
                value={allowUdp}
                onChange={(e) => setAllowUdp(e.target.value)}
                error={fieldError(start.error, "options.allowUdp")}
                autoComplete="off"
              />
            </>
          )}
          {has("fail2ban") && (
            <>
              <TextField
                label="Addresses fail2ban never bans"
                hint="Addresses or ranges, such as 192.0.2.10 or 10.0.0.0/8."
                value={trusted}
                onChange={(e) => setTrusted(e.target.value)}
                error={fieldError(start.error, "options.trusted")}
                autoComplete="off"
              />
              {flag("epel", "Let fail2ban come from EPEL on Red Hat and its rebuilds.")}
            </>
          )}
          {has("ssh") && (
            <>
              {flag("rootPasswordOff", "Turn off root's password sign-in to SSH, even where it was used lately.")}
              {flag("passwordOff", "Turn off password sign-in to SSH for everyone.")}
            </>
          )}
        </fieldset>
      )}

      {apply ? (
        <Alert tone="warn" title="Apply changes this device">
          Each module changes the device's settings and keeps a record on the device, so that Undo can put them back. A change can stop a service that relied on
          the old setting.
        </Alert>
      ) : (
        <Alert tone="info" title="Undo restores what EasyRMM changed">
          Undo reverses what the record Apply kept on the device says. A setting someone else changed since is left as it is, and reported.
        </Alert>
      )}
      <label className="flex items-start gap-2 text-sm">
        <input type="checkbox" className="mt-0.5 size-4 accent-accent" checked={agreed} onChange={(e) => setAgreed(e.target.checked)} />
        <span>I have read what this change does{apply ? " and what it can break" : ""}.</span>
      </label>
      <InlineError error={start.error} fields={FIELDS} />
      <div className="flex flex-wrap items-center justify-end gap-2 border-t border-line pt-3">
        <Button onClick={onClose} disabled={start.isPending}>
          Cancel
        </Button>
        <Button
          type="submit"
          variant={apply ? "danger" : "secondary"}
          disabled={!agreed}
          loading={start.isPending}
          icon={apply ? <ShieldCheck className="size-4" aria-hidden /> : <Undo2 className="size-4" aria-hidden />}
        >
          {apply ? "Apply" : "Undo"}
        </Button>
      </div>
    </form>
  );
}
