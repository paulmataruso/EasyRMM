import { useState } from "react";
import { api, ApiError } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { RemoteKeysStatus } from "../../api/types";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, Spinner } from "../../components/ui";
import { formatDateTime } from "../../lib/format";

// After a leak (ADR-0057, "Amended 2026-12-03"): the credentials besides the job key, replaced from the console. Each change
// needs a step-up (the API client shows its dialog and sends the request again) and is audited by the server.

const REMOTE = "/settings/incident/remote-keys";

/** Replace MeshCentral's login and session keys. Shows nothing when remote access is off. */
export function RemoteKeysCard() {
  const status = useApi<RemoteKeysStatus>(REMOTE, undefined, { refetchInterval: 15_000 });
  const toast = useToast();
  const [asking, setAsking] = useState<"replace" | "rollback" | "finish" | null>(null);
  const act = useApiMutation((what: "replace" | "rollback" | "finish" | "apply") => api.post<RemoteKeysStatus>(`${REMOTE}/${what}`, {}), {
    invalidate: [REMOTE],
    onSuccess: (_r, what) => {
      toast.success(
        {
          replace: "New keys are in use. MeshCentral restarts to take them.",
          rollback: "The old keys are back.",
          finish: "The old keys are deleted.",
          apply: "Applied.",
        }[what],
      );
      setAsking(null);
    },
  });
  if (status.isError && status.error instanceof ApiError && status.error.status === 404) return null;
  if (status.isPending) return <Spinner />;
  if (status.isError) return null;
  const s = status.data;
  return (
    <Card title="MeshCentral's keys">
      <div className="flex flex-col gap-3 text-sm">
        <p className="text-muted">
          The login key and the session key are shared with MeshCentral, which runs remote desktops and terminals. Replace them when a backup or the server may
          have leaked. Remote sessions open now end, and MeshCentral restarts by itself.
        </p>
        {s.pending ? (
          <Alert tone="info" title="A replacement is waiting">
            The keys were replaced {s.replacedAt ? formatDateTime(s.replacedAt) : ""}. The old ones are kept sealed until you finish, so that you can roll back.{" "}
            {s.connected ? <Badge tone="ok">MeshCentral accepted the new keys</Badge> : <Badge tone="warn">MeshCentral has not accepted them yet</Badge>}
            <div className="mt-2 flex flex-wrap gap-2">
              <Button variant="primary" disabled={!s.connected} onClick={() => setAsking("finish")}>
                Finish: delete the old keys…
              </Button>
              <Button onClick={() => setAsking("rollback")}>Roll back…</Button>
              <Button onClick={() => act.mutate("apply")} loading={act.isPending && act.variables === "apply"}>
                Apply again
              </Button>
            </div>
          </Alert>
        ) : (
          <div>
            <Button variant="danger" onClick={() => setAsking("replace")}>
              Replace the keys…
            </Button>
          </div>
        )}
      </div>
      <ConfirmDialog
        open={asking === "replace"}
        onClose={() => setAsking(null)}
        onConfirm={() => act.mutate("replace")}
        title="Replace MeshCentral's keys?"
        confirmLabel="Replace the keys"
        tone="danger"
        loading={act.isPending}
        error={act.error}
      >
        New keys are made and MeshCentral restarts to take them. Open remote sessions end. The old keys are kept sealed until you finish, so you can roll back.
      </ConfirmDialog>
      <ConfirmDialog
        open={asking === "rollback"}
        onClose={() => setAsking(null)}
        onConfirm={() => act.mutate("rollback")}
        title="Roll back to the old keys?"
        confirmLabel="Put the old keys back"
        loading={act.isPending}
        error={act.error}
      >
        The old keys come back and MeshCentral restarts again. Use it only when remote access does not work with the new keys; the old keys may have leaked.
      </ConfirmDialog>
      <ConfirmDialog
        open={asking === "finish"}
        onClose={() => setAsking(null)}
        onConfirm={() => act.mutate("finish")}
        title="Delete the old keys?"
        confirmLabel="Delete the old keys"
        tone="danger"
        loading={act.isPending}
        error={act.error}
      >
        Remote access works with the new keys. The server deletes the old ones, and you can no longer roll back.
      </ConfirmDialog>
    </Card>
  );
}
