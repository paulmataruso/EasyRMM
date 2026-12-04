import { useState, type ReactNode } from "react";
import { api } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { UpdaterAttempt, UpdaterRelease, UpdaterStatus } from "../../api/types";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, ErrorState, KeyValueList, Mono, Spinner } from "../../components/ui";
import { formatDateTime, formatNumber, formatRelative } from "../../lib/format";
import { stepLabel, UPGRADE_STEPS, useUpdaterStatus } from "./updaterStatus";
import { WatchdogBanner, WatchdogCard } from "./WatchdogCard";

interface RequestBody {
  action: "upgrade" | "rollback" | "check";
  version?: string;
}

/**
 * Settings → Updates (ADR-0052, feature 4b): the releases the channel offers, verified by the host updater, with their
 * notes; upgrading to one and rolling back; and how the attempt is going. An upgrade and a rollback need a step-up
 * (the API client asks for it) and leave an audit record.
 */
export function DeploymentTab() {
  const toast = useToast();
  const status = useUpdaterStatus();
  const [dialog, setDialog] = useState<{ kind: "upgrade"; release: UpdaterRelease } | { kind: "rollback" } | null>(null);
  const request = useApiMutation((body: RequestBody) => api.post<{ id: string }>("/updater/request", body), {
    invalidate: ["/updater", "/audit"],
    onSuccess: (_r, vars) => {
      setDialog(null);
      toast.success(
        vars.action === "check"
          ? "Looking at the channel."
          : vars.action === "upgrade"
            ? `Upgrade to ${vars.version} requested. The updater picks it up in a moment.`
            : "Rollback requested. The updater picks it up in a moment.",
      );
    },
  });

  if (status.isPending) return <Spinner />;
  // While the server restarts its answers fail; the page keeps what it last knew and says so.
  if (!status.data) return <ErrorState error={status.error} onRetry={() => void status.refetch()} />;
  const s = status.data;
  const attempt = s.attempt;
  const running = attempt?.result === "running";
  const waiting = s.request?.state === "waiting" && s.request.action !== "check";
  const busy = running || s.held || waiting;
  const canAsk = s.installed && s.requestsEnabled && !busy;
  const blocked = s.rollback?.blocked ?? [];
  const releases = s.releases;

  function close() {
    setDialog(null);
    request.reset();
  }

  return (
    <div className="grid grid-cols-1 items-start gap-5 xl:grid-cols-3">
      <div className="space-y-5 xl:col-span-2">
        {status.isError && (
          <Alert tone="info" title="Waiting for EasyRMM to answer">
            EasyRMM is restarting as part of an upgrade or a rollback. This page keeps trying.
          </Alert>
        )}
        <WatchdogBanner />
        <RequestNotice s={s} />
        {attempt && <AttemptCard attempt={attempt} />}

        <Card
          title="Releases"
          actions={
            <Button variant="secondary" size="sm" disabled={!s.installed || !s.requestsEnabled || request.isPending} onClick={() => request.mutate({ action: "check" })}>
              Check now
            </Button>
          }
        >
          {!s.installed ? (
            <p className="text-sm text-muted">
              The host updater is not installed on this deployment, so upgrades are run from the host with setup.sh --upgrade.
            </p>
          ) : !releases ? (
            <p className="text-sm text-muted">The updater has not listed the releases yet. Press Check now, or wait for its next hourly run.</p>
          ) : (
            <>
              {releases.error && (
                <Alert tone="warn" title="The channel could not be read" className="mb-3">
                  {releases.error}. The list below is from the last time it could.
                </Alert>
              )}
              {releases.releases.length === 0 ? (
                <p className="text-sm text-muted">The {releases.channel} channel offers no release.</p>
              ) : (
                <ul className="divide-y divide-line">
                  {releases.releases.map((r) => (
                    <ReleaseRow key={r.version} release={r} canAsk={canAsk} onUpgrade={() => setDialog({ kind: "upgrade", release: r })} />
                  ))}
                </ul>
              )}
              <p className="mt-3 text-xs text-muted">
                Channel <span className="font-medium">{releases.channel}</span>, looked at {formatRelative(releases.checked)}. Each version is checked against its
                signed attestation before it is offered. Release notes are the text on the release page.
              </p>
            </>
          )}
        </Card>

        {s.needsRoom && (
          <Alert tone="warn" title={`${s.needsRoom.version} needs more room`}>
            {s.needsRoom.short > 0 ? `${formatNumber(s.needsRoom.short)} bytes short on the filesystem of ` : "It needs room on the filesystem of "}
            <Mono>{s.needsRoom.path}</Mono>. Automatic upgrades wait with it until you ask for it here.
          </Alert>
        )}
        {s.cutShort && (
          <Alert tone="warn" title={`${s.cutShort.version}: attempts cut short`}>
            {s.cutShort.times} {s.cutShort.times === 1 ? "attempt was" : "attempts were"} cut short, the last by: {s.cutShort.last}.
          </Alert>
        )}
      </div>

      <div className="space-y-5">
        <Card title="This deployment">
          <KeyValueList
            narrow
            items={[
              ["Server version", <Mono key="v">{s.version}</Mono>],
              ["Updater", s.installed ? <Badge tone="ok">Installed</Badge> : <Badge tone="neutral">Not installed</Badge>],
              ...(s.installed
                ? ([
                    ["Channel", s.channel || "—"],
                    ["Running version", s.running ? <Mono key="r">{s.running}</Mono> : "—"],
                    ["Previous version", s.previous ? <Mono key="p">{s.previous}</Mono> : "—"],
                    ["Last reported", s.updated ? formatRelative(s.updated) : "—"],
                  ] as [string, ReactNode][])
                : []),
            ]}
          />
          {s.installed && !s.requestsEnabled && (
            <p className="mt-3 text-xs text-muted">The updater&apos;s request directory is not configured, so requests cannot be made from here.</p>
          )}
          {busy && <p className="mt-3 text-xs text-muted">An upgrade is under way or waiting. Requests wait until it ends.</p>}
        </Card>
        <WatchdogCard />
        {s.rollback && (
          <Card title="Roll back">
            <KeyValueList
              narrow
              items={[
                ["Back to", <Mono key="to">{s.rollback.to}</Mono>],
                ["Upgraded", formatDateTime(s.rollback.since)],
                ["Possible until", formatDateTime(s.rollback.until)],
              ]}
            />
            <p className="mt-3 text-xs text-muted">A rollback restores the backup made before the upgrade. Everything recorded since is lost.</p>
            {blocked.length > 0 && (
              <Alert tone="warn" title="Rolling back would strand agents" className="mt-3">
                <ul className="list-disc pl-4">
                  {blocked.map((why) => (
                    <li key={why}>{why}</li>
                  ))}
                </ul>
                <p className="mt-2">
                  Agents that moved after the backup would stop working with the restored server and need a command run on each. Roll back on the host with{" "}
                  <Mono>easyrmm-updater rollback --strand-agents</Mono> only if you accept that.
                </p>
              </Alert>
            )}
            <Button className="mt-3" variant="danger" disabled={!canAsk || blocked.length > 0} onClick={() => setDialog({ kind: "rollback" })}>
              Roll back…
            </Button>
          </Card>
        )}
      </div>

      <ConfirmDialog
        open={dialog?.kind === "upgrade"}
        onClose={close}
        onConfirm={() => dialog?.kind === "upgrade" && request.mutate({ action: "upgrade", version: dialog.release.version })}
        title={dialog?.kind === "upgrade" ? `Upgrade to ${dialog.release.version}` : "Upgrade"}
        confirmLabel="Upgrade"
        loading={request.isPending}
        error={request.error}
      >
        <p>
          EasyRMM is backed up, then upgraded, and is unavailable for a few minutes. Agents come back by themselves. If the new version does not start, the
          updater puts the old one back. For 24 hours afterwards you can roll back here.
        </p>
      </ConfirmDialog>
      <ConfirmDialog
        open={dialog?.kind === "rollback"}
        onClose={close}
        onConfirm={() => request.mutate({ action: "rollback" })}
        title="Roll back EasyRMM"
        confirmLabel="Roll back"
        tone="danger"
        loading={request.isPending}
        error={request.error}
      >
        <p>
          EasyRMM goes back to <Mono>{s.rollback?.to}</Mono> and restores the backup made before the upgrade. Everything recorded since is lost, and EasyRMM is
          unavailable for a few minutes.
        </p>
      </ConfirmDialog>
    </div>
  );
}

/** What became of the last request: waiting for the updater, or refused with the reason. */
function RequestNotice({ s }: { s: UpdaterStatus }) {
  const r = s.request;
  if (!r) return null;
  const what = r.action === "upgrade" ? `The upgrade to ${r.version}` : r.action === "rollback" ? "The rollback" : "Looking at the channel";
  if (r.state === "waiting") {
    return (
      <Alert tone="info" title={`${what} is waiting for the updater`}>
        {r.action === "check" ? "It will be listed in a moment." : "Another attempt may still be running. It starts as soon as the updater is free."}
      </Alert>
    );
  }
  if (r.state === "refused") {
    return (
      <Alert tone="warn" title={`${what} was not carried out`}>
        {r.reason || "The updater refused it."}
      </Alert>
    );
  }
  return null;
}

function AttemptCard({ attempt }: { attempt: UpdaterAttempt }) {
  const running = attempt.result === "running";
  const index = UPGRADE_STEPS.indexOf(attempt.step);
  return (
    <Card title={running ? "In progress" : "Last attempt"}>
      {running && attempt.action === "upgrade" && index >= 0 && (
        <div className="mb-3">
          <div className="mb-1 flex items-center justify-between text-xs text-muted">
            <span>{stepLabel(attempt.step)}</span>
            <span>
              Step {index + 1} of {UPGRADE_STEPS.length}
            </span>
          </div>
          <progress className="h-2 w-full" max={UPGRADE_STEPS.length} value={index + 1} aria-label="Upgrade progress" />
        </div>
      )}
      <KeyValueList
        items={[
          ["Action", attempt.action === "rollback" ? "Rollback" : "Upgrade"],
          ["Step", running ? <Badge key="s" tone="info">{stepLabel(attempt.step)}</Badge> : stepLabel(attempt.step)],
          ["Versions", <VersionMove key="m" from={attempt.from} to={attempt.to} />],
          ["Asked by", attempt.by],
          ["Started", formatDateTime(attempt.started)],
          ...(attempt.ended ? ([["Ended", formatDateTime(attempt.ended)]] as [string, ReactNode][]) : []),
          ["Result", <ResultBadge key="res" result={attempt.result} />],
          ...(attempt.reason ? ([["Reason", attempt.reason]] as [string, ReactNode][]) : []),
        ]}
      />
    </Card>
  );
}

function ReleaseRow({ release: r, canAsk, onUpgrade }: { release: UpdaterRelease; canAsk: boolean; onUpgrade: () => void }) {
  const offered = r.relation === "newer" && r.verified && !r.stop;
  return (
    <li className="py-3 first:pt-0 last:pb-0" data-testid={`release-${r.version}`}>
      <div className="flex flex-wrap items-center gap-2">
        <Mono className="text-sm font-semibold">{r.version}</Mono>
        <Badge tone="neutral">{r.kind}</Badge>
        {r.relation === "running" && <Badge tone="ok">Running</Badge>}
        {r.relation === "older" && <Badge tone="neutral">Older</Badge>}
        {r.verified ? <Badge tone="ok">Verified</Badge> : <Badge tone="danger">Not verified</Badge>}
        {r.failed && <Badge tone="warn" title="It failed or was rolled back here before">Failed before</Badge>}
        <span className="grow" />
        {r.relation === "newer" && (
          <Button variant="primary" size="sm" disabled={!canAsk || !offered} onClick={onUpgrade}>
            Upgrade to {r.version}
          </Button>
        )}
      </div>
      {r.problem && <p className="mt-1 text-xs text-danger">{r.problem}</p>}
      {r.stop && (
        <p className="mt-1 text-xs text-muted">
          Install <Mono>{r.stop}</Mono> first: it is a required step on the way to this version.
        </p>
      )}
      {r.commit && (
        <p className="mt-1 text-xs text-muted">
          Commit <Mono>{r.commit.slice(0, 12)}</Mono>
        </p>
      )}
      {r.notes && (
        <details className="mt-2">
          <summary className="cursor-pointer text-sm text-accent">Release notes</summary>
          <pre className="mt-2 max-h-72 overflow-auto rounded-md bg-canvas p-3 text-xs whitespace-pre-wrap text-fg">{r.notes}</pre>
        </details>
      )}
    </li>
  );
}

function VersionMove({ from, to }: { from?: string; to?: string }) {
  if (!from && !to) return <>—</>;
  return (
    <span>
      <Mono>{from || "?"}</Mono> → <Mono>{to || "latest"}</Mono>
    </span>
  );
}

function ResultBadge({ result }: { result: string }) {
  if (result === "running") return <Badge tone="info">Running</Badge>;
  if (result === "succeeded") return <Badge tone="ok">Succeeded</Badge>;
  if (result === "failed") return <Badge tone="danger">Failed</Badge>;
  if (result === "rolled-back") return <Badge tone="warn">Rolled back</Badge>;
  return <Badge>{result}</Badge>;
}
