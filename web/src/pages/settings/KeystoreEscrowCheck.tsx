import { Link } from "react-router";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { EscrowCheckProtector, EscrowCheckReport, EscrowCheckResult } from "../../api/types";
import { Alert, Badge, Button, ErrorState, InlineError, Spinner, TableWrap } from "../../components/ui";
import { formatDateTime } from "../../lib/format";

// Recovery keys after a restore (ADR-0081, amended 2026-12-03). After the keystore is restored from its recovery file,
// the server has the keystore open every escrowed key again. This says, per device, which keys are fine and which must
// be escrowed again, and asks the devices to do that. Nothing here is, or can show, a key.

const RESULT: Record<Exclude<EscrowCheckResult, "fine">, { tone: "ok" | "warn" | "danger" | "neutral"; label: string; help: string }> = {
  checking: { tone: "neutral", label: "being checked", help: "The keystore has not opened this key yet." },
  again: { tone: "danger", label: "escrow it again", help: "This key does not open under the restored keystore. The device must send it again." },
  waiting: {
    tone: "warn",
    label: "waiting for the device",
    help: "The device was asked to send this key again. It does so the next time it reports, when it is online.",
  },
  missing: {
    tone: "warn",
    label: "not escrowed",
    help: "The device reports this key and none is kept for it, such as a key made after the restored backup was taken. The device is asked to send it the next time it reports, when it is online.",
  },
  lost: {
    tone: "danger",
    label: "cannot be opened",
    help: "The key that protects this organization's recovery keys was not brought back by the restore. Restore a recovery file that has every key version first; sending the key again cannot help.",
  },
};

const plural = (n: number, one: string, many: string) => `${n} ${n === 1 ? one : many}`;

function Protector({ p }: { p: EscrowCheckProtector }) {
  const r = RESULT[p.result];
  return (
    <li className="flex flex-wrap items-center gap-2">
      <Badge tone={r.tone} title={r.help}>
        {r.label}
      </Badge>
      <span className="text-muted">
        {p.kind === "luks" ? "Linux volume" : "Volume"} {p.volume}
        {p.protector && `, key ${p.protector}`}
      </span>
    </li>
  );
}

/** The report, and the buttons that act on it, for whoever manages platform settings and keeps the keystore open. */
export function KeystoreEscrowCheck({ open }: { open: boolean }) {
  // Asked again while keys are still being checked or the devices have yet to answer.
  const q = useApi<EscrowCheckReport>("/keystore/escrow-check", undefined, {
    refetchInterval: (r) => (r && (r.checking > 0 || r.waiting > 0) ? 10_000 : 60_000),
    staleTime: 5_000,
  });
  const recheck = useApiMutation(() => api.post<{ records: number }>("/keystore/escrow-check"), { invalidate: ["/keystore/escrow-check"] });
  const again = useApiMutation((deviceId?: string) => api.post<{ records: number }>("/keystore/escrow-check/escrow-again", deviceId ? { deviceId } : {}), {
    invalidate: ["/keystore/escrow-check"],
  });

  if (q.isPending) return <Spinner />;
  if (q.isError) return <ErrorState error={q.error} onRetry={() => void q.refetch()} compact />;
  const r = q.data;
  const problems = r.devices.filter((d) => d.protectors.length > 0);
  const busy = recheck.isPending || again.isPending;

  return (
    <div className="flex flex-col gap-3">
      <p className="text-sm text-muted">
        After the keystore is restored from its recovery file, every recovery key kept for a device is opened again to see that it
        still opens. This starts by itself after a restore from this page. After a restore at the host, or any time you want a
        second look, check them here.
      </p>
      {!r.run ? (
        <p className="text-sm">The recovery keys have not been checked again since the keystore was set up here.</p>
      ) : (
        <>
          <div className="flex flex-wrap items-center gap-2 text-sm">
            <Badge tone="ok">{plural(r.fine, "key is fine", "keys are fine")}</Badge>
            {r.checking > 0 && <Badge>{r.checking} being checked</Badge>}
            {r.again > 0 && <Badge tone="danger">{r.again} to escrow again</Badge>}
            {r.waiting > 0 && <Badge tone="warn">{r.waiting} waiting for the device</Badge>}
            {r.lost > 0 && <Badge tone="danger">{r.lost} cannot be opened</Badge>}
            {r.missing > 0 && <Badge tone="warn">{r.missing} not escrowed</Badge>}
            <span className="text-muted">
              {r.run.finishedAt ? `Checked ${formatDateTime(r.run.finishedAt)}` : `Started ${formatDateTime(r.run.startedAt)}`}
              {r.run.reason === "restore" ? ", after a restore" : ""}
            </span>
          </div>
          {r.lost > 0 && (
            <Alert tone="danger" title="Some recovery keys cannot be opened">
              The restore did not bring back a key version these keys depend on. Restore the keystore again with a recovery file that
              has every version. Until then these keys cannot be read.
            </Alert>
          )}
          {problems.length > 0 && (
            <TableWrap>
              <table className="w-full text-sm">
                <caption className="sr-only">Devices with a recovery key that is not fine</caption>
                <thead>
                  <tr className="border-b border-line text-left text-xs text-muted">
                    <th className="px-3 py-2 font-medium">Device</th>
                    <th className="px-3 py-2 font-medium">Organization</th>
                    <th className="px-3 py-2 font-medium">Fine</th>
                    <th className="px-3 py-2 font-medium">Not fine</th>
                    <th className="px-3 py-2 font-medium" />
                  </tr>
                </thead>
                <tbody>
                  {problems.map((d) => (
                    <tr key={d.deviceId} className="border-b border-line align-top last:border-0">
                      <td className="px-3 py-2">
                        <Link className="text-accent hover:underline" to={`/devices/${d.deviceId}`}>
                          {d.device || d.deviceId}
                        </Link>
                      </td>
                      <td className="px-3 py-2">{d.organization}</td>
                      <td className="px-3 py-2">{d.fine}</td>
                      <td className="px-3 py-2">
                        <ul className="flex flex-col gap-1">
                          {d.protectors.map((p) => (
                            <Protector key={`${p.volume}/${p.protector}`} p={p} />
                          ))}
                        </ul>
                      </td>
                      <td className="px-3 py-2">
                        {open && d.protectors.some((p) => p.result === "again") && (
                          <Button variant="secondary" onClick={() => again.mutate(d.deviceId)} disabled={busy}>
                            Ask {d.device || "this device"} to escrow again
                          </Button>
                        )}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </TableWrap>
          )}
          {r.truncated && <p className="text-sm text-muted">More devices have recovery keys than are listed here.</p>}
        </>
      )}
      <div className="flex flex-wrap gap-2">
        <Button variant="secondary" onClick={() => recheck.mutate()} disabled={!open || busy}>
          {recheck.isPending ? "Starting…" : "Check every recovery key again"}
        </Button>
        {open && r.again > 0 && (
          <Button variant="primary" onClick={() => again.mutate(undefined)} disabled={busy}>
            {again.isPending ? "Asking…" : `Ask every device to escrow again (${r.again})`}
          </Button>
        )}
      </div>
      {!open && <p className="text-sm text-muted">The keystore must be open to check the keys.</p>}
      {again.data && (
        <Alert tone="info">
          {again.data.records === 0
            ? "No device had a key to send again."
            : `${plural(again.data.records, "key", "keys")} will be sent again the next time the devices report.`}
        </Alert>
      )}
      <InlineError error={recheck.error ?? again.error} />
    </div>
  );
}
