import { useEffect, useState } from "react";
import { api, ApiError } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { EngineCredentialsStatus } from "../../api/types";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, Spinner } from "../../components/ui";
import { formatDateTime } from "../../lib/format";

// After a leak (ADR-0057, "Amended 2026-12-03"): the patching engine's credentials. The server holds neither, so the console files a
// request and the host updater carries it out as root, keeps what it replaces until you finish, and puts it back when it fails.

const ENGINE = "/settings/incident/engine-credentials";

type Op = "replace" | "rollback" | "finish";

const ACTED: Record<Op, string> = {
  replace: "Asked the host updater to replace the credentials.",
  rollback: "Asked the host updater to put the old credentials back.",
  finish: "Asked the host updater to delete the old credentials.",
};

/** Replace the patching engine's statements key and key ring. Shows nothing where the deployment has no patching engine. */
export function EngineCredentialsCard() {
  const [waitingFor, setWaitingFor] = useState<string | null>(null);
  const status = useApi<EngineCredentialsStatus>(ENGINE, undefined, { refetchInterval: waitingFor ? 3_000 : 15_000 });
  const toast = useToast();
  const [asking, setAsking] = useState<Op | null>(null);
  const [statements, setStatements] = useState(true);
  const [keyRing, setKeyRing] = useState(true);
  const act = useApiMutation((op: Op) => api.post<EngineCredentialsStatus>(`${ENGINE}/${op}`, op === "replace" ? { statements, keyRing } : {}), {
    invalidate: [ENGINE],
    onSuccess: (r, op) => {
      toast.success(ACTED[op]);
      setWaitingFor(r.requestId ?? null);
      setAsking(null);
    },
  });
  const finishedId = status.data?.last && status.data.last.result !== "running" ? status.data.last.id : null;
  useEffect(() => {
    if (waitingFor !== null && finishedId === waitingFor) setWaitingFor(null);
  }, [waitingFor, finishedId]);
  if (status.isError && status.error instanceof ApiError && status.error.status === 404) return null;
  if (status.isPending) return <Spinner />;
  // The server restarts while the updater recreates it: keep showing what was known, and say so.
  const restarting = status.isError && waitingFor !== null;
  if (status.isError && !restarting) return null;
  const s = status.data;
  const last = s?.last ?? null;
  const running = waitingFor !== null && finishedId !== waitingFor;
  const kept = last?.kept === true && !running;
  return (
    <Card title="The patching engine's credentials">
      <div className="flex flex-col gap-3 text-sm">
        <p className="text-muted">
          Two secrets of the patching engine can be in a leaked backup set: the statements key (in the server's <code>.env</code>), which lets whoever holds it
          speak as EasyRMM to the engine, and the engine's own key ring, which seals its mail password and webhook secrets. The host updater replaces them for
          you. The server and the engine restart for a minute. The old ones are kept on the host until you finish.
        </p>
        {s && !s.available && (
          <Alert tone="warn" title="The host updater does not take requests from the console yet">
            It is installed with the next upgrade of this deployment. Until then this card cannot replace the credentials.
          </Alert>
        )}
        {running && (
          <Alert tone="info" title="Waiting for the host updater">
            {restarting
              ? "The server is restarting to take the new credentials. This page reconnects by itself."
              : last && last.id === waitingFor
                ? `Working: ${last.step}.`
                : "The request is filed. The updater picks it up within seconds."}
          </Alert>
        )}
        {!running && last && (
          <ResultView last={last} />
        )}
        {s?.available && !running && kept && (
          <div className="flex flex-wrap gap-2">
            <Button variant="primary" onClick={() => setAsking("finish")}>
              Finish: delete the old credentials…
            </Button>
            <Button onClick={() => setAsking("rollback")}>Roll back…</Button>
          </div>
        )}
        {s?.available && !running && !kept && (
          <div className="flex flex-col gap-2">
            <label className="flex items-center gap-2">
              <input type="checkbox" checked={statements} onChange={(e) => setStatements(e.target.checked)} />
              The statements key (if <code>.env</code> leaked)
            </label>
            <label className="flex items-center gap-2">
              <input type="checkbox" checked={keyRing} onChange={(e) => setKeyRing(e.target.checked)} />
              The engine's key ring (if its data directory leaked)
            </label>
            <div>
              <Button variant="danger" disabled={!statements && !keyRing} onClick={() => setAsking("replace")}>
                Replace…
              </Button>
            </div>
          </div>
        )}
      </div>
      <ConfirmDialog
        open={asking === "replace"}
        onClose={() => setAsking(null)}
        onConfirm={() => act.mutate("replace")}
        title="Replace the patching engine's credentials?"
        confirmLabel="Replace"
        tone="danger"
        loading={act.isPending}
        error={act.error}
      >
        The host updater makes {statements ? "a new statements key" : ""}
        {statements && keyRing ? " and " : ""}
        {keyRing ? "a new key ring" : ""}, then restarts the server and the patching engine. Patching pages fail for about a minute.
        {keyRing && " Afterwards enter the engine's mail password, the Slack and Teams webhook URLs and the webhook signing keys again, in Patching settings, after replacing each at its source."}{" "}
        If anything fails, the old credentials are put back by themselves.
      </ConfirmDialog>
      <ConfirmDialog
        open={asking === "rollback"}
        onClose={() => setAsking(null)}
        onConfirm={() => act.mutate("rollback")}
        title="Put the old credentials back?"
        confirmLabel="Put them back"
        loading={act.isPending}
        error={act.error}
      >
        The old credentials come back and the server and the engine restart. Use it only to get patching working again; the old credentials may have leaked.
      </ConfirmDialog>
      <ConfirmDialog
        open={asking === "finish"}
        onClose={() => setAsking(null)}
        onConfirm={() => act.mutate("finish")}
        title="Delete the old credentials?"
        confirmLabel="Delete them"
        tone="danger"
        loading={act.isPending}
        error={act.error}
      >
        Patching works with the new credentials. The host updater deletes the old ones, and you can no longer roll back.
      </ConfirmDialog>
    </Card>
  );
}

function ResultView({ last }: { last: NonNullable<EngineCredentialsStatus["last"]> }) {
  const what = [last.statements && "statements key", last.keyRing && "key ring"].filter(Boolean).join(" and ");
  const when = last.ended ? formatDateTime(last.ended) : formatDateTime(last.started);
  switch (last.result) {
    case "replaced":
      return (
        <Alert tone="ok" title="Replaced">
          The {what} was replaced on {when}, by {last.by}. The server and the engine run with the new credentials. The old ones are kept on the host until you
          finish. <Badge tone="info">Waiting for you</Badge>
        </Alert>
      );
    case "failed":
      return (
        <Alert tone="danger" title="The replacement failed">
          {last.reason ?? "The updater did not say why."} ({when})
        </Alert>
      );
    case "rolled-back":
      return <Alert tone="info" title="Rolled back">The old credentials are back ({when}, by {last.by}).</Alert>;
    case "finished":
      return <Alert tone="ok" title="Finished">The old credentials were deleted on {when}, by {last.by}.</Alert>;
    default:
      return null;
  }
}
