import { useState } from "react";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, ErrorState, InlineError, Spinner, TableWrap, TextField } from "../../components/ui";
import { formatDateTime } from "../../lib/format";

export interface NamePair {
  console: string;
  mesh?: string;
}

export interface NameMove {
  id: string;
  generation: number;
  from: NamePair;
  to: NamePair;
  startedAt: string;
  via: string;
  movedBackAt?: string;
}

export interface NamesStatus {
  primary: NamePair;
  moves: NameMove[];
  generation: number;
  addresses: string[];
  devices: { moved: number; total: number };
}

/** The last move that has not been moved back, if any: the one "Move back" undoes. */
export function openMove(moves: NameMove[]): NameMove | undefined {
  return [...moves].reverse().find((m) => !m.movedBackAt);
}

/** The addresses a move can go to: every configured one and every one a move used, but not the primary. */
export function targets(s: NamesStatus): string[] {
  const all = new Set<string>(s.addresses);
  for (const m of s.moves) {
    all.add(m.from.console);
    all.add(m.to.console);
  }
  all.delete(s.primary.console);
  return [...all];
}

/**
 * Settings > Names (ADR-0061): the console name agents use, a move of every agent to another name this server serves, a
 * move back, how many devices have followed, and the moves so far. Starting or reversing a move asks for a step-up (the
 * api client opens the dialog on `step_up_required`).
 */
export function NamesPage() {
  const toast = useToast();
  const q = useApi<NamesStatus>("/settings/names", undefined, { refetchInterval: 10_000 });
  const [address, setAddress] = useState("");
  const [mesh, setMesh] = useState("");
  const [confirm, setConfirm] = useState<"move" | "back" | null>(null);
  const refresh = ["/settings/names", "/audit", "/devices"];
  const start = useApiMutation((b: NamePair) => api.post("/settings/names/move", b), {
    invalidate: refresh,
    onSuccess: () => {
      setConfirm(null);
      setAddress("");
      setMesh("");
      toast.success("The move has started. Each agent follows at its next check-in.");
    },
  });
  const back = useApiMutation(() => api.post("/settings/names/move-back", {}), {
    invalidate: refresh,
    onSuccess: () => {
      setConfirm(null);
      toast.success("Moving back. Each agent follows at its next check-in.");
    },
  });
  if (q.isPending) return <Spinner />;
  if (q.isError) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;
  const s = q.data;
  const open = openMove(s.moves);
  const offered = targets(s);
  const { moved, total } = s.devices;
  const percent = total === 0 ? 0 : Math.round((moved / total) * 100);
  const valid = address.trim().startsWith("https://");

  return (
    <div className="space-y-4">
      <Card title="Names">
        <div className="flex flex-col gap-3 text-sm">
          <p>
            Agents use <strong data-testid="primary-name">{s.primary.console}</strong>
            {s.primary.mesh && (
              <>
                {" "}
                and remote access on <strong>{s.primary.mesh}</strong>
              </>
            )}
            .
          </p>
          <div>
            <p className="text-muted">Addresses this server answers on</p>
            <ul className="mt-1 flex flex-wrap gap-2">
              {s.addresses.map((a) => (
                <li key={a}>
                  <Badge tone={a === s.primary.console ? "ok" : "neutral"}>{a}</Badge>
                </li>
              ))}
            </ul>
          </div>
          <div aria-live="polite">
            <p>
              <strong>{moved}</strong> of <strong>{total}</strong> devices have checked in on {s.primary.console}
              {total > 0 && <span className="text-muted"> ({percent}%)</span>}.
            </p>
            {total > 0 && (
              <div className="mt-1 h-2 max-w-md overflow-hidden rounded bg-subtle" role="progressbar" aria-valuemin={0} aria-valuemax={total} aria-valuenow={moved} aria-label="Devices moved">
                <div className="h-full bg-accent" style={{ width: `${percent}%` }} />
              </div>
            )}
          </div>
        </div>
      </Card>

      <Card title="Move to a new name">
        <form
          className="flex max-w-xl flex-col gap-3 text-sm"
          onSubmit={(e) => {
            e.preventDefault();
            if (valid) setConfirm("move");
          }}
        >
          <TextField
            label="Console address"
            value={address}
            onChange={(e) => setAddress(e.target.value)}
            list="name-targets"
            placeholder="https://rmm.example.com"
            hint="A name this server already serves agents on. Add the name first under Certificates."
          />
          <datalist id="name-targets">
            {offered.map((a) => (
              <option key={a} value={a} />
            ))}
          </datalist>
          <TextField label="Remote access address (optional)" value={mesh} onChange={(e) => setMesh(e.target.value)} placeholder="https://mesh.example.com" />
          <InlineError error={start.error} />
          <div className="flex flex-wrap gap-2">
            <Button type="submit" variant="primary" disabled={!valid || start.isPending}>
              Move to…
            </Button>
            <Button type="button" disabled={!open || back.isPending} onClick={() => setConfirm("back")}>
              Move back
            </Button>
          </div>
          {!open && <p className="text-muted">There is no move to move back.</p>}
          <InlineError error={back.error} />
        </form>
      </Card>

      <Card title="History">
        {s.moves.length === 0 ? (
          <p className="text-sm text-muted">No move yet.</p>
        ) : (
          <TableWrap>
            <table className="w-full text-left text-sm">
              <thead>
                <tr>
                  <th className="py-1 pr-3">Started</th>
                  <th className="py-1 pr-3">From</th>
                  <th className="py-1 pr-3">To</th>
                  <th className="py-1">State</th>
                </tr>
              </thead>
              <tbody>
                {[...s.moves].reverse().map((m) => (
                  <tr key={m.id}>
                    <td className="whitespace-nowrap py-1 pr-3">{formatDateTime(m.startedAt)}</td>
                    <td className="break-all py-1 pr-3">{m.from.console}</td>
                    <td className="break-all py-1 pr-3">{m.to.console}</td>
                    <td className="py-1">{m.movedBackAt ? <Badge tone="neutral">Moved back {formatDateTime(m.movedBackAt)}</Badge> : <Badge tone="ok">Current</Badge>}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>

      {s.moves.length > 0 && open === undefined && <Alert tone="info">Every move has been moved back.</Alert>}

      <ConfirmDialog
        open={confirm === "move"}
        onClose={() => setConfirm(null)}
        onConfirm={() => start.mutate({ console: address.trim(), ...(mesh.trim() ? { mesh: mesh.trim() } : {}) })}
        title={`Move every agent to ${address.trim()}?`}
        confirmLabel="Start the move"
        loading={start.isPending}
        error={start.error}
      >
        <p>
          Each agent is told at its next check-in and switches only after the new address proves it is this server. The old name keeps working, so you can move
          back. You will be asked to confirm it is you.
        </p>
      </ConfirmDialog>
      <ConfirmDialog
        open={confirm === "back" && open !== undefined}
        onClose={() => setConfirm(null)}
        onConfirm={() => back.mutate(undefined)}
        title={open ? `Move agents back to ${open.from.console}?` : ""}
        confirmLabel="Move back"
        loading={back.isPending}
        error={back.error}
      >
        <p>Agents that moved are told to return at their next check-in.</p>
      </ConfirmDialog>
    </div>
  );
}
