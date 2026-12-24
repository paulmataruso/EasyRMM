import { useState } from "react";
import { api } from "../../../../../api/client";
import { useApi, useApiMutation } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Badge, Button, InlineError, TableWrap } from "../../../../../components/ui";
import { formatRelative } from "../../../../../lib/format";
import { CLOSE_REASONS } from "./contract.gen";
import { hostSessionsPath, openFailure } from "./useOpenSession";

/** One row of the host's session list (the server's `relay.Session`). */
export interface AccessSession {
  id: string;
  vmId: string;
  vmName: string;
  kind: "console" | "guest_rdp";
  state: "pending" | "open" | "closed";
  /** "native" is the operator's own Remote Desktop app through the gateway (ADR-0107); older servers send none. */
  front?: "browser" | "native";
  /** Where a native session's Remote Desktop app connected from, once it has. */
  clientAddress?: string | null;
  addressMismatch?: boolean;
  operator: string;
  mine: boolean;
  guestAddress: string | null;
  guestPort: number | null;
  createdAt: string;
  openedAt: string | null;
  closedAt: string | null;
  closeReason: string | null;
  endsAt?: string;
}

export const KIND_TEXT: Record<AccessSession["kind"], string> = { console: "Hyper-V VM Console", guest_rdp: "Hyper-V Guest RDP" };
/** The kind column: native sessions (the downloaded .rdp opened in the Remote Desktop app) are marked "(app)". */
export function kindText(s: Pick<AccessSession, "kind" | "front">): string {
  return s.front === "native" ? `${KIND_TEXT[s.kind]} (.RDP File)` : KIND_TEXT[s.kind];
}
/** Where a session in the Remote Desktop app connected from, or "" when the server has none (a browser session, or not yet). */
export function fromText(s: Pick<AccessSession, "clientAddress" | "addressMismatch">): string {
  if (!s.clientAddress) return "";
  return s.addressMismatch ? `from ${s.clientAddress} (not the address the file was downloaded from)` : `from ${s.clientAddress}`;
}
const STATE_TEXT: Record<AccessSession["state"], string> = { pending: "Starting", open: "Open", closed: "Ended" };

/** How often the list reads again while a session is open or starting. */
export const SESSIONS_POLL_MS = 5_000;
const IDLE_POLL_MS = 30_000;

/** The sessions of a host (open and recent), for the Tasks section. Null items means there is nothing to show. */
export function useSessions(device: Device) {
  return useApi<{ items: AccessSession[] }>(hostSessionsPath(device.id), undefined, {
    refetchInterval: (d) => (d?.items.some((s) => s.state !== "closed") ? SESSIONS_POLL_MS : IDLE_POLL_MS),
  });
}

/** Whether a person may end a session: its opener, or anyone with the right to manage the host (the server decides again). */
export function canEnd(s: Pick<AccessSession, "mine" | "state">, canManage: boolean): boolean {
  return s.state !== "closed" && (s.mine || canManage);
}

function endedText(reason: string | null): string {
  return CLOSE_REASONS.find((r) => r.reason === reason)?.text ?? "Ended.";
}

/**
 * Who has a console or remote desktop session open through this host, and which VM, how it started and when it ends, with End
 * for anyone allowed to (ADR-0104). Ended sessions stay in the list for a while with the reason.
 */
export function SessionsSection({ device, sessions }: { device: Device; sessions: AccessSession[] }) {
  const { canAt } = useAuth();
  const canManage = canAt("hyperv.manage", { organizationId: device.organizationId, siteId: device.siteId });
  const [error, setError] = useState<string | null>(null);
  const end = useApiMutation((id: string) => api.del(`${hostSessionsPath(device.id)}/${id}`), {
    invalidate: [hostSessionsPath(device.id)],
    onSuccess: () => setError(null),
  });
  return (
    <section aria-label="Sessions">
      <h3 className="mb-1 text-sm font-semibold">Sessions</h3>
      <p className="mb-2 text-xs text-muted">Consoles and remote desktop sessions open through this host. Ending one disconnects the person.</p>
      {error && <InlineError error={new Error(error)} />}
      <TableWrap>
        <table className="table-base">
          <thead>
            <tr>
              <th scope="col">Who</th>
              <th scope="col">Virtual machine</th>
              <th scope="col" className="hidden sm:table-cell">Kind</th>
              <th scope="col">State</th>
              <th scope="col" className="hidden md:table-cell">Started</th>
              <th scope="col" className="hidden md:table-cell">Ends</th>
              <th scope="col"><span className="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody>
            {sessions.map((s) => (
              <tr key={s.id}>
                <td>
                  {s.operator || "—"}{s.mine && <span className="text-muted"> (you)</span>}
                  {s.clientAddress && <div className="text-xs text-muted">{fromText(s)}</div>}
                </td>
                <td>
                  {s.vmName}
                  {s.kind === "guest_rdp" && s.guestAddress && <div className="font-mono text-xs text-muted">{s.guestAddress}:{s.guestPort ?? 3389}</div>}
                </td>
                <td className="hidden sm:table-cell">{kindText(s)}</td>
                <td>
                  <Badge tone={s.state === "open" ? "ok" : s.state === "pending" ? "info" : "neutral"} title={s.state === "closed" ? endedText(s.closeReason) : undefined}>
                    {STATE_TEXT[s.state]}
                  </Badge>
                  {s.state === "closed" && <div className="mt-1 max-w-xs text-xs text-muted">{endedText(s.closeReason)}</div>}
                </td>
                <td className="hidden md:table-cell">{formatRelative(s.openedAt ?? s.createdAt)}</td>
                <td className="hidden md:table-cell">{s.state !== "closed" && s.endsAt ? formatRelative(s.endsAt) : "—"}</td>
                <td className="text-right">
                  {canEnd(s, canManage) && (
                    <Button size="sm" variant="danger-ghost" onClick={() => end.mutate(s.id, { onError: (e) => setError(openFailure(e)) })} disabled={end.isPending} aria-label={`End the ${kindText(s).toLowerCase()} of ${s.vmName} by ${s.operator}`}>
                      End
                    </Button>
                  )}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </TableWrap>
    </section>
  );
}
