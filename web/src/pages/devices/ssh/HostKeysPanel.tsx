import { useRef, useState } from "react";
import { Archive, Copy, Eye, KeyRound, RefreshCw, RotateCcw } from "lucide-react";
import { Dialog } from "../../../components/Dialog";
import { RevealSecretDialog } from "../../../components/keystore/RevealSecretDialog";
import { useToast } from "../../../components/Toast";
import { Alert, Badge, Button, Card, EmptyState, InlineError, SelectField, TableWrap, TextField } from "../../../components/ui";
import { formatDateTime } from "../../../lib/format";
import type { RowMenuItem } from "../../../nav/RowMenu";
import type { SshPanelProps } from "./SshTab";
import { Fingerprint, newOpId, useRowMenu, whyNot } from "./parts";
import { useSshBackups, useSshRun } from "./sshApi";
import { keyTitle, type SshApplied, type SshBackup, type SshHostKey } from "./sshTypes";

/** Copies text to the clipboard and says so. */
export function useCopy() {
  const toast = useToast();
  return (text: string, what: string) => {
    navigator.clipboard.writeText(text).then(
      () => toast.success(`${what} copied.`),
      () => toast.error("Your browser would not copy it."),
    );
  };
}

type Dialogs = { kind: "regen"; key: SshHostKey } | { kind: "restore" } | { kind: "reveal"; backup: SshBackup } | null;
type Row = { host?: SshHostKey; backup?: SshBackup };

/** The host keys sshd uses, their backups in the keystore, and the new-key and restore flows (both behind keep-or-revert). */
export function HostKeysPanel({ device, status, canChange, canSeal, canOpen }: SshPanelProps) {
  const backups = useSshBackups(device.id);
  const run = useSshRun(device.id);
  const toast = useToast();
  const copy = useCopy();
  const [dialog, setDialog] = useState<Dialogs>(null);
  const saved = (backups.data?.keys ?? []).filter((k) => k.kind === "host");
  const backedUp = new Set(saved.map((k) => k.fingerprint));

  const noChange = whyNot({ canChange, needsRevert: true, canRevert: status.canRevert });
  const noSeal = whyNot({ canChange, needsSeal: true, canSeal });
  const noOpen = whyNot({ canChange, needsOpen: true, canOpen, needsRevert: true, canRevert: status.canRevert });

  const backupAll = () =>
    run.mutate({ action: "hostkey_backup" }, { onSuccess: () => toast.success("The host keys were backed up to the keystore.") });

  const items = (r: Row): RowMenuItem[] => {
    if (r.host) {
      const h = r.host;
      return [
        { key: "copy", label: "Copy the public key", icon: <Copy className="size-4" aria-hidden />, onSelect: () => copy(h.publicKey, "The public key") },
        { key: "backup", label: "Back up to the keystore", icon: <Archive className="size-4" aria-hidden />, disabled: noSeal !== null, onSelect: backupAll },
        { key: "regen", label: "Make a new key…", icon: <RefreshCw className="size-4" aria-hidden />, tone: "danger", disabled: noChange !== null || noSeal !== null, onSelect: () => setDialog({ kind: "regen", key: h }) },
      ];
    }
    const b = r.backup!;
    return [
      { key: "copy", label: "Copy the public key", icon: <Copy className="size-4" aria-hidden />, onSelect: () => copy(b.publicKey, "The public key") },
      { key: "restore", label: "Put this key back…", icon: <RotateCcw className="size-4" aria-hidden />, disabled: noOpen !== null, onSelect: () => setDialog({ kind: "restore" }) },
      { key: "reveal", label: "Show the private key…", icon: <Eye className="size-4" aria-hidden />, disabled: noOpen !== null || b.credentialId === null, onSelect: () => setDialog({ kind: "reveal", backup: b }) },
    ];
  };
  const menu = useRowMenu<Row>((r) => (r.host ? r.host.path : (r.backup?.path ?? "key")), items);

  return (
    <div className="flex flex-col gap-5">
      <Card
        title="Host keys"
        padded={false}
        actions={
          <>
            <Button size="sm" icon={<Archive className="size-4" aria-hidden />} onClick={backupAll} loading={run.isPending} disabled={noSeal !== null} title={noSeal ?? undefined}>
              Back up all
            </Button>
            <Button size="sm" icon={<RotateCcw className="size-4" aria-hidden />} onClick={() => setDialog({ kind: "restore" })} disabled={noOpen !== null} title={noOpen ?? undefined}>
              Put a backed-up key back
            </Button>
          </>
        }
      >
        <InlineError error={run.error} />
        {status.hostKeys.length === 0 ? (
          <EmptyState compact icon={<KeyRound className="size-8" aria-hidden />} title="No host keys">sshd reports no host keys.</EmptyState>
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Key</th>
                  <th scope="col">Fingerprint</th>
                  <th scope="col" className="hidden md:table-cell">File</th>
                  <th scope="col">Backup</th>
                  <th scope="col" className="w-10"><span className="sr-only">Actions</span></th>
                </tr>
              </thead>
              <tbody>
                {status.hostKeys.map((h) => (
                  <tr key={h.path} {...menu.rowProps({ host: h })}>
                    <td>{keyTitle(h)}</td>
                    <td><Fingerprint value={h.fingerprint} /></td>
                    <td className="hidden text-xs text-muted md:table-cell">{h.path}</td>
                    <td>{backedUp.has(h.fingerprint) ? <Badge tone="ok">In the keystore</Badge> : <Badge tone="warn">Not backed up</Badge>}</td>
                    <td>{menu.trigger({ host: h }, h.path)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      <Card title="Backups in the keystore" padded={false}>
        {backups.isError ? (
          <div className="p-4"><Alert tone="warn">The backups could not be listed.</Alert></div>
        ) : saved.length === 0 ? (
          <EmptyState compact title="No backups">Back the host keys up so a rebuilt computer can keep its identity.</EmptyState>
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Key</th>
                  <th scope="col">Fingerprint</th>
                  <th scope="col">Backed up</th>
                  <th scope="col">State</th>
                  <th scope="col" className="w-10"><span className="sr-only">Actions</span></th>
                </tr>
              </thead>
              <tbody>
                {saved.map((b) => (
                  <tr key={b.id} {...menu.rowProps({ backup: b })}>
                    <td>{keyTitle(b)}</td>
                    <td><Fingerprint value={b.fingerprint} /></td>
                    <td className="text-xs text-muted">{formatDateTime(b.createdAt)}</td>
                    <td>{b.supersededAt ? <Badge>Replaced</Badge> : <Badge tone="ok">Current</Badge>}</td>
                    <td>{menu.trigger({ backup: b }, b.path)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      {menu.menu}
      {dialog?.kind === "regen" && <RegenerateDialog deviceId={device.id} deviceName={device.name} current={dialog.key} onClose={() => setDialog(null)} />}
      {dialog?.kind === "restore" && <RestoreDialog deviceId={device.id} deviceName={device.name} onClose={() => setDialog(null)} />}
      {dialog?.kind === "reveal" && dialog.backup.credentialId && (
        <RevealSecretDialog credential={{ id: dialog.backup.credentialId, name: `host key ${dialog.backup.path}` }} purpose="reveal" onClose={() => setDialog(null)} />
      )}
    </div>
  );
}

const RSA_BITS = ["3072", "4096"];
const ECDSA_BITS = ["256", "384", "521"];

function RegenerateDialog({ deviceId, deviceName, current, onClose }: { deviceId: string; deviceName: string; current: SshHostKey; onClose: () => void }) {
  const run = useSshRun(deviceId);
  const toast = useToast();
  const opId = useRef(newOpId());
  const [keyType, setKeyType] = useState(current.keyType || "ed25519");
  const [bits, setBits] = useState(keyType === "rsa" ? "3072" : "256");
  const [typed, setTyped] = useState("");
  const withBits = keyType === "rsa" || keyType === "ecdsa";
  return (
    <Dialog open onClose={onClose} size="md" title="Make a new host key" description="The current key is backed up to the keystore first. The change is armed on the computer and goes back by itself unless you keep it.">
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          if (typed.trim() !== deviceName) return;
          run.mutate(
            { action: "hostkey_regenerate", params: { opId: opId.current, computer: deviceName, keyType, ...(withBits ? { bits: Number(bits) } : {}) }, confirm: deviceName },
            {
              onSuccess: (data) => {
                toast.success((data as SshApplied | null)?.summary ?? "The new host key is armed. Test your sign-in, then keep it.");
                onClose();
              },
            },
          );
        }}
      >
        <Alert tone="warn" title="Every client will warn">
          Computers that connected before remember the old key. They show a warning, or refuse, until they learn the new one.
        </Alert>
        <SelectField label="Type" value={keyType} onChange={(e) => { setKeyType(e.target.value); setBits(e.target.value === "rsa" ? "3072" : "256"); }}>
          <option value="ed25519">Ed25519</option>
          <option value="ecdsa">ECDSA</option>
          <option value="rsa">RSA</option>
        </SelectField>
        {withBits && (
          <SelectField label="Size" value={bits} onChange={(e) => setBits(e.target.value)}>
            {(keyType === "rsa" ? RSA_BITS : ECDSA_BITS).map((b) => (
              <option key={b} value={b}>{b} bits</option>
            ))}
          </SelectField>
        )}
        <TextField label={<>Type <strong className="font-mono text-fg">{deviceName}</strong> to confirm</>} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
        <InlineError error={run.error} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose}>Cancel</Button>
          <Button type="submit" variant="danger" loading={run.isPending} disabled={typed.trim() !== deviceName}>
            Make the new key
          </Button>
        </div>
      </form>
    </Dialog>
  );
}

function RestoreDialog({ deviceId, deviceName, onClose }: { deviceId: string; deviceName: string; onClose: () => void }) {
  const run = useSshRun(deviceId);
  const toast = useToast();
  const opId = useRef(newOpId());
  const [other, setOther] = useState(false);
  const backups = useSshBackups(deviceId, other);
  const [keyId, setKeyId] = useState("");
  const [typed, setTyped] = useState("");
  const list = (backups.data?.keys ?? []).filter((k) => k.kind === "host" && k.credentialId !== null);
  const chosen = list.find((k) => k.id === keyId);
  return (
    <Dialog open onClose={onClose} size="md" title="Put a backed-up host key back" description="The key is read from the keystore, checked against its fingerprint, written, and sshd is reloaded behind keep-or-revert.">
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          if (!chosen || typed.trim() !== deviceName) return;
          run.mutate(
            { action: "hostkey_restore", params: { opId: opId.current, computer: deviceName, keyId: chosen.id }, confirm: deviceName },
            {
              onSuccess: () => {
                toast.success("The host key is armed. Test your sign-in, then keep it.");
                onClose();
              },
            },
          );
        }}
      >
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" checked={other} onChange={(e) => { setOther(e.target.checked); setKeyId(""); }} />
          From another computer of this organization (a rebuilt server)
        </label>
        {other && <Alert tone="info">Reading another computer's key counts as showing it. It needs the same permission there, and it is recorded.</Alert>}
        <InlineError error={backups.error} />
        <SelectField label="Backup" value={keyId} onChange={(e) => setKeyId(e.target.value)} disabled={list.length === 0}>
          <option value="">{list.length === 0 ? "No backups to choose from" : "Choose a backup"}</option>
          {list.map((k) => (
            <option key={k.id} value={k.id}>
              {keyTitle(k)} {k.deviceName ? `from ${k.deviceName} ` : ""}({formatDateTime(k.createdAt)}){k.supersededAt ? " replaced" : ""}
            </option>
          ))}
        </SelectField>
        {chosen && <p className="text-xs text-muted">Fingerprint <Fingerprint value={chosen.fingerprint} /></p>}
        <TextField label={<>Type <strong className="font-mono text-fg">{deviceName}</strong> to confirm</>} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
        <InlineError error={run.error} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose}>Cancel</Button>
          <Button type="submit" variant="danger" loading={run.isPending} disabled={!chosen || typed.trim() !== deviceName}>
            Put the key back
          </Button>
        </div>
      </form>
    </Dialog>
  );
}
