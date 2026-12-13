import { useEffect, useState, type FormEvent } from "react";
import { api, fieldError } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { NtpPolicy, NtpPolicyInput, NtpScope } from "../../api/ntp";
import { Alert, Button, Field, TextField } from "../../components/ui";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { SCOPE_NAME } from "./timeText";

/** What a policy is for: the organization, site or group the tab is on. */
export interface PolicyTarget {
  scope: NtpScope;
  targetId: string;
  name: string;
}

const INVALIDATE = ["/ntp", "/audit"];

/**
 * Makes, changes or removes the time policy of one organization, site, group or computer (ADR-0086, amendment 1): the NTP
 * servers and the time zone its computers keep. The server applies it within ten minutes, and again whenever a computer
 * drifts from it.
 */
export function NtpPolicyDialog({ open, onClose, target, policy }: { open: boolean; onClose: () => void; target: PolicyTarget; policy: NtpPolicy | null }) {
  const toast = useToast();
  const [servers, setServers] = useState("");
  const [windowsZone, setWindowsZone] = useState("");
  const [linuxZone, setLinuxZone] = useState("");
  const [allowDomain, setAllowDomain] = useState(false);
  const [enabled, setEnabled] = useState(true);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const [missing, setMissing] = useState<string | null>(null);

  useEffect(() => {
    if (!open) return;
    setServers(policy?.ntpServers ?? "");
    setWindowsZone(policy?.windowsTimezone ?? "");
    setLinuxZone(policy?.linuxTimezone ?? "");
    setAllowDomain(policy?.allowDomain ?? false);
    setEnabled(policy?.enabled ?? true);
    setMissing(null);
  }, [open, policy]);

  const save = useApiMutation(
    (input: NtpPolicyInput) =>
      policy
        ? api.patch<NtpPolicy>(`/ntp/policies/${policy.id}`, { ...input, targetId: undefined, scope: undefined })
        : api.post<NtpPolicy>("/ntp/policies", input),
    {
      invalidate: INVALIDATE,
      onSuccess: () => {
        toast.success(policy ? "Saved the time policy." : "Added the time policy. The server applies it within ten minutes.");
        onClose();
      },
    },
  );
  const remove = useApiMutation(() => api.del(`/ntp/policies/${policy?.id ?? ""}`), {
    invalidate: INVALIDATE,
    onSuccess: () => {
      toast.success("Removed the time policy. Computers keep the settings they have.");
      setConfirmDelete(false);
      onClose();
    },
  });
  useEffect(() => {
    if (open) {
      save.reset();
      remove.reset();
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);

  function submit(e: FormEvent) {
    e.preventDefault();
    if (!servers.trim() && !windowsZone.trim() && !linuxZone.trim()) {
      setMissing("Set the time servers, a time zone, or both.");
      return;
    }
    setMissing(null);
    save.mutate({
      scope: target.scope,
      targetId: target.targetId,
      ntpServers: servers.trim(),
      windowsTimezone: windowsZone.trim(),
      linuxTimezone: linuxZone.trim(),
      allowDomain: allowDomain && servers.trim() !== "",
      enabled,
    });
  }
  const err = (f: string) => (f === "ntpServers" && missing ? missing : fieldError(save.error, f));

  return (
    <>
      <Dialog
        open={open && !confirmDelete}
        onClose={onClose}
        title={policy ? `Time policy of ${target.name}` : `New time policy for ${target.name}`}
        description={`Covers the computers of this ${SCOPE_NAME[target.scope].toLowerCase()} that no more specific policy covers. The server sets what differs, and sets it again if it drifts.`}
      >
        <form onSubmit={submit} noValidate className="flex flex-col gap-3.5">
          <TextField
            label="Time servers"
            value={servers}
            onChange={(e) => setServers(e.target.value)}
            placeholder="time.cloudflare.com time.windows.com"
            hint="Host names or addresses separated by spaces, up to 8. Leave empty to leave the time source alone."
            error={err("ntpServers")}
            autoFocus
          />
          <div className="grid gap-3 sm:grid-cols-2">
            <TextField
              label="Windows time zone"
              value={windowsZone}
              onChange={(e) => setWindowsZone(e.target.value)}
              placeholder="Eastern Standard Time"
              hint="A Windows time zone ID. Empty leaves it alone."
              error={err("windowsTimezone")}
            />
            <TextField
              label="Linux time zone"
              value={linuxZone}
              onChange={(e) => setLinuxZone(e.target.value)}
              placeholder="America/New_York"
              hint="An IANA name. Empty leaves it alone."
              error={err("linuxTimezone")}
            />
          </div>
          <Field label="Domain computers" htmlFor="ntp-allow-domain">
            <label className="flex items-start gap-2 text-sm">
              <input
                id="ntp-allow-domain"
                type="checkbox"
                checked={allowDomain}
                disabled={servers.trim() === ""}
                onChange={(e) => setAllowDomain(e.target.checked)}
                className="mt-0.5 size-4 accent-accent"
              />
              <span>Set the time servers on domain members and domain controllers too</span>
            </label>
          </Field>
          {allowDomain && (
            <Alert tone="warn" title="This changes how the domain keeps time">
              A domain member takes its time from the domain (NT5DS), and only the PDC emulator is meant to use an outside source. A manual source on the others can
              put them out of step with the domain controllers. Without this box the server leaves the time servers of domain computers alone and still sets their time zone.
            </Alert>
          )}
          <label className="flex items-center gap-2 text-sm">
            <input type="checkbox" checked={enabled} onChange={(e) => setEnabled(e.target.checked)} className="size-4 accent-accent" />
            <span>On</span>
          </label>
          {save.error && !fieldError(save.error, "ntpServers") && !fieldError(save.error, "windowsTimezone") && !fieldError(save.error, "linuxTimezone") && (
            <Alert tone="danger">{save.error.message}</Alert>
          )}
          <div className="flex items-center justify-between gap-2 border-t border-line pt-3">
            <div>
              {policy && (
                <Button variant="danger" onClick={() => setConfirmDelete(true)} disabled={save.isPending}>
                  Remove
                </Button>
              )}
            </div>
            <div className="flex gap-2">
              <Button onClick={onClose} disabled={save.isPending}>
                Cancel
              </Button>
              <Button type="submit" variant="primary" loading={save.isPending}>
                {policy ? "Save" : "Add policy"}
              </Button>
            </div>
          </div>
        </form>
      </Dialog>
      <ConfirmDialog
        open={open && confirmDelete}
        onClose={() => setConfirmDelete(false)}
        onConfirm={() => remove.mutate()}
        title="Remove this time policy?"
        confirmLabel="Remove"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        Computers keep the time servers and time zone they have now. Nothing sets them back.
      </ConfirmDialog>
    </>
  );
}
