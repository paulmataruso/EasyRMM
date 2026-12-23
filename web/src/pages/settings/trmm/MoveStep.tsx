import { useEffect, useId, useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { api } from "../../../api/client";
import { pathKey, useApi } from "../../../api/hooks";
import type { AgentDownloads } from "../../../api/types";
import { Alert, Badge, Button, Card, EmptyState, Input, SelectField, TableWrap } from "../../../components/ui";
import { plural } from "../../../lib/format";
import { BASE, keyed, type Confirmation, type Progress, type ProgressComputer, type ProgressSite, type Run } from "./api";
import { CallError, KeyField, useCall } from "./shared";
import { moveReason, OUTCOMES, sortReason } from "./words";

/** A computer an install can be asked for: the server checks each again. */
export function movable(c: ProgressComputer): boolean {
  return (c.sort === "can_move" || c.sort === "offline") && (c.state === "waiting" || c.state === "unreachable") && !c.gone;
}

export function MoveStep({ progress, preselected, onStarted }: { progress: Progress; preselected: string[]; onStarted: (run: Run) => void }) {
  const imp = progress.import;
  const client = useQueryClient();
  const inputId = useId();
  const eligible = progress.sites.flatMap((s) => s.computers.filter(movable));
  const [chosen, setChosen] = useState(() => new Set(eligible.filter((c) => preselected.includes(c.id)).map((c) => c.id)));
  const [typed, setTyped] = useState("");
  // The move's own key: it needs Run Script, and it is dropped as soon as the run has it.
  const [key, setKey] = useState("");
  const [address, setAddress] = useState("");
  const confirm = useCall<Confirmation>();
  const move = useCall<Run>();
  const downloads = useApi<AgentDownloads>("/agent-downloads", undefined, { staleTime: 60_000 });
  const addresses = downloads.data?.addresses ?? [];
  const selectedAddress = address || (addresses.find((a) => a.url === downloads.data?.current) ?? addresses[0])?.url || "";
  const ids = eligible.filter((c) => chosen.has(c.id)).map((c) => c.id);
  const sentence = confirm.data?.sentence;

  // A sentence names the computers it was written for: a new choice needs a new one.
  const chosenKey = ids.join();
  const { reset: resetConfirm } = confirm;
  const { reset: resetMove } = move;
  useEffect(() => {
    resetConfirm();
    resetMove();
    setTyped("");
  }, [chosenKey, resetConfirm, resetMove]);

  async function start() {
    const run = await move.run(() =>
      keyed<Run>("POST", `/${imp.id}/moves`, key.trim(), { computerIds: ids, ...(addresses.length > 1 && { address: selectedAddress }), confirm: typed.trim() }),
    );
    if (!run) return;
    setKey("");
    await client.invalidateQueries({ queryKey: pathKey(BASE) });
    onStarted(run);
  }

  function toggle(list: ProgressComputer[], on: boolean) {
    const next = new Set(chosen);
    for (const c of list) {
      if (on) next.add(c.id);
      else next.delete(c.id);
    }
    setChosen(next);
  }

  if (imp.activeRunId) {
    return <Alert tone="info">A run is moving computers now. Wait for it to end, or stop it, on the Progress step.</Alert>;
  }
  if (eligible.length === 0) {
    return (
      <Card>
        <EmptyState title="No computer is left to move" compact>
          Computers that have moved, or that stay on TacticalRMM, are on the Progress step.
        </EmptyState>
      </Card>
    );
  }
  return (
    <div className="flex flex-col gap-5">
      <Alert tone="info">
        EasyRMM has TacticalRMM install the EasyRMM agent on the computers you choose, using TacticalRMM&rsquo;s Run Script, four at a time. TacticalRMM&rsquo;s own agent stays
        on each computer.
      </Alert>
      {progress.sites.map((s) => (
        <SiteChoice key={s.siteId} site={s} chosen={chosen} toggle={toggle} />
      ))}
      <Card title="Confirm the move">
        <div className="max-w-2xl space-y-3">
          {!sentence && (
            <>
              <p className="text-sm text-muted">{plural(ids.length, "computer")} chosen.</p>
              <Button onClick={() => void confirm.run(() => api.post<Confirmation>(`${BASE}/${imp.id}/moves/confirmation`, { computerIds: ids }))} loading={confirm.pending} disabled={ids.length === 0}>
                Continue
              </Button>
              <CallError error={confirm.error} />
            </>
          )}
          {sentence && (
            <form
              className="space-y-3"
              onSubmit={(e) => {
                e.preventDefault();
                if (typed.trim() === sentence && key.trim()) void start();
              }}
            >
              <p className="rounded-md border border-line bg-raised px-3 py-2 text-sm font-medium">{sentence}</p>
              <div className="flex flex-col gap-1">
                <label htmlFor={inputId} className="text-xs font-medium text-muted">
                  Type the sentence above exactly
                </label>
                <Input id={inputId} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" spellCheck={false} />
              </div>
              <KeyField
                value={key}
                onChange={setKey}
                label="API key with Run Script"
                hint="Use a second key that may Run Script and expires after a day. The server keeps it in memory for this run only, two hours at most."
              />
              {addresses.length > 1 && (
                <SelectField label="Address the computers install from" value={selectedAddress} onChange={(e) => setAddress(e.target.value)}>
                  {addresses.map((a) => (
                    <option key={a.url} value={a.url}>
                      {a.url}
                    </option>
                  ))}
                </SelectField>
              )}
              <CallError error={move.error} />
              <Button type="submit" variant="primary" loading={move.pending} disabled={typed.trim() !== sentence || !key.trim()}>
                Move {plural(ids.length, "computer")}
              </Button>
            </form>
          )}
        </div>
      </Card>
    </div>
  );
}

function SiteChoice({ site, chosen, toggle }: { site: ProgressSite; chosen: Set<string>; toggle: (list: ProgressComputer[], on: boolean) => void }) {
  const all = site.computers.filter(movable);
  if (all.length === 0) return null;
  const groups = [
    { label: "Can move", list: all.filter((c) => c.sort === "can_move") },
    { label: "Offline in TRMM", list: all.filter((c) => c.sort === "offline") },
  ].filter((g) => g.list.length > 0);
  return (
    <Card title={`${site.organizationName} / ${site.name}`} padded={false}>
      <TableWrap className="rounded-none border-0">
        <table className="table-base">
          <thead>
            <tr>
              <th>Computer</th>
              <th>Operating system</th>
              <th>Last try</th>
            </tr>
          </thead>
          {groups.map((g) => {
            const n = g.list.filter((c) => chosen.has(c.id)).length;
            return (
              <tbody key={g.label}>
                <tr>
                  <td colSpan={3} className="bg-raised">
                    <label className="flex items-center gap-2 text-xs font-semibold">
                      <input
                        type="checkbox"
                        checked={n === g.list.length}
                        ref={(el) => {
                          if (el) el.indeterminate = n > 0 && n < g.list.length;
                        }}
                        onChange={(e) => toggle(g.list, e.target.checked)}
                        aria-label={`All ${g.label} in ${site.name}`}
                      />
                      {g.label}
                    </label>
                  </td>
                </tr>
                {g.list.map((c) => (
                  <tr key={c.id}>
                    <td>
                      <label className="flex items-center gap-2">
                        <input type="checkbox" checked={chosen.has(c.id)} onChange={(e) => toggle([c], e.target.checked)} />
                        <span className="font-medium">{c.hostname}</span>
                      </label>
                      {c.reason && <span className="block text-xs text-muted">{sortReason(c.sort, c.reason)}</span>}
                    </td>
                    <td>{c.operatingSystem || "—"}</td>
                    <td>
                      {c.lastMove ? (
                        <>
                          <Badge tone={OUTCOMES[c.lastMove.outcome]?.tone}>{OUTCOMES[c.lastMove.outcome]?.label ?? c.lastMove.outcome}</Badge>
                          {c.lastMove.reason && <span className="block text-xs text-muted">{moveReason(c.lastMove.reason)}</span>}
                        </>
                      ) : (
                        "—"
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            );
          })}
        </table>
      </TableWrap>
    </Card>
  );
}
