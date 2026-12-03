import { useState } from "react";
import { api, ApiError } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { AuthorityStatus } from "../../api/types";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, Spinner } from "../../components/ui";
import { formatDateTime } from "../../lib/format";

// Replacing EasyRMM's own certificate authority after a leak (ADR-0057, "Amended 2026-12-03"). Begin makes a new authority and
// has every agent learn it, beside the old one. Switch serves the new one once no agent trusts only the old. Finish deletes the
// old authority's key. Until Finish, Roll back undoes it. Each change needs a step-up and is audited by the server.

const PATH = "/settings/incident/authority";

type Step = "begin" | "switch" | "strand" | "rollback" | "finish" | "remove";

function short(fp?: string): string {
  return fp ? fp.slice(0, 16) : "";
}

/** Shows nothing unless the server uses its own certificate authority. */
export function AuthorityCard() {
  const status = useApi<AuthorityStatus>(PATH, undefined, { refetchInterval: 15_000 });
  const toast = useToast();
  const [asking, setAsking] = useState<Step | null>(null);
  const act = useApiMutation(
    (step: Step | "resend") => {
      if (step === "strand") return api.post<AuthorityStatus>(`${PATH}/switch`, { strand: true });
      return api.post<AuthorityStatus>(`${PATH}/${step}`, {});
    },
    {
      invalidate: [PATH],
      onSuccess: (_r, step) => {
        toast.success(
          {
            begin: "A new authority is made and the agents are being asked to learn it.",
            resend: "The agents were asked again.",
            switch: "The new authority is chosen. The server restarts to serve it.",
            strand: "The new authority is chosen. The server restarts to serve it.",
            rollback: "The replacement is undone.",
            finish: "The old authority is deleted. The agents are being asked to take it out of their trust.",
            remove: "The agents were asked again to take the old authority out of their trust.",
          }[step],
        );
        setAsking(null);
      },
    },
  );
  if (status.isError && status.error instanceof ApiError && status.error.status === 404) return null;
  if (status.isPending) return <Spinner />;
  if (status.isError) return null;
  const s = status.data;
  const behind = s.agents.oldOnly + s.agents.notReporting + s.agents.other;
  return (
    <Card title="The certificate authority">
      <div className="flex flex-col gap-3 text-sm">
        <p className="text-muted">
          This server signs its own certificate for agents. If a backup or the server may have leaked, replace the authority. Agents learn the new one first, beside
          the old, so none is cut off.
        </p>
        {s.phase === "none" && (
          <div>
            <Button variant="danger" onClick={() => setAsking("begin")}>
              Make a new authority…
            </Button>
          </div>
        )}
        {s.phase === "none" && s.removal && (
          <Alert tone={s.removal.remaining > 0 ? "info" : "ok"} title={s.removal.remaining > 0 ? "Taking the old authority out of the agents' trust" : "The old authority is out of every agent's trust"}>
            <p>
              Old authority <code>{short(s.removal.old)}</code>, deleted {formatDateTime(s.removal.at)}.{" "}
              {s.removal.remaining > 0
                ? `${s.removal.remaining.toLocaleString()} of ${s.removal.total.toLocaleString()} agents seen in the last 30 days still list it. Each takes it out when it is online, and only when the server's certificate verifies without it.`
                : "No agent seen in the last 30 days lists it."}
            </p>
            {s.removal.remaining > 0 && (
              <div className="mt-3">
                <Button onClick={() => act.mutate("remove")} loading={act.isPending && act.variables === "remove"}>
                  Ask the agents again
                </Button>
              </div>
            )}
          </Alert>
        )}
        {s.phase !== "none" && (
          <Alert tone={s.phase === "both" ? "info" : "warn"} title={s.phase === "both" ? "Agents are learning the new authority" : "The new authority is chosen"}>
            <p>
              Began {s.beganAt ? formatDateTime(s.beganAt) : ""}. Old authority <code>{short(s.old)}</code>, new <code>{short(s.new)}</code>.
            </p>
            <ul className="mt-2 flex flex-wrap gap-2" aria-label="Agents by the authorities they trust">
              <li>
                <Badge tone={s.agents.oldOnly ? "warn" : "neutral"}>Old only {s.agents.oldOnly}</Badge>
              </li>
              <li>
                <Badge tone="info">Both {s.agents.both}</Badge>
              </li>
              <li>
                <Badge tone="ok">New only {s.agents.newOnly}</Badge>
              </li>
              <li>
                <Badge tone={s.agents.notReporting ? "warn" : "neutral"}>Not reporting {s.agents.notReporting}</Badge>
              </li>
              {s.agents.other > 0 && (
                <li>
                  <Badge tone="warn">Other {s.agents.other}</Badge>
                </li>
              )}
            </ul>
            <p className="mt-2 text-muted">
              Agents seen in the last 30 days: {s.total.toLocaleString()}. An agent that has not reported its authorities counts as trusting the old one alone.
            </p>
            <p className="mt-2 text-muted" aria-label="Patching agents by authority">
              Patching agents with an authority of their own: {s.patch.old} on the old, {s.patch.new} on the new{s.patch.other > 0 ? `, ${s.patch.other} on another` : ""}. They
              move by themselves, a few minutes after the new authority is served, when the agent beside them is online.
            </p>
            {s.restartPending && <p className="mt-2 font-medium">The server is restarting to serve what was chosen. This page reconnects by itself.</p>}
            <div className="mt-3 flex flex-wrap gap-2">
              {s.phase === "both" && (
                <>
                  <Button variant="primary" disabled={behind > 0} onClick={() => setAsking("switch")}>
                    Switch to the new authority…
                  </Button>
                  <Button onClick={() => act.mutate("resend")} loading={act.isPending && act.variables === "resend"}>
                    Ask the agents again
                  </Button>
                  {behind > 0 && (
                    <Button variant="danger" onClick={() => setAsking("strand")}>
                      Switch anyway…
                    </Button>
                  )}
                </>
              )}
              {s.phase === "switched" && (
                <Button variant="primary" disabled={s.restartPending} onClick={() => setAsking("finish")}>
                  Finish: delete the old authority…
                </Button>
              )}
              <Button onClick={() => setAsking("rollback")}>Roll back…</Button>
            </div>
          </Alert>
        )}
      </div>
      <ConfirmDialog open={asking === "begin"} onClose={() => setAsking(null)} onConfirm={() => act.mutate("begin")} title="Make a new authority?" confirmLabel="Make it" tone="danger" loading={act.isPending} error={act.error}>
        A new authority and a new server key are made. Nothing changes for the agents yet: they are asked to trust the new authority beside the old one, which takes
        as long as they take to connect.
      </ConfirmDialog>
      <ConfirmDialog open={asking === "switch"} onClose={() => setAsking(null)} onConfirm={() => act.mutate("switch")} title="Switch to the new authority?" confirmLabel="Switch" loading={act.isPending} error={act.error}>
        The server serves the new authority from its next start, and restarts now. Install commands change, because they pin the server&apos;s key. You can still roll back.
      </ConfirmDialog>
      <ConfirmDialog
        open={asking === "strand"}
        onClose={() => setAsking(null)}
        onConfirm={() => act.mutate("strand")}
        title="Switch while agents are behind?"
        confirmLabel="Switch anyway"
        tone="danger"
        loading={act.isPending}
        error={act.error}
      >
        {behind.toLocaleString()} agent{behind === 1 ? "" : "s"} do not trust the new authority and will lose contact with the server. They have to be uninstalled and
        installed again. Switch only when you know they are gone for good.
      </ConfirmDialog>
      <ConfirmDialog open={asking === "rollback"} onClose={() => setAsking(null)} onConfirm={() => act.mutate("rollback")} title="Undo the replacement?" confirmLabel="Roll back" loading={act.isPending} error={act.error}>
        {s.phase === "switched"
          ? "The old authority is served again, and the server restarts. Use it only when the new one does not work; the old one may have leaked."
          : "The new authority is dropped. Agents keep trusting both until they are reinstalled, which is harmless."}
      </ConfirmDialog>
      <ConfirmDialog open={asking === "finish"} onClose={() => setAsking(null)} onConfirm={() => act.mutate("finish")} title="Delete the old authority?" confirmLabel="Delete it" tone="danger" loading={act.isPending} error={act.error}>
        The server deletes the old authority&apos;s key, and you can no longer roll back. Every agent is then asked to take the old authority out of the ones it trusts,
        each only when the server&apos;s certificate verifies without it.
      </ConfirmDialog>
    </Card>
  );
}
