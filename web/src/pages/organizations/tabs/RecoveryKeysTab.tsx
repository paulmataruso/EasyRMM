import { api } from "../../../api/client";
import { useApi, useApiMutation } from "../../../api/hooks";
import type { KeystoreNotice, KeystoreOrgSettings, RetiredEscrowKey } from "../../../api/types";
import { useAuth } from "../../../auth/AuthContext";
import { KeystoreAlerts } from "../../../components/KeystoreAlerts";
import { useToast } from "../../../components/Toast";
import { useState } from "react";
import { ConfirmDialog } from "../../../components/Dialog";
import {
  Alert,
  Button,
  Card,
  EmptyState,
  ErrorState,
  InlineError,
  Spinner,
  TableWrap,
} from "../../../components/ui";
import { formatDateTime } from "../../../lib/format";
import type { LevelTabProps } from "../levelTabs";

/**
 * The "Recovery keys" tab of an organization (ADR-0081, ADR-0072): its keystore settings, the notices of every read of a
 * disk recovery key, and the keystore alerts that concern it. The two-person switch is off until an organization turns it
 * on; the console recommends it.
 */
export function RecoveryKeysTab({ level, id }: LevelTabProps) {
  if (level !== "organization") return null;
  return (
    <div className="flex flex-col gap-4">
      <SettingsCard id={id} />
      <EscrowKeyCard id={id} />
      <Card title="Keystore alerts">
        <KeystoreAlerts organizationId={id} canResolve />
      </Card>
      <NoticesCard id={id} />
    </div>
  );
}

function SettingsCard({ id }: { id: string }) {
  const toast = useToast();
  const path = `/organizations/${id}/keystore-settings`;
  const q = useApi<KeystoreOrgSettings>(path);
  const set = useApiMutation(
    (v: { twoPerson: boolean } | { luksEscrow: boolean }) =>
      api.put<KeystoreOrgSettings>(path, v),
    {
      invalidate: [path, "/audit"],
      onSuccess: () => toast.success("Saved."),
    },
  );
  return (
    <Card title="Recovery key reads">
      <div className="flex max-w-2xl flex-col gap-3.5">
        <p className="text-sm text-muted">
          A person with the Recovery Key Reader add-on may read a device&apos;s
          disk recovery key after giving a reason and confirming with their
          second factor. Your administrators are told of every read.
        </p>
        {q.isPending ? (
          <Spinner />
        ) : q.isError ? (
          <ErrorState error={q.error} onRetry={() => void q.refetch()} compact />
        ) : (
          <>
            <label className="flex items-start gap-2.5 text-sm">
              <input
                type="checkbox"
                className="mt-0.5 size-4 accent-accent"
                checked={q.data.twoPerson}
                disabled={set.isPending}
                onChange={(e) => set.mutate({ twoPerson: e.target.checked })}
              />
              <span>
                <span className="font-medium text-fg">
                  Ask a second person to approve each read
                </span>
                <span className="block text-xs text-muted">
                  Off by default. We recommend turning it on: no one then reads
                  a key alone. It needs at least two people with the Recovery
                  Key Approver add-on here (now {q.data.approvers}) and asks
                  for your second factor.
                </span>
              </span>
            </label>
            <label className="flex items-start gap-2.5 text-sm">
              <input
                type="checkbox"
                className="mt-0.5 size-4 accent-accent"
                checked={q.data.luksEscrow}
                disabled={set.isPending}
                onChange={(e) => set.mutate({ luksEscrow: e.target.checked })}
              />
              <span>
                <span className="font-medium text-fg">
                  Escrow the keys of encrypted Linux volumes (LUKS)
                </span>
                <span className="block text-xs text-muted">
                  Off by default. Turning it on lets the agent add a key slot
                  to each encrypted Linux volume it can unlock by itself, and
                  keep that key in the keystore. It writes to the disk&apos;s
                  header and asks for your second factor.
                </span>
              </span>
            </label>
            {!q.data.twoPerson && (
              <Alert tone="info">
                Reads here are decided by one person. Turn the switch on to
                require a second.
              </Alert>
            )}
          </>
        )}
        <InlineError error={set.error} />
      </div>
    </Card>
  );
}

/**
 * The organization's escrow key and its rotation (ADR-0081 section 10). A new key is made, agents get it at their next
 * heartbeat, and the keystore re-seals every record to it inside itself; the old key is kept until every record has
 * moved. It asks for your second factor.
 */
function EscrowKeyCard({ id }: { id: string }) {
  const toast = useToast();
  const path = `/organizations/${id}/keystore-settings`;
  const q = useApi<KeystoreOrgSettings>(path, undefined, { refetchInterval: 15_000 });
  const [asking, setAsking] = useState(false);
  const rotate = useApiMutation(
    () => api.post<KeystoreOrgSettings>(`/organizations/${id}/keystore/rotate-key`),
    {
      invalidate: [path, "/audit"],
      onSuccess: () => {
        setAsking(false);
        toast.success("A new escrow key was made. The records are moving to it.");
      },
    },
  );
  const [destroying, setDestroying] = useState<RetiredEscrowKey | null>(null);
  const destroy = useApiMutation(
    (keyId: string) => api.post<KeystoreOrgSettings>(`/organizations/${id}/keystore/retired-keys/${keyId}/destroy`),
    {
      invalidate: [path, "/audit"],
      onSuccess: () => {
        setDestroying(null);
        toast.success("The old escrow key was destroyed.");
      },
    },
  );
  const key = q.data?.key;
  const retiredWhy = (k: RetiredEscrowKey) =>
    k.records > 0
      ? `${k.records} recovery ${k.records === 1 ? "key is" : "keys are"} still sealed to it.`
      : k.destroyableAfter
        ? `Kept until ${formatDateTime(k.destroyableAfter)}, in case a backup needs it.`
        : "Its records are still moving.";
  return (
    <Card title="Escrow key">
      <div className="flex max-w-2xl flex-col gap-3 text-sm">
        <p className="text-muted">
          Each device seals its recovery keys to this organization&apos;s escrow
          key before they leave it. Rotating makes a new one; nothing is lost,
          and the old key is kept, wrapped, until every record has moved to the
          new one.
        </p>
        {q.isPending ? (
          <Spinner />
        ) : q.isError ? (
          <ErrorState error={q.error} onRetry={() => void q.refetch()} compact />
        ) : !key ? (
          <p className="text-muted">
            The key is made when the first device here escrows a key.
          </p>
        ) : (
          <>
            <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1">
              <dt className="text-muted">Version</dt>
              <dd>v{key.version}</dd>
              <dt className="text-muted">Protected by</dt>
              <dd>keystore key v{key.kekVersion}</dd>
              <dt className="text-muted">Older keys kept</dt>
              <dd>{key.retired}</dd>
              <dt className="text-muted">Records still to move</dt>
              <dd>{key.toMove}</dd>
            </dl>
            <div>
              <Button variant="secondary" onClick={() => setAsking(true)}>
                Rotate the escrow key
              </Button>
            </div>
            {(key.retiredKeys ?? []).length > 0 && (
              <ul className="flex flex-col gap-2">
                {(key.retiredKeys ?? []).map((k) => (
                  <li key={k.id} className="flex flex-wrap items-center gap-3">
                    <span>Old key v{k.version}</span>
                    <Button variant="danger-ghost" size="sm" disabled={!k.destroyable} onClick={() => setDestroying(k)}>
                      Destroy old key v{k.version}
                    </Button>
                    {!k.destroyable && <span className="text-xs text-muted">{retiredWhy(k)}</span>}
                  </li>
                ))}
              </ul>
            )}
          </>
        )}
      </div>
      <ConfirmDialog
        open={destroying !== null}
        onClose={() => setDestroying(null)}
        onConfirm={() => destroying && destroy.mutate(destroying.id)}
        title={destroying ? `Destroy old escrow key v${destroying.version}?` : ""}
        confirmLabel="Destroy key"
        tone="danger"
        loading={destroy.isPending}
        error={destroy.error}
      >
        The key is removed for good. A backup made while it was in use can no longer be opened with it. Nothing now
        depends on it. This asks for your second factor.
      </ConfirmDialog>
      <ConfirmDialog
        open={asking}
        onClose={() => setAsking(false)}
        onConfirm={() => rotate.mutate()}
        title="Rotate the escrow key?"
        confirmLabel="Rotate"
        loading={rotate.isPending}
        error={rotate.error}
      >
        A new key is made and the devices of this organization get it at their
        next check-in. The keystore re-seals the existing recovery keys to it;
        no key is shown to anyone. This asks for your second factor.
      </ConfirmDialog>
    </Card>
  );
}

function NoticesCard({ id }: { id: string }) {
  const { can } = useAuth();
  const q = useApi<{ notices: KeystoreNotice[] }>("/keystore/notices", undefined, {
    staleTime: 15_000,
  });
  if (!can("user.manage")) return null;
  const rows = (q.data?.notices ?? []).filter((n) => n.organizationId === id);
  return (
    <Card title="Recovery key reads" padded={false}>
      {q.isPending ? (
        <div className="p-4">
          <Spinner />
        </div>
      ) : q.isError ? (
        <div className="p-4">
          <ErrorState error={q.error} onRetry={() => void q.refetch()} compact />
        </div>
      ) : rows.length === 0 ? (
        <EmptyState title="No recovery key has been read" compact>
          Each read appears here with who read it, which device and why. The key
          itself is never shown.
        </EmptyState>
      ) : (
        <TableWrap>
          <table className="w-full text-sm">
            <thead>
              <tr className="border-b border-line text-left text-xs text-muted">
                <th className="px-4 py-2 font-medium">When</th>
                <th className="px-4 py-2 font-medium">Device</th>
                <th className="px-4 py-2 font-medium">Read by</th>
                <th className="px-4 py-2 font-medium">Approved by</th>
                <th className="px-4 py-2 font-medium">Reason</th>
              </tr>
            </thead>
            <tbody>
              {rows.map((n) => (
                <tr key={n.id} className="border-b border-line last:border-0">
                  <td className="whitespace-nowrap px-4 py-2 align-top">
                    {formatDateTime(n.at)}
                  </td>
                  <td className="px-4 py-2 align-top">{n.device}</td>
                  <td className="px-4 py-2 align-top">{n.by}</td>
                  <td className="px-4 py-2 align-top text-muted">
                    {n.approver || "-"}
                  </td>
                  <td className="px-4 py-2 align-top">{n.reason}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
    </Card>
  );
}
