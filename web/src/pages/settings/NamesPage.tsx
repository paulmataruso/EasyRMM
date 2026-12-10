import { useState } from "react";
import { ApiError, api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, ErrorState, InlineError, SettingsGrid, SettingsWide, Spinner, TableWrap, TextField } from "../../components/ui";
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

export interface NameFailure {
  deviceId: string;
  name: string;
  error: string;
  at: string;
}

/** Step 2, remote access (ADR-0061). */
export interface RemoteStep {
  state: "off" | "idle" | "no_name" | "ready" | "done";
  name?: string;
  movedAt?: string;
  /** When MeshCentral may move again, while it moved less than ten minutes ago. */
  waitUntil?: string;
}

export interface NamesStatus {
  primary: NamePair;
  moves: NameMove[];
  generation: number;
  addresses: string[];
  devices: { moved: number; total: number };
  remote: RemoteStep;
  failures: NameFailure[];
  redirect: RedirectStep;
  removal: RemovalStep;
  start: StartStep;
  env: EnvNames;
  /** This server's ID among the records of .env pairs. */
  serverId: string;
}

/** Step 1's gate: computers whose agent cannot follow a move yet. */
export interface StartStep {
  /** What step 1 waits for; "Start anyway" overrides it. */
  blockers: string[];
  devices: { deviceId: string; name: string; seenAt: string }[];
  total: number;
}

/** What this server's .env names, and the other servers' records. */
export interface EnvNames {
  /** match: nothing to do; write: a move left the old pair in .env; offer: a pair no move explains; later: a move is in progress. */
  state: "match" | "write" | "offer" | "later";
  console: string;
  mesh?: string;
  lines: string[];
  servers: { id: string; console: string; mesh?: string; seenAt: string; stale: boolean }[];
}

/** Step 5: the old names are no longer served. */
export interface RemovalStep {
  state: "idle" | "ready" | "done";
  removedAt?: string;
  /** What step 5 waits for; "Remove anyway" overrides it. */
  reasons: string[];
  /** Computers still on an old name. */
  devices: { deviceId: string; name: string; agent: "easyrmm" | "easypatch" | "meshagent"; seenAt: string }[];
  /** The names that stop being served. */
  names: string[];
}

/** Step 4: the old console name sends browsers to the new one. */
export interface RedirectStep {
  state: "idle" | "ready" | "done";
  redirectAt?: string;
  /** What step 4 waits for; "Redirect anyway" overrides it. */
  blockers: string[];
}

/** Which agent of a computer is still on an old name, in words. */
export function agentLabel(agent: "easyrmm" | "easypatch" | "meshagent"): string {
  switch (agent) {
    case "easypatch":
      return "the EasyPatch agent";
    case "meshagent":
      return "the remote access agent";
    default:
      return "the EasyRMM agent";
  }
}

/** What step 5 says on the page, in plain words. */
export function removalSummary(r: RemovalStep): string {
  switch (r.state) {
    case "idle":
      return "Send browsers to the new name first (step 4). The old name can be removed after that.";
    case "ready":
      return r.names.length > 0 ? `${r.names.join(", ")} will stop being served.` : "The old name will stop being served. IP addresses stay.";
    case "done":
      return "The old name is no longer served. The move is finished.";
  }
}

/** What step 4 says on the page, in plain words. */
export function redirectSummary(r: RedirectStep, primary: string): string {
  switch (r.state) {
    case "idle":
      return "Move the agents first (step 1).";
    case "ready":
      return `Browsers that ask the old name for a page are sent to ${primary}.`;
    case "done":
      return `The old name sends browsers to ${primary}.`;
  }
}

/** What step 2 says on the page, in plain words. */
export function remoteSummary(r: RemoteStep): string {
  switch (r.state) {
    case "off":
      return "Remote access is not turned on, so there is nothing to move.";
    case "idle":
      return "Move the agents first (step 1). Remote access moves after it.";
    case "no_name":
      return "This move has no remote access address. Move back and start the move again with one to move remote access too.";
    case "ready":
      return `Remote access will move to ${r.name}.`;
    case "done":
      return `Remote access is on ${r.name}.`;
  }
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
  const [confirm, setConfirm] = useState<"move" | "back" | "remote" | "redirect" | "remove" | "env" | null>(null);
  const refresh = ["/settings/names", "/audit", "/devices"];
  const start = useApiMutation((b: NamePair & { anyway?: boolean }) => api.post("/settings/names/move", b), {
    invalidate: refresh,
    onSuccess: () => {
      setConfirm(null);
      setAddress("");
      setMesh("");
      toast.success("The move has started. Each agent follows at its next check-in.");
    },
  });
  const updateAgents = useApiMutation(() => api.post<{ asked: number }>("/settings/names/update-agents", {}), {
    invalidate: refresh,
    onSuccess: (r) => toast.success(r.asked > 0 ? `${r.asked} agents were asked to update. They move when they have.` : "No agent needed an update."),
  });
  const moveToEnv = useApiMutation((anyway: boolean) => api.post("/settings/names/move-to-env", { anyway }), {
    invalidate: refresh,
    onSuccess: () => {
      setConfirm(null);
      toast.success("The move has started. Each agent follows at its next check-in.");
    },
  });
  const forget = useApiMutation((id: string) => api.post("/settings/names/forget-server", { id }), { invalidate: refresh });
  const back = useApiMutation(() => api.post("/settings/names/move-back", {}), {
    invalidate: refresh,
    onSuccess: () => {
      setConfirm(null);
      toast.success("Moving back. Each agent follows at its next check-in.");
    },
  });
  const remote = useApiMutation(() => api.post("/settings/names/remote", { confirm: true }), {
    invalidate: refresh,
    onSuccess: () => {
      setConfirm(null);
      toast.success("Remote access is moving. Each computer's remote agent follows at its next check-in.");
    },
  });
  const redirect = useApiMutation((anyway: boolean) => api.post("/settings/names/redirect", { anyway }), {
    invalidate: refresh,
    onSuccess: () => {
      setConfirm(null);
      toast.success("The old name now sends browsers to the new one.");
    },
  });
  const removal = useApiMutation((anyway: boolean) => api.post("/settings/names/remove", { anyway }), {
    invalidate: refresh,
    onSuccess: () => {
      setConfirm(null);
      toast.success("The old name is no longer served. The move is finished.");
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
  // The server also refuses a start over computers that would not trust the new name, which it can say only for the name asked: the refusal comes
  // back with its list, and the same button then starts anyway.
  const startBlocked = s.start.blockers.length > 0 || (start.error instanceof ApiError && start.error.code === "blocked");

  return (
    <SettingsGrid>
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
          {s.start.total > 0 && (
            <Alert tone="warn">
              <p data-testid="start-blockers">
                {s.start.blockers[0] ?? `${s.start.total} computers have an agent that cannot follow a move yet`}. They stay on the old name until they update.
              </p>
              <ul className="list-disc pl-5" data-testid="start-devices">
                {s.start.devices.slice(0, 10).map((d) => (
                  <li key={d.deviceId}>{d.name}</li>
                ))}
                {s.start.total > 10 && <li>and {s.start.total - 10} more</li>}
              </ul>
              <div className="mt-2">
                <Button type="button" disabled={updateAgents.isPending} onClick={() => updateAgents.mutate(undefined)}>
                  Update these agents
                </Button>
              </div>
              <InlineError error={updateAgents.error} />
            </Alert>
          )}
          <InlineError error={start.error} />
          <div className="flex flex-wrap gap-2">
            <Button type="submit" variant="primary" disabled={!valid || start.isPending}>
              {startBlocked ? "Start anyway…" : "Move to…"}
            </Button>
            <Button type="button" disabled={!open || back.isPending} onClick={() => setConfirm("back")}>
              Move back
            </Button>
          </div>
          {!open && <p className="text-muted">There is no move to move back.</p>}
          <InlineError error={back.error} />
        </form>
      </Card>

      {s.env.state !== "match" || s.env.servers.length > 1 ? (
        <Card title="Names in .env">
          <div className="flex max-w-xl flex-col gap-3 text-sm">
            {s.env.state === "write" && (
              <>
                <p data-testid="env-write">
                  This server's <code>.env</code> still names the old address. Change it to the lines below, so that an upgrade by <code>setup.sh</code> keeps the
                  new name. Nothing changes until you do, and nothing breaks if you wait.
                </p>
                <pre className="overflow-x-auto rounded bg-subtle p-2" data-testid="env-lines">
                  {s.env.lines.join("\n")}
                </pre>
              </>
            )}
            {s.env.state === "offer" && (
              <>
                <Alert tone="info">
                  <p data-testid="env-offer">
                    This server's <code>.env</code> names {s.env.console}, not {s.primary.console}. Nothing was moved because of it. You can move every agent to{" "}
                    {s.env.console}.
                  </p>
                </Alert>
                <InlineError error={moveToEnv.error} />
                <div>
                  <Button onClick={() => setConfirm("env")}>Move to the names in .env…</Button>
                </div>
              </>
            )}
            {s.env.state === "later" && (
              <p data-testid="env-later">
                This server's <code>.env</code> names {s.env.console}. It is offered again when the move ends.
              </p>
            )}
            {s.env.servers.length > 1 && (
              <div>
                <p className="font-medium">Servers on this database</p>
                <ul className="mt-1 list-disc pl-5" data-testid="env-servers">
                  {s.env.servers.map((v) => (
                    <li key={v.id}>
                      {v.console}
                      {v.id === s.serverId && " (this server)"}
                      {v.console !== s.env.console && v.id !== s.serverId && <span className="text-muted"> differs from this server's .env</span>}
                      {v.stale && (
                        <>
                          {" "}
                          <span className="text-muted">not seen since {formatDateTime(v.seenAt)}</span>{" "}
                          <Button type="button" disabled={forget.isPending} onClick={() => forget.mutate(v.id)}>
                            Forget
                          </Button>
                        </>
                      )}
                    </li>
                  ))}
                </ul>
                <InlineError error={forget.error} />
              </div>
            )}
          </div>
        </Card>
      ) : null}

      <Card title="Step 2: Remote access">
        <div className="flex max-w-xl flex-col gap-3 text-sm">
          <p data-testid="remote-summary">{remoteSummary(s.remote)}</p>
          {s.remote.state === "ready" && (
            <>
              <p className="text-muted">
                {moved} of {total} devices have moved. A computer whose agent has not moved loses remote access when this step is taken, until it does. Open
                remote sessions end when remote access restarts.
              </p>
              {s.remote.waitUntil && <Alert tone="info">Remote access moved a moment ago. Wait until {formatDateTime(s.remote.waitUntil)}.</Alert>}
              <InlineError error={remote.error} />
              <div>
                <Button variant="primary" disabled={remote.isPending || !!s.remote.waitUntil} onClick={() => setConfirm("remote")}>
                  Move remote access…
                </Button>
              </div>
            </>
          )}
          {s.remote.state === "done" && s.remote.movedAt && <p className="text-muted">Moved {formatDateTime(s.remote.movedAt)}. Move back undoes it, after ten minutes.</p>}
          {s.failures.length > 0 && (
            <div>
              <p className="font-medium">Computers that could not move</p>
              <ul className="mt-1 list-disc pl-5" data-testid="move-failures">
                {s.failures.map((f) => (
                  <li key={f.deviceId}>
                    <strong>{f.name}</strong>: {f.error}
                  </li>
                ))}
              </ul>
            </div>
          )}
        </div>
      </Card>

      <Card title="Step 4: Browsers">
        <div className="flex max-w-xl flex-col gap-3 text-sm">
          <p data-testid="redirect-summary">{redirectSummary(s.redirect, s.primary.console)}</p>
          {s.redirect.state === "ready" && (
            <>
              {s.redirect.blockers.length > 0 && (
                <Alert tone="warn">
                  <p>Waiting for:</p>
                  <ul className="list-disc pl-5" data-testid="redirect-blockers">
                    {s.redirect.blockers.map((b) => (
                      <li key={b}>{b}</li>
                    ))}
                  </ul>
                </Alert>
              )}
              <p className="text-muted">
                People are sent to the new name and sign in again there, because a sign-in belongs to one name. IP addresses are never redirected: they stay
                the way in when DNS fails.
              </p>
              <InlineError error={redirect.error} />
              <div>
                <Button variant="primary" disabled={redirect.isPending} onClick={() => setConfirm("redirect")}>
                  {s.redirect.blockers.length > 0 ? "Redirect anyway…" : "Redirect browsers…"}
                </Button>
              </div>
            </>
          )}
        </div>
      </Card>

      <Card title="Step 5: Remove the old name">
        <div className="flex max-w-xl flex-col gap-3 text-sm">
          <p data-testid="removal-summary">{removalSummary(s.removal)}</p>
          {s.removal.state === "ready" && (
            <>
              {s.removal.reasons.length > 0 && (
                <Alert tone="warn">
                  <p>Waiting for:</p>
                  <ul className="list-disc pl-5" data-testid="removal-reasons">
                    {s.removal.reasons.map((r) => (
                      <li key={r}>{r}</li>
                    ))}
                  </ul>
                </Alert>
              )}
              {s.removal.devices.length > 0 && (
                <ul className="list-disc pl-5" data-testid="removal-devices">
                  {s.removal.devices.map((d) => (
                    <li key={`${d.deviceId}-${d.agent}`}>
                      <strong>{d.name}</strong>: {agentLabel(d.agent)} is on an old name
                    </li>
                  ))}
                </ul>
              )}
              <div data-testid="removal-installs">
                <p>Install commands you handed out earlier name the old address and stop working at this step, for computers that are not enrolled yet too. Get new ones from:</p>
                <ul className="list-disc pl-5">
                  <li>
                    <a className="text-accent underline" href="/devices/add">
                      Add devices
                    </a>{" "}
                    (the command and the installer for each site now use {s.primary.console})
                  </li>
                  <li>Scripts, Group Policy, Intune and package files made from an earlier command: make them again from the page above.</li>
                </ul>
              </div>
              <p className="text-muted">
                After this the old name answers with an error that says how to move a computer by hand, and Move back is gone. A computer that never moved
                needs <code>easyrmm-agent set-server</code> with the new address. EasyPatch agents left on the old name could be given jobs by whoever holds the
                old domain once it lapses.
              </p>
              <InlineError error={removal.error} />
              <div>
                <Button variant="danger" disabled={removal.isPending} onClick={() => setConfirm("remove")}>
                  {s.removal.reasons.length > 0 ? "Remove anyway…" : "Remove the old name…"}
                </Button>
              </div>
            </>
          )}
        </div>
      </Card>

      <SettingsWide>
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
      </SettingsWide>

      <ConfirmDialog
        open={confirm === "move"}
        onClose={() => setConfirm(null)}
        onConfirm={() => start.mutate({ console: address.trim(), ...(mesh.trim() ? { mesh: mesh.trim() } : {}), ...(startBlocked ? { anyway: true } : {}) })}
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
        open={confirm === "env"}
        onClose={() => setConfirm(null)}
        onConfirm={() => moveToEnv.mutate(s.start.blockers.length > 0)}
        title={`Move every agent to ${s.env.console}?`}
        confirmLabel={s.start.blockers.length > 0 ? "Start anyway" : "Start the move"}
        loading={moveToEnv.isPending}
        error={moveToEnv.error}
      >
        <p>
          This is the same move as Move to, to the names in this server's <code>.env</code>. You will be asked to confirm it is you.
        </p>
      </ConfirmDialog>
      <ConfirmDialog
        open={confirm === "remote"}
        onClose={() => setConfirm(null)}
        onConfirm={() => remote.mutate(undefined)}
        title={`Move remote access to ${s.remote.name ?? "the new name"}?`}
        confirmLabel="Move remote access"
        loading={remote.isPending}
        error={remote.error}
      >
        <p>
          Remote access restarts, which ends every open remote session. Each computer's remote agent then follows its EasyRMM agent at its next check-in, within a
          minute or two for computers that are on. You will be asked to confirm it is you.
        </p>
        <p>
          MeshCentral also makes a new code-signing certificate for the new name and signs the Windows remote agent with it again. Agents keep trusting the server,
          because the certificate they pin does not change. Windows reputation tools may treat the re-signed file as new.
        </p>
      </ConfirmDialog>
      <ConfirmDialog
        open={confirm === "redirect"}
        onClose={() => setConfirm(null)}
        onConfirm={() => redirect.mutate(s.redirect.blockers.length > 0)}
        title={`Send browsers to ${s.primary.console}?`}
        confirmLabel={s.redirect.blockers.length > 0 ? "Redirect anyway" : "Redirect browsers"}
        loading={redirect.isPending}
        error={redirect.error}
      >
        <p>
          Every browser that asks the old name for a page is sent to the same page on {s.primary.console}, where people sign in again. Move back undoes it. You
          will be asked to confirm it is you.
        </p>
      </ConfirmDialog>
      <ConfirmDialog
        open={confirm === "remove"}
        onClose={() => setConfirm(null)}
        onConfirm={() => removal.mutate(s.removal.reasons.length > 0)}
        title={s.removal.names.length > 0 ? `Stop serving ${s.removal.names.join(", ")}?` : "Remove the old name?"}
        confirmLabel={s.removal.reasons.length > 0 ? "Remove anyway" : "Remove the old name"}
        loading={removal.isPending}
        error={removal.error}
      >
        <p>This cannot be undone from here. You will be asked to confirm it is you.</p>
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
    </SettingsGrid>
  );
}
