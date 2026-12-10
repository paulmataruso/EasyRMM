import { Fragment, useState } from "react";
import { ChevronDown, ChevronRight, KeyRound, Trash2 } from "lucide-react";
import { KeyPicker, authorizedLine } from "../../../components/ssh/KeyPicker";
import { ConfirmDialog, Dialog } from "../../../components/Dialog";
import { useToast } from "../../../components/Toast";
import { Alert, Badge, Button, Card, EmptyState, ErrorState, InlineError, Spinner, TableWrap, TextField, TextareaField } from "../../../components/ui";
import type { RowMenuItem } from "../../../nav/RowMenu";
import type { SshPanelProps } from "./SshTab";
import { Fingerprint, useRowMenu, whyNot } from "./parts";
import { sshFailureText, useSshRead, useSshRun } from "./sshApi";
import { keyTitle, type SshKeyLine, type SshUser, type SshUsers } from "./sshTypes";

/** Each account that can sign in, with the keys in its authorized_keys: add one, remove one. */
export function AuthKeysPanel(props: SshPanelProps) {
  const [cursors, setCursors] = useState<number[]>([]);
  const last = cursors[cursors.length - 1];
  return (
    <div className="flex flex-col gap-4">
      {[undefined, ...cursors].map((from) => (
        <UsersPage key={from ?? "first"} {...props} from={from} isLast={from === last} onMore={(n) => setCursors((c) => [...c, n])} />
      ))}
    </div>
  );
}

type Dialogs = { kind: "add"; user: SshUser } | { kind: "remove"; user: SshUser; line: SshKeyLine } | null;
type Row = { user: SshUser; line?: SshKeyLine };

function UsersPage({ device, canChange, from, isLast, onMore }: SshPanelProps & { from: number | undefined; isLast: boolean; onMore: (n: number) => void }) {
  const read = useSshRead<SshUsers>(device.id, "users", from === undefined ? {} : { fromUid: from });
  const [open, setOpen] = useState<Set<string>>(new Set());
  const [dialog, setDialog] = useState<Dialogs>(null);
  const blocked = whyNot({ canChange });

  const items = (r: Row): RowMenuItem[] =>
    r.line
      ? [{ key: "remove", label: "Remove this key…", icon: <Trash2 className="size-4" aria-hidden />, tone: "danger", disabled: blocked !== null, onSelect: () => setDialog({ kind: "remove", user: r.user, line: r.line! }) }]
      : [
          { key: "add", label: "Add a key…", icon: <KeyRound className="size-4" aria-hidden />, disabled: blocked !== null || !r.user.keysFileSupported, onSelect: () => setDialog({ kind: "add", user: r.user }) },
          { key: "keys", label: open.has(r.user.name) ? "Hide its keys" : "Show its keys", onSelect: () => toggle(r.user.name) },
        ];
  const menu = useRowMenu<Row>((r) => (r.line ? `${r.user.name} key` : r.user.name), items);
  const toggle = (name: string) =>
    setOpen((s) => {
      const n = new Set(s);
      if (!n.delete(name)) n.add(name);
      return n;
    });

  if (read.isPending) return <Spinner />;
  if (read.isError) return <ErrorState error={read.error} onRetry={() => void read.refetch()} />;
  const out = read.data;
  if (out.failure) return <Alert tone="danger" title="The accounts could not be read">{sshFailureText(out.failure)}</Alert>;
  const users = out.data?.users ?? [];
  if (from === undefined && users.length === 0) return <Card><EmptyState compact title="No accounts">No account that can sign in was found.</EmptyState></Card>;

  return (
    <Card title={from === undefined ? "Accounts and their authorized keys" : undefined} padded={false}>
      <TableWrap className="rounded-none border-0">
        <table className="table-base">
          <thead>
            <tr>
              <th scope="col">Account</th>
              <th scope="col">Keys</th>
              <th scope="col">State</th>
              <th scope="col" className="hidden md:table-cell">Keys file</th>
              <th scope="col" className="w-10"><span className="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody>
            {users.map((u) => (
              <Fragment key={u.name}>
                <tr {...menu.rowProps({ user: u })}>
                  <td>
                    <Button
                      variant="ghost"
                      size="sm"
                      className="h-auto py-1 font-medium"
                      aria-expanded={open.has(u.name)}
                      icon={open.has(u.name) ? <ChevronDown className="size-4" aria-hidden /> : <ChevronRight className="size-4" aria-hidden />}
                      onClick={() => toggle(u.name)}
                    >
                      {u.name}
                    </Button>
                  </td>
                  <td>{u.keys.length}</td>
                  <td className="flex flex-wrap gap-1">
                    {u.admin && <Badge tone="accent">Administrator</Badge>}
                    {u.locked && <Badge tone="warn">Locked</Badge>}
                    {u.expired && <Badge tone="warn">Expired</Badge>}
                    {!u.sshAllowed && <Badge>SSH not allowed</Badge>}
                    {!u.keysFileSupported && <Badge tone="warn">Keys elsewhere</Badge>}
                  </td>
                  <td className="hidden text-xs text-muted md:table-cell">{u.keysFile}</td>
                  <td>{menu.trigger({ user: u }, u.name)}</td>
                </tr>
                {open.has(u.name) &&
                  (u.keys.length === 0 ? (
                    <tr key={`${u.name}-none`}>
                      <td colSpan={5} className="text-xs text-muted">{u.name} has no authorized keys.</td>
                    </tr>
                  ) : (
                    u.keys.map((k) => (
                      <tr key={`${u.name}-${k.id}`} {...menu.rowProps({ user: u, line: k })} className="bg-raised/40">
                        <td className="pl-8 text-xs">{k.unparsed ? <Badge tone="warn">Unreadable line</Badge> : keyTitle(k)}</td>
                        <td colSpan={2} className="text-xs">
                          {k.unparsed ? <span className="text-muted">Line {k.id.slice(0, 12)}</span> : <Fingerprint value={k.fingerprint ?? ""} />}
                          {k.comment && <span className="ml-2 text-muted">{k.comment}</span>}
                          {(k.options ?? []).length > 0 && <span className="ml-2 text-muted">{(k.options ?? []).join(", ")}</span>}
                        </td>
                        <td className="hidden md:table-cell" />
                        <td>{menu.trigger({ user: u, line: k }, `${u.name} key`)}</td>
                      </tr>
                    ))
                  ))}
              </Fragment>
            ))}
          </tbody>
        </table>
      </TableWrap>
      {isLast && out.data?.nextFromUid != null && (
        <div className="border-t border-line px-4 py-2">
          <Button size="sm" onClick={() => onMore(out.data!.nextFromUid!)}>
            Load more accounts
          </Button>
        </div>
      )}
      {menu.menu}
      {dialog?.kind === "add" && <AddKeyDialog deviceId={device.id} organizationId={device.organizationId} user={dialog.user} onClose={() => setDialog(null)} />}
      {dialog?.kind === "remove" && <RemoveKeyDialog deviceId={device.id} user={dialog.user} line={dialog.line} onClose={() => setDialog(null)} />}
    </Card>
  );
}

function AddKeyDialog({ deviceId, organizationId, user, onClose }: { deviceId: string; organizationId: string; user: SshUser; onClose: () => void }) {
  const run = useSshRun(deviceId);
  const toast = useToast();
  const [picked, setPicked] = useState("");
  const [line, setLine] = useState("");
  const [typed, setTyped] = useState("");
  const ready = line.trim() !== "" && typed.trim() === user.name;
  return (
    <Dialog open onClose={onClose} title={`Add a key for ${user.name}`} description="The public key is added to the account's authorized keys. It never leaves a private half behind." size="md">
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          if (!ready) return;
          run.mutate(
            { action: "authkey_add", params: { user: user.name, line: line.trim() }, confirm: user.name },
            {
              onSuccess: (data) => {
                const added = (data as { added?: boolean } | null)?.added;
                toast.success(added === false ? "The key was there already." : `The key was added for ${user.name}.`);
                onClose();
              },
            },
          );
        }}
      >
        <KeyPicker
          organizationId={organizationId}
          value={picked}
          onChange={(k) => {
            setPicked(k?.id ?? "");
            if (k) setLine(authorizedLine(k));
          }}
        />
        <TextareaField label="Public key" hint="One line: ssh-ed25519 AAAA… comment. Only from=, expiry-time=, restrict and no-* options are accepted." rows={3} value={line} onChange={(e) => { setLine(e.target.value); setPicked(""); }} spellCheck={false} />
        <TextField label={<>Type <strong className="font-mono text-fg">{user.name}</strong> to confirm</>} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
        <InlineError error={run.error} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose}>Cancel</Button>
          <Button type="submit" variant="primary" loading={run.isPending} disabled={!ready}>
            Add the key
          </Button>
        </div>
      </form>
    </Dialog>
  );
}

function RemoveKeyDialog({ deviceId, user, line, onClose }: { deviceId: string; user: SshUser; line: SshKeyLine; onClose: () => void }) {
  const run = useSshRun(deviceId);
  const toast = useToast();
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`Remove a key from ${user.name}`}
      confirmLabel="Remove the key"
      tone="danger"
      confirmText={user.name}
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          { action: "authkey_remove", params: { user: user.name, id: line.id }, confirm: user.name },
          {
            onSuccess: () => {
              toast.success("The key was removed.");
              onClose();
            },
          },
        )
      }
    >
      {line.unparsed ? "This line does not parse as a key. It is removed by its hash." : <>The key {keyTitle(line)} {line.fingerprint} no longer lets anyone in as {user.name}. If it was the last way in for an administrator, the computer refuses.</>}
    </ConfirmDialog>
  );
}
