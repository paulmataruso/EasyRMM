import { useState } from "react";
import { Archive, Copy, Eye, KeyRound, RotateCcw } from "lucide-react";
import { Dialog } from "../../../components/Dialog";
import { RevealSecretDialog } from "../../../components/keystore/RevealSecretDialog";
import { useToast } from "../../../components/Toast";
import { Alert, Badge, Button, Card, EmptyState, ErrorState, InlineError, SelectField, Spinner, TableWrap, TextField } from "../../../components/ui";
import { formatDateTime } from "../../../lib/format";
import type { RowMenuItem } from "../../../nav/RowMenu";
import type { SshPanelProps } from "./SshTab";
import { useCopy } from "./HostKeysPanel";
import { Fingerprint, useRowMenu, whyNot } from "./parts";
import { sshFailureText, useSshBackups, useSshRead, useSshRun } from "./sshApi";
import { keyTitle, type SshBackup, type SshKeyPair, type SshUsers } from "./sshTypes";

type Dialogs = { kind: "make" } | { kind: "restore"; account: string } | { kind: "reveal"; backup: SshBackup } | null;
type Row = { user?: string; pair?: SshKeyPair; backup?: SshBackup };

/** The private keys in the accounts' ~/.ssh: make a pair for an account, back it up to the keystore, put one back. */
export function KeyPairsPanel({ device, canChange, canSeal, canOpen }: SshPanelProps) {
  const users = useSshRead<SshUsers>(device.id, "users");
  const backups = useSshBackups(device.id);
  const run = useSshRun(device.id);
  const toast = useToast();
  const copy = useCopy();
  const [dialog, setDialog] = useState<Dialogs>(null);
  const noChange = whyNot({ canChange });
  const noSeal = whyNot({ canChange, needsSeal: true, canSeal });
  const noOpen = whyNot({ canChange, needsOpen: true, canOpen });
  const saved = (backups.data?.keys ?? []).filter((k) => k.kind === "user");
  const backedUp = new Set(saved.map((k) => k.fingerprint));

  const items = (r: Row): RowMenuItem[] => {
    if (r.pair && r.user) {
      const p = r.pair;
      const u = r.user;
      return [
        { key: "copy", label: "Copy the public key", icon: <Copy className="size-4" aria-hidden />, onSelect: () => copy(p.publicKey, "The public key") },
        {
          key: "backup",
          label: p.encrypted ? "Cannot back up (has a passphrase)" : "Back up to the keystore",
          icon: <Archive className="size-4" aria-hidden />,
          disabled: noSeal !== null || p.encrypted === true,
          onSelect: () => run.mutate({ action: "userkey_backup", params: { user: u, path: p.path } }, { onSuccess: () => toast.success("The key pair was backed up to the keystore.") }),
        },
      ];
    }
    const b = r.backup!;
    return [
      { key: "copy", label: "Copy the public key", icon: <Copy className="size-4" aria-hidden />, onSelect: () => copy(b.publicKey, "The public key") },
      { key: "restore", label: "Put this pair back…", icon: <RotateCcw className="size-4" aria-hidden />, disabled: noOpen !== null, onSelect: () => setDialog({ kind: "restore", account: b.linuxUser ?? "" }) },
      { key: "reveal", label: "Show the private key…", icon: <Eye className="size-4" aria-hidden />, disabled: noOpen !== null || b.credentialId === null, onSelect: () => setDialog({ kind: "reveal", backup: b }) },
    ];
  };
  const menu = useRowMenu<Row>((r) => r.pair?.path ?? r.backup?.path ?? "key pair", items);

  if (users.isPending) return <Spinner />;
  if (users.isError) return <ErrorState error={users.error} onRetry={() => void users.refetch()} />;
  if (users.data.failure) return <Alert tone="danger" title="The accounts could not be read">{sshFailureText(users.data.failure)}</Alert>;
  const pairs = (users.data.data?.users ?? []).flatMap((u) => u.keyPairs.map((p) => ({ user: u.name, pair: p })));

  return (
    <div className="flex flex-col gap-5">
      <Card
        title="Key pairs on this computer"
        padded={false}
        actions={
          <>
            <Button size="sm" variant="primary" icon={<KeyRound className="size-4" aria-hidden />} onClick={() => setDialog({ kind: "make" })} disabled={noChange !== null} title={noChange ?? undefined}>
              Make a key pair
            </Button>
            <Button size="sm" icon={<RotateCcw className="size-4" aria-hidden />} onClick={() => setDialog({ kind: "restore", account: "" })} disabled={noOpen !== null} title={noOpen ?? undefined}>
              Put a backed-up pair back
            </Button>
          </>
        }
      >
        <InlineError error={run.error} />
        {pairs.length === 0 ? (
          <EmptyState compact title="No key pairs">No account has a private key in its .ssh folder.</EmptyState>
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Account</th>
                  <th scope="col">Key</th>
                  <th scope="col">Fingerprint</th>
                  <th scope="col" className="hidden md:table-cell">File</th>
                  <th scope="col">Backup</th>
                  <th scope="col" className="w-10"><span className="sr-only">Actions</span></th>
                </tr>
              </thead>
              <tbody>
                {pairs.map(({ user, pair }) => (
                  <tr key={`${user}-${pair.path}`} {...menu.rowProps({ user, pair })}>
                    <td>{user}</td>
                    <td>{keyTitle(pair)}</td>
                    <td><Fingerprint value={pair.fingerprint} /></td>
                    <td className="hidden text-xs text-muted md:table-cell">{pair.path}</td>
                    <td>{pair.encrypted ? <Badge>Has a passphrase</Badge> : backedUp.has(pair.fingerprint) ? <Badge tone="ok">In the keystore</Badge> : <Badge tone="warn">Not backed up</Badge>}</td>
                    <td>{menu.trigger({ user, pair }, pair.path)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      <Card title="Backups in the keystore" padded={false}>
        {saved.length === 0 ? (
          <EmptyState compact title="No backups">{backups.isError ? "The backups could not be listed." : "Back a key pair up to keep it when the computer is rebuilt."}</EmptyState>
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Account</th>
                  <th scope="col">Key</th>
                  <th scope="col">Fingerprint</th>
                  <th scope="col">Backed up</th>
                  <th scope="col" className="w-10"><span className="sr-only">Actions</span></th>
                </tr>
              </thead>
              <tbody>
                {saved.map((b) => (
                  <tr key={b.id} {...menu.rowProps({ backup: b })}>
                    <td>{b.linuxUser}</td>
                    <td>{keyTitle(b)}</td>
                    <td><Fingerprint value={b.fingerprint} /></td>
                    <td className="text-xs text-muted">{formatDateTime(b.createdAt)}</td>
                    <td>{menu.trigger({ backup: b }, b.path)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      {menu.menu}
      {dialog?.kind === "make" && <MakeDialog deviceId={device.id} canSeal={canSeal} onClose={() => setDialog(null)} />}
      {dialog?.kind === "restore" && <RestorePairDialog deviceId={device.id} account={dialog.account} onClose={() => setDialog(null)} />}
      {dialog?.kind === "reveal" && dialog.backup.credentialId && (
        <RevealSecretDialog credential={{ id: dialog.backup.credentialId, name: `key pair ${dialog.backup.path}` }} purpose="reveal" onClose={() => setDialog(null)} />
      )}
    </div>
  );
}

function MakeDialog({ deviceId, canSeal, onClose }: { deviceId: string; canSeal: boolean; onClose: () => void }) {
  const run = useSshRun(deviceId);
  const toast = useToast();
  const [account, setAccount] = useState("");
  const [keyType, setKeyType] = useState("ed25519");
  const [bits, setBits] = useState("3072");
  const [backup, setBackup] = useState(canSeal);
  const [typed, setTyped] = useState("");
  const name = account.trim();
  const withBits = keyType === "rsa" || keyType === "ecdsa";
  return (
    <Dialog open onClose={onClose} size="md" title="Make a key pair" description="The pair is made on the computer, as the account's own files in its .ssh folder. The private key never reaches the server unless you back it up, and then only sealed.">
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          if (name === "" || typed.trim() !== name) return;
          run.mutate(
            { action: "userkey_generate", params: { user: name, keyType, ...(withBits ? { bits: Number(bits) } : {}), backup }, confirm: name },
            {
              onSuccess: () => {
                toast.success(`A key pair was made for ${name}.`);
                onClose();
              },
            },
          );
        }}
      >
        <TextField label="Account" hint="The account on the computer, for example deploy." value={account} onChange={(e) => setAccount(e.target.value)} autoComplete="off" />
        <SelectField label="Type" value={keyType} onChange={(e) => { setKeyType(e.target.value); setBits(e.target.value === "ecdsa" ? "256" : "3072"); }}>
          <option value="ed25519">Ed25519</option>
          <option value="ecdsa">ECDSA</option>
          <option value="rsa">RSA</option>
        </SelectField>
        {withBits && (
          <SelectField label="Size" value={bits} onChange={(e) => setBits(e.target.value)}>
            {(keyType === "rsa" ? ["3072", "4096"] : ["256", "384", "521"]).map((b) => (
              <option key={b} value={b}>{b} bits</option>
            ))}
          </SelectField>
        )}
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" checked={backup && canSeal} disabled={!canSeal} onChange={(e) => setBackup(e.target.checked)} />
          Back the private key up to the keystore
        </label>
        {!canSeal && <p className="text-xs text-muted">The keystore cannot seal a key yet, so no backup is made. See the note above.</p>}
        <TextField label={<>Type <strong className="font-mono text-fg">{name || "the account"}</strong> to confirm</>} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
        <InlineError error={run.error} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose}>Cancel</Button>
          <Button type="submit" variant="primary" loading={run.isPending} disabled={name === "" || typed.trim() !== name}>
            Make the pair
          </Button>
        </div>
      </form>
    </Dialog>
  );
}

function RestorePairDialog({ deviceId, account, onClose }: { deviceId: string; account: string; onClose: () => void }) {
  const run = useSshRun(deviceId);
  const toast = useToast();
  const [other, setOther] = useState(false);
  const backups = useSshBackups(deviceId, other);
  const [keyId, setKeyId] = useState("");
  const [user, setUser] = useState(account);
  const [typed, setTyped] = useState("");
  const list = (backups.data?.keys ?? []).filter((k) => k.kind === "user" && k.credentialId !== null);
  const chosen = list.find((k) => k.id === keyId);
  const name = user.trim();
  return (
    <Dialog open onClose={onClose} size="md" title="Put a backed-up key pair back" description="The private key is read from the keystore, checked against its fingerprint and written into the account's .ssh folder.">
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          if (!chosen || name === "" || typed.trim() !== name) return;
          run.mutate(
            { action: "userkey_restore", params: { user: name, keyId: chosen.id }, confirm: name },
            {
              onSuccess: () => {
                toast.success("The key pair was put back.");
                onClose();
              },
            },
          );
        }}
      >
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" checked={other} onChange={(e) => { setOther(e.target.checked); setKeyId(""); }} />
          From another computer of this organization
        </label>
        {other && <Alert tone="info">Reading another computer's key counts as showing it. It needs the same permission there, and it is recorded.</Alert>}
        <InlineError error={backups.error} />
        <SelectField label="Backup" value={keyId} onChange={(e) => { setKeyId(e.target.value); const k = list.find((x) => x.id === e.target.value); if (k?.linuxUser && name === "") setUser(k.linuxUser); }} disabled={list.length === 0}>
          <option value="">{list.length === 0 ? "No backups to choose from" : "Choose a backup"}</option>
          {list.map((k) => (
            <option key={k.id} value={k.id}>
              {k.linuxUser} {keyTitle(k)} {k.deviceName ? `from ${k.deviceName} ` : ""}({formatDateTime(k.createdAt)})
            </option>
          ))}
        </SelectField>
        <TextField label="Put it back for the account" value={user} onChange={(e) => setUser(e.target.value)} autoComplete="off" />
        <TextField label={<>Type <strong className="font-mono text-fg">{name || "the account"}</strong> to confirm</>} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
        <InlineError error={run.error} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose}>Cancel</Button>
          <Button type="submit" variant="danger" loading={run.isPending} disabled={!chosen || name === "" || typed.trim() !== name}>
            Put the pair back
          </Button>
        </div>
      </form>
    </Dialog>
  );
}
