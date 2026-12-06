import { useEffect, useRef, useState, type FormEvent } from "react";
import { Copy, Download, Eye, KeyRound, Pencil, Plus, Send, Trash2, Upload } from "lucide-react";
import { api, ApiError, saveDownload } from "../../../api/client";
import { useApi, useApiMutation, useList } from "../../../api/hooks";
import type { Device } from "../../../api/types";
import { useAuth } from "../../../auth/AuthContext";
import { Dialog } from "../../../components/Dialog";
import { KeystoreNotice } from "../../../components/keystore/KeystoreNotice";
import { REVEAL_SECONDS } from "../../../components/keystore/RevealSecretDialog";
import { useKeystoreReadiness } from "../../../components/keystore/useKeystoreReadiness";
import { useToast } from "../../../components/Toast";
import { Alert, Badge, Button, Card, EmptyState, ErrorState, InlineError, SelectField, Spinner, TableWrap, TextareaField, TextField } from "../../../components/ui";
import { formatDateTime } from "../../../lib/format";
import type { RowMenuItem } from "../../../nav/RowMenu";
import { Fingerprint, useRowMenu } from "../../devices/ssh/parts";
import { keyTitle } from "../../devices/ssh/sshTypes";
import type { LevelTabProps } from "../levelTabs";

/** A key of the organization's library (ADR-0102). The private half is never part of it. */
export interface LibraryEntry {
  id: string;
  organizationId: string;
  name: string;
  keyType: string;
  bits: number;
  fingerprint: string;
  publicKey: string;
  comment: string;
  origin: string;
  hasPrivate: boolean;
  createdBy: string;
  createdAt: string;
}

type Dialogs =
  | { kind: "generate" }
  | { kind: "import" }
  | { kind: "rename"; key: LibraryEntry }
  | { kind: "delete"; key: LibraryEntry }
  | { kind: "reveal"; key: LibraryEntry; download: boolean }
  | { kind: "deploy"; key: LibraryEntry }
  | null;

const ORIGIN: Record<string, string> = { generated: "Made here", imported: "Imported" };

/**
 * The "SSH keys" tab of an organization (ADR-0102): the library of key pairs and public keys the organization keeps.
 * Private halves are sealed in the keystore. Showing or downloading one needs the right to harden here, the second
 * factor, the key's name typed and a reason, and is recorded.
 */
export function SshKeysTab({ level, id }: LevelTabProps) {
  const { canAt } = useAuth();
  if (level !== "organization") return null;
  if (!canAt("device.harden", { organizationId: id })) return <NoAccess />;
  return <Library id={id} />;
}

function NoAccess() {
  return (
    <Card title="SSH keys">
      <EmptyState compact title="No access to the key library">
        The key library is kept for the whole organization. It is shown to people who may harden this organization&apos;s computers. Ask an administrator of the organization for access.
      </EmptyState>
    </Card>
  );
}

function Library({ id }: { id: string }) {
  const q = useApi<{ keys: LibraryEntry[] }>(`/organizations/${id}/ssh-keys`);
  const readiness = useKeystoreReadiness(id).data;
  const toast = useToast();
  const [dialog, setDialog] = useState<Dialogs>(null);
  const canOpen = readiness?.canOpen === true;
  const copy = (text: string) =>
    navigator.clipboard.writeText(text).then(
      () => toast.success("The public key was copied."),
      () => toast.error("Your browser would not copy it."),
    );

  const items = (k: LibraryEntry): RowMenuItem[] => [
    { key: "copy", label: "Copy the public key", icon: <Copy className="size-4" aria-hidden />, onSelect: () => void copy(k.publicKey) },
    { key: "deploy", label: "Add to a computer…", icon: <Send className="size-4" aria-hidden />, onSelect: () => setDialog({ kind: "deploy", key: k }) },
    {
      key: "show",
      label: "Show the private key…",
      icon: <Eye className="size-4" aria-hidden />,
      disabled: !k.hasPrivate || !canOpen,
      onSelect: () => setDialog({ kind: "reveal", key: k, download: false }),
    },
    {
      key: "download",
      label: "Download the private key…",
      icon: <Download className="size-4" aria-hidden />,
      disabled: !k.hasPrivate || !canOpen,
      onSelect: () => setDialog({ kind: "reveal", key: k, download: true }),
    },
    { key: "rename", label: "Rename…", icon: <Pencil className="size-4" aria-hidden />, onSelect: () => setDialog({ kind: "rename", key: k }) },
    { key: "delete", label: "Delete…", icon: <Trash2 className="size-4" aria-hidden />, tone: "danger", onSelect: () => setDialog({ kind: "delete", key: k }) },
  ];
  const menu = useRowMenu<LibraryEntry>((k) => k.name, items);

  if (q.isPending) return <Spinner />;
  if (q.isError) {
    if (q.error instanceof ApiError && q.error.status === 403) return <NoAccess />;
    return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;
  }
  const keys = q.data.keys;
  const close = () => setDialog(null);
  return (
    <div className="flex flex-col gap-4">
      <KeystoreNotice organizationId={id} />
      <Card
        title="SSH keys"
        padded={false}
        actions={
          <>
            <Button size="sm" variant="primary" icon={<Plus className="size-4" aria-hidden />} onClick={() => setDialog({ kind: "generate" })}>
              Make a key
            </Button>
            <Button size="sm" icon={<Upload className="size-4" aria-hidden />} onClick={() => setDialog({ kind: "import" })}>
              Import a key
            </Button>
          </>
        }
      >
        {keys.length === 0 ? (
          <EmptyState compact title="No keys yet" icon={<KeyRound className="size-6" aria-hidden />}>
            Make a key pair or import one. Add its public key to the computers that should accept it.
          </EmptyState>
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Name</th>
                  <th scope="col">Type</th>
                  <th scope="col">Fingerprint</th>
                  <th scope="col">Private key</th>
                  <th scope="col" className="hidden md:table-cell">Added</th>
                  <th scope="col" className="w-10"><span className="sr-only">Actions</span></th>
                </tr>
              </thead>
              <tbody>
                {keys.map((k) => (
                  <tr key={k.id} {...menu.rowProps(k)}>
                    <td>
                      <span className="font-medium text-fg">{k.name}</span>
                      {k.comment && <span className="block text-xs text-muted">{k.comment}</span>}
                    </td>
                    <td>{keyTitle(k)}</td>
                    <td><Fingerprint value={k.fingerprint} /></td>
                    <td>{k.hasPrivate ? <Badge tone="ok">Sealed in the keystore</Badge> : <Badge>Public key only</Badge>}</td>
                    <td className="hidden text-xs text-muted md:table-cell">
                      {ORIGIN[k.origin] ?? k.origin}, {formatDateTime(k.createdAt)}
                    </td>
                    <td>{menu.trigger(k, k.name)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      {menu.menu}
      {dialog?.kind === "generate" && <GenerateDialog orgId={id} onClose={close} />}
      {dialog?.kind === "import" && <ImportDialog orgId={id} onClose={close} />}
      {dialog?.kind === "rename" && <RenameDialog orgId={id} entry={dialog.key} onClose={close} />}
      {dialog?.kind === "delete" && <DeleteDialog orgId={id} entry={dialog.key} onClose={close} />}
      {dialog?.kind === "reveal" && <RevealKeyDialog entry={dialog.key} download={dialog.download} onClose={close} />}
      {dialog?.kind === "deploy" && <DeployDialog orgId={id} entry={dialog.key} onClose={close} />}
    </div>
  );
}

const CHANGED = (orgId: string) => [`/organizations/${orgId}/ssh-keys`, "/audit"];

function GenerateDialog({ orgId, onClose }: { orgId: string; onClose: () => void }) {
  const toast = useToast();
  const [name, setName] = useState("");
  const [type, setType] = useState("ed25519");
  const [bits, setBits] = useState("3072");
  const [comment, setComment] = useState("");
  const withBits = type === "rsa" || type === "ecdsa";
  const make = useApiMutation(
    () => api.post(`/organizations/${orgId}/ssh-keys`, { name: name.trim(), type, bits: withBits ? Number(bits) : 0, comment: comment.trim() }),
    { invalidate: CHANGED(orgId), onSuccess: () => { toast.success("The key was made and its private half sealed."); onClose(); } },
  );
  return (
    <Dialog open onClose={onClose} size="md" title="Make a key" description="The pair is made on the server. The private key is sealed in the keystore at once and is shown only to people who ask for it with a reason.">
      <form className="flex flex-col gap-3" onSubmit={(e) => { e.preventDefault(); if (name.trim() !== "") make.mutate(undefined); }}>
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={80} autoComplete="off" required autoFocus />
        <SelectField label="Type" value={type} onChange={(e) => { setType(e.target.value); setBits(e.target.value === "ecdsa" ? "256" : "3072"); }}>
          <option value="ed25519">Ed25519</option>
          <option value="ecdsa">ECDSA</option>
          <option value="rsa">RSA</option>
        </SelectField>
        {withBits && (
          <SelectField label="Size" value={bits} onChange={(e) => setBits(e.target.value)}>
            {(type === "rsa" ? ["3072", "4096"] : ["256", "384", "521"]).map((b) => (
              <option key={b} value={b}>{b} bits</option>
            ))}
          </SelectField>
        )}
        <TextField label="Comment" hint="Optional. It is added after the public key, for example who uses it." value={comment} onChange={(e) => setComment(e.target.value)} maxLength={80} autoComplete="off" />
        <InlineError error={make.error} fields={["name", "type", "bits", "comment"]} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose}>Cancel</Button>
          <Button type="submit" variant="primary" loading={make.isPending} disabled={name.trim() === ""}>Make the key</Button>
        </div>
      </form>
    </Dialog>
  );
}

function ImportDialog({ orgId, onClose }: { orgId: string; onClose: () => void }) {
  const toast = useToast();
  const [name, setName] = useState("");
  const [what, setWhat] = useState<"private" | "public">("public");
  const [text, setText] = useState("");
  const [comment, setComment] = useState("");
  const add = useApiMutation(
    () => api.post(`/organizations/${orgId}/ssh-keys/import`, { name: name.trim(), comment: comment.trim(), ...(what === "private" ? { privateKey: text } : { publicKey: text.trim() }) }),
    {
      invalidate: CHANGED(orgId),
      onSuccess: () => {
        setText("");
        toast.success(what === "private" ? "The key was imported and its private half sealed." : "The public key was imported.");
        onClose();
      },
    },
  );
  const close = () => {
    setText("");
    onClose();
  };
  return (
    <Dialog open onClose={close} size="md" title="Import a key" description="A private key is sealed in the keystore at once and its public half is worked out. A public key alone can be added to computers but never shown back.">
      <form className="flex flex-col gap-3" onSubmit={(e) => { e.preventDefault(); if (name.trim() !== "" && text.trim() !== "") add.mutate(undefined); }}>
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={80} autoComplete="off" required autoFocus />
        <SelectField label="What you have" value={what} onChange={(e) => { setWhat(e.target.value as "private" | "public"); setText(""); }}>
          <option value="public">A public key</option>
          <option value="private">A private key</option>
        </SelectField>
        <TextareaField
          label={what === "private" ? "Private key" : "Public key"}
          hint={what === "private" ? "Paste the whole file, from the BEGIN line to the END line. A key with a passphrase is refused." : "One line, for example ssh-ed25519 AAAA…"}
          value={text}
          onChange={(e) => setText(e.target.value)}
          rows={what === "private" ? 8 : 3}
          spellCheck={false}
          autoComplete="off"
          className="font-mono text-xs"
        />
        <TextField label="Comment" hint="Optional." value={comment} onChange={(e) => setComment(e.target.value)} maxLength={80} autoComplete="off" />
        <InlineError error={add.error} fields={["name", "privateKey", "publicKey", "comment"]} />
        <div className="flex justify-end gap-2">
          <Button onClick={close}>Cancel</Button>
          <Button type="submit" variant="primary" loading={add.isPending} disabled={name.trim() === "" || text.trim() === ""}>Import</Button>
        </div>
      </form>
    </Dialog>
  );
}

function RenameDialog({ orgId, entry, onClose }: { orgId: string; entry: LibraryEntry; onClose: () => void }) {
  const toast = useToast();
  const [name, setName] = useState(entry.name);
  const rename = useApiMutation(() => api.patch(`/ssh-keys/${entry.id}`, { name: name.trim() }), {
    invalidate: CHANGED(orgId),
    onSuccess: () => { toast.success("The key was renamed."); onClose(); },
  });
  return (
    <Dialog open onClose={onClose} size="sm" title={`Rename ${entry.name}`}>
      <form className="flex flex-col gap-3" onSubmit={(e) => { e.preventDefault(); if (name.trim() !== "") rename.mutate(undefined); }}>
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={80} autoComplete="off" required autoFocus />
        <InlineError error={rename.error} fields={["name"]} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose}>Cancel</Button>
          <Button type="submit" variant="primary" loading={rename.isPending} disabled={name.trim() === "" || name.trim() === entry.name}>Rename</Button>
        </div>
      </form>
    </Dialog>
  );
}

function DeleteDialog({ orgId, entry, onClose }: { orgId: string; entry: LibraryEntry; onClose: () => void }) {
  const toast = useToast();
  const [typed, setTyped] = useState("");
  const del = useApiMutation(() => api.post(`/ssh-keys/${entry.id}/delete`, { confirm: typed }), {
    invalidate: CHANGED(orgId),
    onSuccess: () => { toast.success("The key was deleted."); onClose(); },
  });
  return (
    <Dialog open onClose={onClose} size="sm" title={`Delete ${entry.name}`} description="The key leaves the library, and its sealed private half is destroyed. Computers that already have its public key keep accepting it until the line is removed there. Your second factor is asked for.">
      <form className="flex flex-col gap-3" onSubmit={(e) => { e.preventDefault(); if (typed === entry.name) del.mutate(undefined); }}>
        <TextField label={<>Type <strong className="font-mono text-fg">{entry.name}</strong> to confirm</>} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" autoFocus />
        <InlineError error={del.error} fields={["confirm"]} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose}>Cancel</Button>
          <Button type="submit" variant="danger" loading={del.isPending} disabled={typed !== entry.name}>Delete the key</Button>
        </div>
      </form>
    </Dialog>
  );
}

// The last reason typed in this tab, offered again: in memory only.
let lastReason = "";

/**
 * Shows or downloads a library key's private half. It asks why and the key's name, takes the second factor through the
 * console's step-up dialog, and records the read. Like RevealSecretDialog (whose time limit it shares), a shown key
 * lives in this component's state only, is hidden after 30 seconds and is dropped when the dialog closes or the tab is
 * hidden. RevealSecretDialog itself reads a credential by its ID; a library key is read through its own route, which
 * also wants the key's name typed.
 */
function RevealKeyDialog({ entry, download, onClose }: { entry: LibraryEntry; download: boolean; onClose: () => void }) {
  const toast = useToast();
  const [reason, setReason] = useState(lastReason);
  const [typed, setTyped] = useState("");
  const [secret, setSecret] = useState<string | null>(null);
  const [left, setLeft] = useState(REVEAL_SECONDS);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const drop = useRef<() => void>(() => {});
  drop.current = () => setSecret(null);

  useEffect(() => {
    if (secret === null) return;
    const t = window.setInterval(() => setLeft((s) => s - 1), 1000);
    return () => window.clearInterval(t);
  }, [secret]);
  useEffect(() => {
    if (secret !== null && left <= 0) setSecret(null);
  }, [left, secret]);
  useEffect(() => {
    const gone = () => drop.current();
    const hidden = () => {
      if (document.visibilityState === "hidden") gone();
    };
    window.addEventListener("pagehide", gone);
    document.addEventListener("visibilitychange", hidden);
    return () => {
      window.removeEventListener("pagehide", gone);
      document.removeEventListener("visibilitychange", hidden);
      gone();
    };
  }, []);

  const ready = reason.trim() !== "" && typed === entry.name;
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    if (!ready) return;
    setPending(true);
    setError(null);
    lastReason = reason;
    try {
      const body = { reason: reason.trim(), confirm: typed };
      if (download) {
        const text = await api.post<string>(`/ssh-keys/${entry.id}/download`, body);
        saveDownload({ blob: new Blob([text], { type: "application/octet-stream" }), filename: downloadName(entry.keyType) });
        toast.success("The private key was downloaded. Keep the file safe and delete it when done.");
        onClose();
      } else {
        const res = await api.post<{ privateKey: string }>(`/ssh-keys/${entry.id}/reveal`, body);
        setSecret(res.privateKey);
        setLeft(REVEAL_SECONDS);
      }
    } catch (err) {
      setError(err);
    } finally {
      setPending(false);
    }
  };
  const verb = download ? "Download" : "Show";
  return (
    <Dialog open onClose={onClose} size="md" title={`${verb} the private key of ${entry.name}`} description="Your second factor is asked for, and who read it, when and why is recorded.">
      {secret !== null ? (
        <div>
          <p className="mb-1 text-xs text-muted">Hidden in {left} seconds.</p>
          <output aria-label="Private key" className="block max-h-72 overflow-auto rounded border border-line bg-raised p-2 font-mono text-xs break-all whitespace-pre-wrap select-all">
            {secret}
          </output>
          <div className="mt-3 flex gap-2">
            <Button onClick={() => setSecret(null)}>Hide now</Button>
            <Button variant="primary" onClick={onClose}>Done</Button>
          </div>
        </div>
      ) : (
        <form onSubmit={(e) => void submit(e)} className="flex flex-col gap-3">
          <TextField label="Why do you need it?" hint="For example the ticket and the change. At most 200 characters." value={reason} onChange={(e) => setReason(e.target.value)} maxLength={200} required autoFocus />
          <TextField label={<>Type <strong className="font-mono text-fg">{entry.name}</strong> to confirm</>} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
          <InlineError error={error} fields={["reason", "confirm"]} />
          <div className="flex gap-2">
            <Button type="submit" variant="primary" loading={pending} disabled={!ready}>{verb}</Button>
            <Button type="button" onClick={onClose}>Cancel</Button>
          </div>
        </form>
      )}
    </Dialog>
  );
}

function downloadName(keyType: string): string {
  return keyType === "rsa" ? "id_rsa" : keyType === "ecdsa" ? "id_ecdsa" : "id_ed25519";
}

function DeployDialog({ orgId, entry, onClose }: { orgId: string; entry: LibraryEntry; onClose: () => void }) {
  const toast = useToast();
  const devices = useList<Device>("/devices", { organizationId: orgId, limit: 200 });
  const linux = devices.items.filter((d) => d.platform === "linux");
  const [deviceId, setDeviceId] = useState("");
  const [user, setUser] = useState("");
  const deploy = useApiMutation(() => api.post(`/ssh-keys/${entry.id}/deploy`, { deviceId, linuxUser: user.trim() }), {
    invalidate: ["/audit"],
    onSuccess: () => {
      toast.success("The key is being added to the computer. Its SSH tab shows the result.");
      onClose();
    },
  });
  return (
    <Dialog open onClose={onClose} size="md" title={`Add ${entry.name} to a computer`} description="Only the public key is sent. It is added to the account's authorized keys.">
      <form className="flex flex-col gap-3" onSubmit={(e) => { e.preventDefault(); if (deviceId !== "" && user.trim() !== "") deploy.mutate(undefined); }}>
        <SelectField
          label="Computer"
          value={deviceId}
          onChange={(e) => setDeviceId(e.target.value)}
          disabled={devices.isPending || linux.length === 0}
          hint={devices.isPending ? undefined : linux.length === 0 ? "This organization has no Linux computer." : "Linux computers of this organization."}
        >
          <option value="">Choose a computer</option>
          {linux.map((d) => (
            <option key={d.id} value={d.id}>{d.name || d.hostname} ({d.siteName})</option>
          ))}
        </SelectField>
        <TextField label="Account" hint="The account on the computer, for example admin." value={user} onChange={(e) => setUser(e.target.value)} autoComplete="off" />
        <Alert tone="info">One computer at a time. Repeat for each computer that should accept the key.</Alert>
        <InlineError error={deploy.error} fields={["deviceId", "linuxUser"]} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose}>Cancel</Button>
          <Button type="submit" variant="primary" loading={deploy.isPending} disabled={deviceId === "" || user.trim() === ""}>Add the key</Button>
        </div>
      </form>
    </Dialog>
  );
}
