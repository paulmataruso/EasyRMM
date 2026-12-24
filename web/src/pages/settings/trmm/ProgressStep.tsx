import { useEffect, useRef, useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { Link } from "react-router";
import { api } from "../../../api/client";
import { keyFor, useApi, useList } from "../../../api/hooks";
import type { Device } from "../../../api/types";
import { CopyButton } from "../../../components/Copy";
import { Alert, Badge, Button, Card, ErrorState, Select, SelectField, TableWrap } from "../../../components/ui";
import { formatDateTime, plural } from "../../../lib/format";
import { BASE, keyed, type Move, type Progress, type ProgressComputer, type ProgressSite, type Run } from "./api";
import { CallError, dropRefused, KeyPrompt, useCall, type HeldKey } from "./shared";
import { CANDIDATES, END_REASONS, moveReason, OUTCOMES, sortReason, STATES } from "./words";

/** How often a running run is read again. */
export const RUN_POLL_MS = 3000;

export function ProgressStep({ progress, apiKey, runId, onRun, onMoveAgain, refetch }: {
  progress: Progress;
  apiKey: HeldKey;
  runId: string | null;
  onRun: (id: string) => void;
  onMoveAgain: (computerIds: string[]) => void;
  refetch: () => void;
}) {
  const imp = progress.import;
  const current = runId ?? imp.activeRunId ?? progress.runs[0]?.id ?? null;
  const run = useApi<Run>(current ? `${BASE}/${imp.id}/moves/${current}` : null, undefined, {
    refetchInterval: (data) => (data?.state === "running" ? RUN_POLL_MS : false),
  });
  const running = run.data?.state === "running";

  // The counts follow the run while it goes, and once more when it ends.
  const wasRunning = useRef(false);
  const updated = run.dataUpdatedAt;
  useEffect(() => {
    if (running || wasRunning.current) refetch();
    wasRunning.current = running;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [updated, running]);

  const patched = progress.sites.flatMap((s) => s.computers.filter((c) => c.state === "moved" && c.patchedByTrmm && !c.gone));
  const moved = progress.sites.some((s) => s.counts.moved > 0);
  const moves = new Map(run.data?.moves.map((m) => [m.expectedComputerId, m]));

  return (
    <div className="flex flex-col gap-5">
      {progress.runs.length === 0 && <Alert tone="info">No computer has been moved through this import yet.</Alert>}
      {current && (
        <RunCard progress={progress} run={run.data} error={run.error} onRetry={() => void run.refetch()} runId={current} onRun={onRun} onMoveAgain={onMoveAgain} />
      )}
      {patched.length > 0 && (
        <Alert tone="warn" title={`${plural(patched.length, "moved computer")} still patched by TacticalRMM`}>
          <p>Turn off TacticalRMM&rsquo;s patch policy for these, so that only EasyPatch patches them: {patched.map((c) => c.hostname).join(", ")}</p>
        </Alert>
      )}
      {moved && <PatchPolicies progress={progress} apiKey={apiKey} />}
      {progress.sites.map((s) => (
        <SiteProgress key={s.siteId} importId={imp.id} site={s} moves={moves} />
      ))}
    </div>
  );
}

function RunCard({ progress, run, error, onRetry, runId, onRun, onMoveAgain }: {
  progress: Progress;
  run: Run | undefined;
  error: unknown;
  onRetry: () => void;
  runId: string;
  onRun: (id: string) => void;
  onMoveAgain: (computerIds: string[]) => void;
}) {
  const client = useQueryClient();
  const stop = useCall<Run>();
  async function doStop() {
    const path = `${BASE}/${progress.import.id}/moves/${runId}`;
    const stopped = await stop.run(() => api.post<Run>(`${path}/stop`));
    if (stopped) client.setQueryData(keyFor(path), stopped);
  }
  const left = run?.moves.filter((m) => m.outcome === "not_started").map((m) => m.expectedComputerId) ?? [];
  return (
    <Card
      title="Move run"
      actions={
        run && (
          <>
            <Badge tone={run.state === "running" ? "info" : "neutral"}>{run.state === "running" ? "Running" : "Ended"}</Badge>
            {run.state === "running" && (
              <Button size="sm" variant="danger-ghost" onClick={() => void doStop()} loading={stop.pending}>
                Stop
              </Button>
            )}
          </>
        )
      }
    >
      <div className="space-y-3">
        {progress.runs.length > 1 && (
          <SelectField label="Run" value={runId} onChange={(e) => onRun(e.target.value)} className="max-w-xs">
            {progress.runs.map((r) => (
              <option key={r.id} value={r.id}>
                {formatDateTime(r.startedAt)}
              </option>
            ))}
          </SelectField>
        )}
        {error ? <ErrorState error={error} onRetry={onRetry} compact /> : null}
        {run && (
          <>
            <p className="flex flex-wrap items-center gap-2 text-sm">
              {Object.entries(run.counts).map(([outcome, n]) => (
                <Badge key={outcome} tone={OUTCOMES[outcome]?.tone}>
                  {OUTCOMES[outcome]?.label ?? outcome}: {n}
                </Badge>
              ))}
            </p>
            {run.state === "ended" && run.endReason && <p className="text-sm text-muted">{END_REASONS[run.endReason] ?? run.endReason}</p>}
            {run.keyHeld && run.keyUntil && <p className="text-sm text-muted">The server holds the key for this run until {formatDateTime(run.keyUntil)}.</p>}
            {run.needsKey && left.length > 0 && (
              <Alert tone="warn" title="The API key is needed again">
                <p>{plural(left.length, "computer")} not started, because the server no longer has the key.</p>
                <Button className="mt-2" onClick={() => onMoveAgain(left)}>
                  Enter the key and move them
                </Button>
              </Alert>
            )}
          </>
        )}
        <CallError error={stop.error} />
      </div>
    </Card>
  );
}

function PatchPolicies({ progress, apiKey }: { progress: Progress; apiKey: HeldKey }) {
  const client = useQueryClient();
  const read = useCall<Progress>();
  const [wanted, setWanted] = useState(false);
  async function send(key: string) {
    const fresh = await read.run(() => keyed<Progress>("POST", `/${progress.import.id}/patch-policies`, key));
    if (fresh) client.setQueryData(keyFor(`${BASE}/${progress.import.id}`), fresh);
  }
  useEffect(() => {
    if (read.error) dropRefused(read.error, apiKey);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [read.error]);
  return (
    <Card title="Patching after the move">
      <div className="space-y-3 text-sm">
        <p className="max-w-3xl text-muted">
          EasyPatch patches the moved computers. EasyRMM does not change TacticalRMM&rsquo;s patch policy: turn it off there. TacticalRMM also turns Windows automatic updates off,
          and that setting stays until an EasyPatch Windows Update policy manages it.
        </p>
        <Button onClick={() => (apiKey.value ? void send(apiKey.value) : setWanted(true))} loading={read.pending}>
          Read patch policies again
        </Button>
        {wanted && !apiKey.value && (
          <KeyPrompt
            why="The key is needed to read TacticalRMM's patch policies."
            onKey={(k) => {
              apiKey.set(k);
              setWanted(false);
              void send(k);
            }}
          />
        )}
        <CallError error={read.error} />
      </div>
    </Card>
  );
}

function SiteProgress({ importId, site, moves }: { importId: string; site: ProgressSite; moves: Map<string, Move> }) {
  const c = site.counts;
  const counts: [string, number][] = [
    ["Moved", c.moved],
    ["Waiting", c.waiting],
    ["Not reachable in TRMM", c.unreachable],
    ["Cannot move", c.cannotMove],
    ["Still patched by TRMM", c.patchedByTrmm],
    ["To confirm", c.toConfirm],
    ["Gone from TRMM", c.gone],
  ];
  return (
    <Card
      title={`${site.organizationName} / ${site.name}`}
      padded={false}
      actions={site.waitingHostnames ? <CopyButton text={site.waitingHostnames} label="Copy waiting host names" /> : undefined}
    >
      <p className="flex flex-wrap gap-x-4 gap-y-1 border-b border-line px-4 py-2 text-sm">
        {counts.map(([label, n]) => (
          <span key={label}>
            <span className="text-muted">{label}</span> <strong className="tabular-nums">{n}</strong>
          </span>
        ))}
      </p>
      <TableWrap className="rounded-none border-0">
        <table className="table-base">
          <thead>
            <tr>
              <th>Computer</th>
              <th>State</th>
              <th>Install</th>
              <th>TRMM patching</th>
            </tr>
          </thead>
          <tbody>
            {site.computers.map((computer) => (
              <ComputerRow key={computer.id} importId={importId} siteId={site.siteId} c={computer} move={moves.get(computer.id)} />
            ))}
          </tbody>
        </table>
      </TableWrap>
    </Card>
  );
}

function ComputerRow({ importId, siteId, c, move }: { importId: string; siteId: string; c: ProgressComputer; move: Move | undefined }) {
  const state = c.gone ? { label: "Gone from TRMM", tone: "neutral" as const } : STATES[c.state];
  // The chosen run's call, with its output; else the latest one's outcome.
  const call = move ?? c.lastMove;
  const why = c.state === "cannot_move" ? sortReason(c.sort, c.reason) : "";
  return (
    <tr>
      <td>
        <span className="block font-medium">{c.hostname}</span>
        <span className="block text-xs text-muted">{c.operatingSystem}</span>
      </td>
      <td>
        <Badge tone={state?.tone}>{state?.label ?? c.state}</Badge>
        {why && <span className="block text-xs text-muted">{why}</span>}
        {c.deviceId && (
          <Link to={`/devices/${c.deviceId}`} className="block text-xs text-accent hover:underline">
            {c.deviceName || "Open the device"}
          </Link>
        )}
        {c.candidate && c.state !== "moved" && <Confirm importId={importId} siteId={siteId} computer={c} candidate={c.candidate} />}
      </td>
      <td className="max-w-md">
        {call ? (
          <>
            <Badge tone={OUTCOMES[call.outcome]?.tone}>{OUTCOMES[call.outcome]?.label ?? call.outcome}</Badge>
            {call.reason && <span className="block text-xs text-muted">{moveReason(call.reason)}</span>}
            {move?.output && (
              <details className="mt-1 text-xs">
                <summary className="cursor-pointer text-muted">Output{move.exitCode !== null && ` (exit code ${move.exitCode})`}</summary>
                <pre className="mt-1 max-h-64 overflow-auto rounded-md border border-line bg-raised p-2 font-mono whitespace-pre-wrap">{move.output}</pre>
              </details>
            )}
          </>
        ) : (
          "—"
        )}
      </td>
      <td>
        {c.patchedByTrmm === null ? (
          "—"
        ) : (
          <Badge tone={c.patchedByTrmm ? "warn" : "ok"}>{c.patchedByTrmm ? "Approves updates" : "No updates approved"}</Badge>
        )}
        {c.patchPolicyReadAt && <span className="block text-xs text-muted">Read {formatDateTime(c.patchPolicyReadAt)}</span>}
      </td>
    </tr>
  );
}

function Confirm({ importId, siteId, computer, candidate }: {
  importId: string;
  siteId: string;
  computer: ProgressComputer;
  candidate: NonNullable<ProgressComputer["candidate"]>;
}) {
  const client = useQueryClient();
  const devices = useList<Device>("/devices");
  const [deviceId, setDeviceId] = useState(candidate.deviceId);
  const link = useCall<ProgressComputer>();
  const here = devices.items.filter((d) => d.siteId === siteId);
  async function confirm() {
    const done = await link.run(() => api.post<ProgressComputer>(`${BASE}/${importId}/computers/${computer.id}/link`, { deviceId }));
    if (done) await client.invalidateQueries({ queryKey: keyFor(`${BASE}/${importId}`) });
  }
  return (
    <div className="mt-1.5 space-y-1.5">
      <p className="text-xs text-warn">
        To confirm: {candidate.name} ({CANDIDATES[candidate.reason] ?? candidate.reason})
      </p>
      <div className="flex flex-wrap items-center gap-2">
        <Select aria-label={`Device for ${computer.hostname}`} value={deviceId} onChange={(e) => setDeviceId(e.target.value)} className="w-48!">
          {!here.some((d) => d.id === candidate.deviceId) && <option value={candidate.deviceId}>{candidate.name}</option>}
          {here.map((d) => (
            <option key={d.id} value={d.id}>
              {d.name}
            </option>
          ))}
        </Select>
        <Button size="sm" onClick={() => void confirm()} loading={link.pending}>
          Link
        </Button>
      </div>
      <CallError error={link.error} />
    </div>
  );
}
