import { useState, type FormEvent } from "react";
import { api } from "../../../../../api/client";
import { useApi, useApiMutation } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Button, InlineError, Spinner, TextField } from "../../../../../components/ui";
import { formatDateTime } from "../../../../../lib/format";
import type { CaBackup, CaRestore, RestorePreview } from "./backupTypes";

const REFUSALS: Record<string, string> = {
  backup_not_ready: "This backup is not stored yet.",
  device_removed: "The computer this backup came from is gone. Restoring onto a rebuilt server is not yet available.",
  restore_running: "A restore of this computer is already running.",
};

/**
 * Restores a backup onto the same CA, in place (ADR-0103, section 5.4). It says what will change before it asks: the
 * database goes back to the backup's time, the revocations and issued certificates made since are re-applied (never
 * un-revoked), and the revocation list's number only moves forward. It needs the computer's name and the CA's name
 * typed, and the second factor, which the console asks for when the server does. The keystore is not needed.
 */
export function RestoreDialog({ device, backup, onClose, onStarted }: { device: Device; backup: CaBackup; onClose: () => void; onStarted: (r: CaRestore) => void }) {
  const preview = useApi<RestorePreview>(`/ca-backups/${backup.id}/restore-preview`, undefined, { gcTime: 0 });
  const [computer, setComputer] = useState("");
  const [ca, setCa] = useState("");
  const [config, setConfig] = useState(false);
  const [templates, setTemplates] = useState(false);
  const [ack, setAck] = useState(false);
  const start = useApiMutation(
    () =>
      api.post<CaRestore>(`/ca-backups/${backup.id}/restore`, {
        confirmComputer: computer.trim(),
        confirmCa: ca.trim(),
        options: { restoreConfig: config, restoreTemplates: templates, ackOutside: ack },
      }),
    { invalidate: [`/devices/${device.id}/ca-restores`, `/devices/${device.id}/ca-backups`], onSuccess: (r) => onStarted(r) },
  );
  const p = preview.data;
  const refusals = p?.refusals ?? [];
  const typedOk = computer.trim() === device.name && ca.trim().toLowerCase() === backup.caName.toLowerCase();
  const blocked = !p || refusals.length > 0 || !typedOk;
  const at = backup.backupTime ? formatDateTime(backup.backupTime) : "the backup's time";
  function submit(e: FormEvent) {
    e.preventDefault();
    if (!blocked && !start.isPending) start.mutate(undefined);
  }
  return (
    <Dialog open onClose={onClose} title="Restore the CA from this backup" description={`${backup.caName} on ${device.name}, backup of ${at}`} size="md">
      <form onSubmit={submit} className="flex flex-col gap-3">
        <Alert tone="warn" title="What will change">
          <ul className="list-disc pl-5">
            <li>The CA&apos;s database goes back to {at}. Certificates issued and requests made after that are removed first, then put back as below.</li>
            <li>The CA service stops for the restore and starts again. If a step fails, the database and the settings are put back as they were.</li>
            <li>
              <strong>Revocations are re-applied, never undone.</strong> Every certificate revoked since the backup is revoked again; their revocation date becomes the restore time.
            </li>
            <li>Every certificate issued since the backup is imported again.</li>
            <li>
              <strong>The revocation list number never goes backwards.</strong> It is at least the number before the restore
              {backup.crlNumber !== null && <> (the backup was at {backup.crlNumber})</>}, and a new list is published.
            </li>
          </ul>
        </Alert>
        {preview.isLoading && <Spinner label="Checking what the restore will do" />}
        <InlineError error={preview.error} />
        {p && (
          <p className="text-sm">
            {p.knownRevocations === 0 ? "EasyRMM revoked no certificate on this CA since the backup." : `EasyRMM itself revoked ${p.knownRevocations} certificate${p.knownRevocations === 1 ? "" : "s"} since the backup; they are re-applied even if the CA's database cannot be read.`}
          </p>
        )}
        {refusals.map((c) => (
          <Alert key={c} tone="danger">
            {REFUSALS[c] ?? c}
          </Alert>
        ))}
        <fieldset className="flex flex-col gap-1 text-sm">
          <legend className="mb-1 text-xs text-muted">Also restore</legend>
          <label className="flex items-center gap-2">
            <input type="checkbox" checked={config} onChange={(e) => setConfig(e.target.checked)} /> The CA&apos;s settings (revocation and access URLs, policy and exit modules)
          </label>
          <label className="flex items-center gap-2">
            <input type="checkbox" checked={templates} onChange={(e) => setTemplates(e.target.checked)} /> The list of published templates (templates themselves are never touched)
          </label>
          <label className="flex items-start gap-2">
            <input type="checkbox" className="mt-1" checked={ack} onChange={(e) => setAck(e.target.checked)} /> If the CA&apos;s current database cannot be read, go on: revocations made outside EasyRMM since {at} then cannot be re-applied.
          </label>
        </fieldset>
        <TextField label={<>Type the computer&apos;s name, <strong>{device.name}</strong></>} value={computer} onChange={(e) => setComputer(e.target.value)} autoComplete="off" />
        <TextField label={<>Type the CA&apos;s name, <strong>{backup.caName}</strong></>} value={ca} onChange={(e) => setCa(e.target.value)} autoComplete="off" />
        <p className="text-xs text-muted">This needs a second factor. It needs no open keystore and no password: the CA's private key stays on the computer and only its database comes back. Who restored, and what, is kept in the audit log.</p>
        <InlineError error={start.error} />
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={onClose} disabled={start.isPending}>
            Cancel
          </Button>
          <Button type="submit" variant="danger" loading={start.isPending} disabled={blocked}>
            Restore
          </Button>
        </div>
      </form>
    </Dialog>
  );
}
