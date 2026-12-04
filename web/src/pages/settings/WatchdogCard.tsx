import { useState } from "react";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { WatchdogEvent, WatchdogView } from "../../api/types";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, ErrorState, Spinner, TextField } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";

// ADR-0097: the host watchdog. It runs on the host every minute: it restarts a service that stays unhealthy, reboots the host when its disk went
// read-only and reads again, and checks the database after an unclean stop. This page sets what it may do, shows what it did, and holds the
// address of a service outside EasyRMM that is called every minute, so that someone is told when EasyRMM itself is down.

const PATH = "/updater/watchdog";

type Action = "restart" | "reboot" | "check";

const ACTIONS: { key: Action; label: string; hint: string }[] = [
  { key: "restart", label: "Restart a service that stays unhealthy", hint: "After 3 minutes, at most 3 times an hour, with a longer wait each time. Then it stops and tells you." },
  {
    key: "reboot",
    label: "Reboot the host when its disk went read-only",
    hint: "Only when the disk reads fine again, at most once in 6 hours. The reboot lets the file system check run.",
  },
  { key: "check", label: "Check the database after an unclean stop", hint: "Runs once PostgreSQL is back, and tells you the result." },
];

const SEVERITY_TONE: Record<WatchdogEvent["severity"], "neutral" | "warn" | "danger"> = { info: "neutral", warning: "warn", critical: "danger" };

/** The recoveries nobody has acknowledged yet, for the top of the Updates page. */
export function WatchdogBanner() {
  const toast = useToast();
  const q = useApi<WatchdogView>(PATH, undefined, { refetchInterval: 30_000, staleTime: 10_000 });
  const ack = useApiMutation(() => api.post<WatchdogView>(`${PATH}/acknowledge`, {}), {
    invalidate: [PATH, "/audit"],
    onSuccess: () => toast.success("Dismissed."),
  });
  const banner = q.data?.banner ?? [];
  if (banner.length === 0) return null;
  return (
    <div data-testid="watchdog-banner">
      <Alert tone="warn" title={banner.length === 1 ? "The host watchdog acted" : `The host watchdog acted ${banner.length} times`}>
        <ul className="list-disc space-y-1 pl-4">
          {banner.map((e) => (
            <li key={e.id}>
              <span className="text-muted">{formatRelative(e.at)}:</span> {e.summary}
            </li>
          ))}
        </ul>
        <Button className="mt-2" size="sm" variant="secondary" loading={ack.isPending} onClick={() => ack.mutate(undefined)}>
          Dismiss
        </Button>
      </Alert>
    </div>
  );
}

/** Settings → Updates → Watchdog. */
export function WatchdogCard() {
  const toast = useToast();
  const q = useApi<WatchdogView>(PATH, undefined, { refetchInterval: 30_000, staleTime: 10_000 });
  const [url, setUrl] = useState("");
  const save = useApiMutation((body: { restart?: boolean; reboot?: boolean; check?: boolean; heartbeatUrl?: string }) => api.put<WatchdogView>(PATH, body), {
    invalidate: [PATH, "/audit"],
    onSuccess: (_r, vars) => {
      if (vars.heartbeatUrl !== undefined) {
        setUrl("");
        toast.success(vars.heartbeatUrl === "" ? "The heartbeat is off." : "The heartbeat address is saved.");
      }
    },
  });
  const test = useApiMutation(() => api.post<{ ok: boolean; error?: string }>(`${PATH}/heartbeat-test`, {}), {
    invalidate: [PATH],
    onSuccess: (r) => (r.ok ? toast.success("The address answered.") : toast.error(`The address did not answer: ${r.error ?? "unknown error"}`)),
  });

  if (q.isPending) return <Spinner />;
  if (!q.data) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;
  const v = q.data;
  const s = v.settings;
  const stale = v.lastRun ? Date.now() - new Date(v.lastRun).getTime() > 5 * 60_000 : false;
  const pending = v.applied && (v.applied.restart !== s.restart || v.applied.reboot !== s.reboot || v.applied.check !== s.check);
  return (
    <Card title="Watchdog" id="watchdog">
      <div className="flex flex-col gap-4 text-sm">
        <p className="text-muted">
          A small program on the host looks at EasyRMM every minute. It works even when EasyRMM itself is down, and never while an upgrade runs.
        </p>
        {!v.available ? (
          <Alert tone="info" title="The watchdog has not reported yet">
            It is installed on the host by setup.sh and by upgrades. It reports within a few minutes of being installed.
          </Alert>
        ) : (
          <p className="text-muted">
            Last ran {v.lastRun ? formatRelative(v.lastRun) : "—"}.{stale && " It has not run for a while: look at easyrmm-watchdog.timer on the host."}
          </p>
        )}
        {v.readOnly && (
          <Alert tone="danger" title="The host's disk is read-only">
            Something went wrong with the host&apos;s disk. If it reads fine again, the watchdog reboots the host to check it.
          </Alert>
        )}
        <fieldset className="flex flex-col gap-3" disabled={save.isPending}>
          <legend className="sr-only">What the watchdog may do</legend>
          {ACTIONS.map((a) => (
            <label key={a.key} className="flex items-start gap-2">
              <input type="checkbox" className="mt-1 size-4 accent-accent" checked={s[a.key]} onChange={(e) => save.mutate({ [a.key]: e.target.checked })} />
              <span>
                {a.label}
                <span className="block text-xs text-muted">{a.hint}</span>
              </span>
            </label>
          ))}
        </fieldset>
        {save.isError && <ErrorState error={save.error} compact />}
        {pending && <p className="text-xs text-muted">The host has not applied the change yet. It does within a few minutes.</p>}
        {v.checksums && (
          <p className="text-xs text-muted">
            PostgreSQL data checksums: <span className="font-medium">{v.checksums}</span>.
          </p>
        )}

        <div className="border-t border-line pt-4">
          <h3 className="mb-1 font-medium">Heartbeat</h3>
          <p className="mb-2 text-xs text-muted">
            EasyRMM calls this address every minute while it works. Give it to a service outside EasyRMM (a dead man&apos;s switch such as Healthchecks or Uptime
            Kuma) and it tells you when the calls stop. The address can hold a secret, so it is not shown again.
          </p>
          {s.heartbeatConfigured ? (
            <div className="mb-2 flex flex-wrap items-center gap-2">
              <Badge tone="ok">On</Badge>
              <span>
                Calling <span className="font-mono">{s.heartbeatHost}</span>
              </span>
              {v.heartbeat.at && (
                <Badge tone={v.heartbeat.ok ? "ok" : "danger"}>
                  {v.heartbeat.ok ? "Last call worked" : `Last call failed: ${v.heartbeat.error ?? ""}`} {formatRelative(v.heartbeat.at)}
                </Badge>
              )}
              <Button size="sm" variant="secondary" loading={test.isPending} onClick={() => test.mutate(undefined)}>
                Test now
              </Button>
              <Button size="sm" variant="secondary" disabled={save.isPending} onClick={() => save.mutate({ heartbeatUrl: "" })}>
                Turn off
              </Button>
            </div>
          ) : (
            <p className="mb-2 text-muted">Off.</p>
          )}
          <form
            className="flex flex-wrap items-end gap-2"
            onSubmit={(e) => {
              e.preventDefault();
              if (url.trim()) save.mutate({ heartbeatUrl: url.trim() });
            }}
          >
            <TextField
              label={s.heartbeatConfigured ? "Replace the address" : "Address"}
              placeholder="https://hc-ping.com/…"
              value={url}
              onChange={(e) => setUrl(e.target.value)}
              className="min-w-72"
              autoComplete="off"
              spellCheck={false}
            />
            <Button type="submit" disabled={!url.trim()} loading={save.isPending}>
              Save
            </Button>
          </form>
        </div>

        <div className="border-t border-line pt-4">
          <h3 className="mb-2 font-medium">What it did</h3>
          {v.events.length === 0 ? (
            <p className="text-muted">Nothing yet.</p>
          ) : (
            <ul className="divide-y divide-line" data-testid="watchdog-events">
              {v.events.slice(0, 10).map((e) => (
                <li key={e.id} className="flex flex-wrap items-start gap-2 py-2">
                  <Badge tone={SEVERITY_TONE[e.severity]}>{e.severity}</Badge>
                  <span className="min-w-0 flex-1">{e.summary}</span>
                  <span className="text-xs text-muted" title={formatDateTime(e.at)}>
                    {formatRelative(e.at)}
                  </span>
                </li>
              ))}
            </ul>
          )}
        </div>
      </div>
    </Card>
  );
}
