import { useState, type ReactNode } from "react";
import { api } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, ErrorState, KeyValueList, Mono, Spinner, TextField } from "../../components/ui";
import { formatDateTime, formatNumber, formatRelative } from "../../lib/format";
import { stepLabel, useUpdaterStatus } from "./updaterStatus";

interface RequestBody {
  action: "upgrade" | "rollback";
  version?: string;
}

/** Settings → Deployment (ADR-0052): what the host's updater reports, and asking it to upgrade or roll back. */
export function DeploymentTab() {
  const toast = useToast();
  const status = useUpdaterStatus();
  const [dialog, setDialog] = useState<"upgrade" | "rollback" | null>(null);
  const [version, setVersion] = useState("");
  const request = useApiMutation((body: RequestBody) => api.post<{ id: string }>("/updater/request", body), {
    invalidate: ["/updater", "/audit"],
    onSuccess: (_r, vars) => {
      setDialog(null);
      setVersion("");
      toast.success(vars.action === "upgrade" ? "Upgrade requested. The updater picks it up in a moment." : "Rollback requested. The updater picks it up in a moment.");
    },
  });

  if (status.isPending) return <Spinner />;
  if (status.isError) return <ErrorState error={status.error} onRetry={() => void status.refetch()} />;
  const s = status.data;
  const attempt = s.attempt;
  const running = attempt?.result === "running";
  const canAsk = s.installed && s.requestsEnabled && !running && !s.held;

  function close() {
    setDialog(null);
    setVersion("");
    request.reset();
  }

  return (
    <div className="grid grid-cols-1 items-start gap-5 xl:grid-cols-3">
      <div className="space-y-5 xl:col-span-2">
        <Card title="Deployment">
          <KeyValueList
            items={[
              ["Server version", <Mono key="v">{s.version}</Mono>],
              [
                "Updater",
                s.installed ? <Badge tone="ok">Installed</Badge> : <Badge tone="neutral">Not installed</Badge>,
              ],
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
          {!s.installed && (
            <p className="mt-3 text-sm text-muted">
              The host updater is not installed on this deployment, so upgrades are run from the host with setup.sh --upgrade.
            </p>
          )}
        </Card>

        {attempt && (
          <Card title={running ? "Attempt in progress" : "Last attempt"}>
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
        )}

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
        <Card title="Actions">
          <div className="flex flex-col gap-3">
            <Button variant="primary" disabled={!canAsk} onClick={() => setDialog("upgrade")}>
              Upgrade…
            </Button>
            {s.rollback && (
              <Button variant="danger" disabled={!canAsk} onClick={() => setDialog("rollback")}>
                Roll back…
              </Button>
            )}
            {!s.installed ? (
              <p className="text-xs text-muted">Needs the host updater.</p>
            ) : !s.requestsEnabled ? (
              <p className="text-xs text-muted">The updater&apos;s request directory is not configured, so requests cannot be made from here.</p>
            ) : running || s.held ? (
              <p className="text-xs text-muted">An upgrade is under way. Requests wait until it ends.</p>
            ) : null}
          </div>
        </Card>
        {s.rollback && (
          <Card title="Rollback available">
            <KeyValueList
              narrow
              items={[
                ["Back to", <Mono key="to">{s.rollback.to}</Mono>],
                ["From", formatDateTime(s.rollback.since)],
                ["Until", formatDateTime(s.rollback.until)],
              ]}
            />
            <p className="mt-3 text-xs text-muted">A rollback restores the backup made before the upgrade. Changes made since are lost.</p>
          </Card>
        )}
      </div>

      <ConfirmDialog
        open={dialog === "upgrade"}
        onClose={close}
        onConfirm={() => request.mutate({ action: "upgrade", ...(version.trim() && { version: version.trim() }) })}
        title="Upgrade EasyRMM"
        confirmLabel="Upgrade"
        loading={request.isPending}
        error={request.error}
      >
        <p className="mb-3">EasyRMM is backed up, then upgraded, and is unavailable for a few minutes. Leave the version empty for the latest.</p>
        <TextField label="Version (optional)" value={version} onChange={(e) => setVersion(e.target.value)} placeholder="latest" autoComplete="off" />
      </ConfirmDialog>
      <ConfirmDialog
        open={dialog === "rollback"}
        onClose={close}
        onConfirm={() => request.mutate({ action: "rollback" })}
        title="Roll back EasyRMM"
        confirmLabel="Roll back"
        tone="danger"
        loading={request.isPending}
        error={request.error}
      >
        <p>
          EasyRMM goes back to <Mono>{s.rollback?.to}</Mono> and restores the backup made before the upgrade. Everything recorded since is lost, and EasyRMM is unavailable for a few minutes.
        </p>
      </ConfirmDialog>
    </div>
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
  return <Badge>{result}</Badge>;
}

