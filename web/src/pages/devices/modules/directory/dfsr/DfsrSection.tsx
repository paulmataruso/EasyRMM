import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Button, Card, TableWrap, type Tone } from "../../../../../components/ui";
import { formatDateTime } from "../../../../../lib/format";
import { SkeletonGrid } from "../../skeletons";
import { failureText, useWinmodRead } from "../../winmod";
import { ActionDialog, Done } from "../ActionDialog";
import { useWinmod } from "../useWinmod";

interface DfsrEvent {
  id: number;
  at: string | null;
  message: string;
}

/** One controller, as the one the check ran on saw it; null is "could not be read from there". */
export interface SysvolController {
  name: string;
  self: boolean;
  sysvolShared: boolean | null;
  netlogonShared: boolean | null;
  state: number | null;
  events: DfsrEvent[] | null;
  backlogTo: number | null;
  backlogFrom: number | null;
  notRead: string;
}

export interface SysvolHealth {
  controller: string;
  domain: string;
  migration: "eliminated" | "redirected" | "prepared" | "start" | "unknown";
  paused: boolean;
  notListed: number;
  controllers: SysvolController[];
}

const RESTORE_ARTICLE =
  "https://learn.microsoft.com/en-us/troubleshoot/windows-server/group-policy/force-authoritative-non-authoritative-synchronization";

/** DFS Replication's folder states. */
const STATES: { label: string; tone: Tone }[] = [
  { label: "Not set up", tone: "warn" },
  { label: "Set up, not yet running", tone: "warn" },
  { label: "First copy running", tone: "warn" },
  { label: "Recovering", tone: "warn" },
  { label: "Normal", tone: "ok" },
  { label: "In error", tone: "danger" },
];

function Share({ name, shared }: { name: string; shared: boolean | null }) {
  if (shared === null) return <Badge tone="neutral">{name}: could not see</Badge>;
  return <Badge tone={shared ? "ok" : "danger"}>{shared ? `${name} shared` : `${name} not shared`}</Badge>;
}

function Backlog({ row }: { row: SysvolController }) {
  if (row.self) return <span className="text-muted">This controller</span>;
  if (row.backlogTo === null && row.backlogFrom === null) return <span className="text-muted">Could not be read</span>;
  return (
    <span>
      {row.backlogTo ?? "?"} to send, {row.backlogFrom ?? "?"} to receive
    </span>
  );
}

function LastEvent({ events }: { events: DfsrEvent[] | null }) {
  if (events === null) return <span className="text-muted">Could not be read</span>;
  const last = events[0];
  if (!last) return <span className="text-muted">No replication events logged</span>;
  return (
    <div className="max-w-md">
      <div>
        Event {last.id}
        {last.at ? `, ${formatDateTime(last.at)}` : ""}
      </div>
      <div className="line-clamp-2 text-xs text-muted" title={last.message}>
        {last.message}
      </div>
    </div>
  );
}

/**
 * SYSVOL replication (ADR-0136): the files Group Policy is made of, and whether each controller has and shares them.
 * The only change is resuming replication that paused after an unexpected shutdown, on the controller this page is for.
 */
export function DfsrSection({ device }: { device: Device }) {
  const { can } = useAuth();
  const read = useWinmodRead<SysvolHealth>(device.id, "active_directory.sysvol_health", {});
  const run = useWinmod(device.id);
  const [resuming, setResuming] = useState(false);
  const health = read.data?.data ?? null;
  const problem = read.data?.failure ? failureText(read.data.failure) : (read.data?.lost ?? (read.error ? read.error.message : null));
  const frs = health && health.migration !== "eliminated" && health.migration !== "unknown";
  return (
    <Card title="SYSVOL replication">
      <div className="flex flex-col gap-3">
        <p className="text-sm text-muted">
          SYSVOL holds the Group Policy files and sign-in scripts. When it does not reach every controller, Group Policy applies on some
          computers and not others.
        </p>
        {problem && <Alert tone="warn">{problem}</Alert>}
        {!health && !problem && <SkeletonGrid columns={5} rows={2} />}
        {health && (
          <>
            {health.migration === "eliminated" && (
              <p className="flex flex-wrap items-center gap-2 text-sm">
                <Badge tone="ok">DFS Replication</Badge>
                The move away from the old File Replication Service is finished.
              </p>
            )}
            {frs && (
              <Alert tone="danger" title="The old File Replication Service is still in use">
                The move to DFS Replication is not finished (state: {health.migration}). Current Windows Server no longer has the File
                Replication Service, so finish the move with dfsrmig before adding a newer controller.
              </Alert>
            )}
            {health.migration === "unknown" && <Alert tone="warn">How SYSVOL is replicated could not be read.</Alert>}
            {health.paused && (
              <Alert tone="danger" title="Replication is paused on this controller">
                <p>
                  It stopped after an unexpected shutdown (event 2213). Back up the SYSVOL folder first: where copies differ, resuming
                  can overwrite files here.
                </p>
                {can("ad.manage") && (
                  <Button className="mt-2" size="sm" onClick={() => setResuming(true)}>
                    Resume replication
                  </Button>
                )}
              </Alert>
            )}
            <TableWrap>
              <table className="table-base">
                <thead>
                  <tr>
                    <th scope="col">Controller</th>
                    <th scope="col">Shares</th>
                    <th scope="col">State</th>
                    <th scope="col">Last event</th>
                    <th scope="col">Files waiting</th>
                  </tr>
                </thead>
                <tbody>
                  {health.controllers.map((c) => {
                    const state = c.self && health.paused ? { label: "Paused", tone: "danger" as Tone } : c.state === null ? null : STATES[c.state];
                    return (
                      <tr key={c.name}>
                        <td>
                          {c.name}
                          {c.notRead && <div className="max-w-xs text-xs text-muted">{c.notRead}</div>}
                        </td>
                        <td>
                          <div className="flex flex-col items-start gap-1">
                            <Share name="SYSVOL" shared={c.sysvolShared} />
                            <Share name="NETLOGON" shared={c.netlogonShared} />
                          </div>
                        </td>
                        <td>
                          <Badge tone={state?.tone ?? "neutral"}>{state?.label ?? "Could not read"}</Badge>
                        </td>
                        <td>
                          <LastEvent events={c.events} />
                        </td>
                        <td>
                          <Backlog row={c} />
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </TableWrap>
            {health.notListed > 0 && <p className="text-sm text-muted">{health.notListed} more controllers are not listed.</p>}
            {health.controllers.some((c) => c.notRead) && (
              <p className="text-sm text-muted">
                A controller does not always let another one read it. For the full picture, open this view on each controller.
              </p>
            )}
            <p className="text-sm text-muted">
              Rebuilding SYSVOL from one controller is not done here; follow{" "}
              <a className="text-accent underline" href={RESTORE_ARTICLE} target="_blank" rel="noreferrer">
                Microsoft&apos;s article
              </a>
              .
            </p>
          </>
        )}
      </div>
      {resuming && (
        <ActionDialog
          open
          title="Resume SYSVOL replication"
          description={`DFS Replication on ${device.name} starts replicating SYSVOL again. Back up the SYSVOL folder first.`}
          verb="Resume"
          danger
          confirmWord={device.name}
          submit={() => run("sysvol_resume", { device: device.name }, `active_directory.sysvol_resume:${device.name}`)}
          done={() => <Done>Replication was resumed. Event 2214 says when it has recovered.</Done>}
          onClose={(changed) => {
            setResuming(false);
            if (changed) void read.refetch();
          }}
        />
      )}
    </Card>
  );
}
