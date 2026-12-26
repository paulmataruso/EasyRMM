import { useId, useState } from "react";
import { Link } from "react-router";
import { useQueryClient } from "@tanstack/react-query";
import { Play } from "lucide-react";
import { pathKey, useApi, useList, useScriptCategories } from "../../api/hooks";
import type { Device, Script } from "../../api/types";
import { SearchInput } from "../../components/Filters";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, EmptyState, ErrorState, Field, Select, Spinner } from "../../components/ui";
import { plural } from "../../lib/format";
import { useUrlState } from "../../lib/urlState";
import { DeviceScriptRuns } from "./DeviceScriptRuns";
import { FavoriteStar } from "./FavoriteStar";
import { BuiltinBadge } from "./parts";
import { RunScriptDialog } from "./RunScriptDialog";
import { cannotRunReason, descriptionSummary, groupScripts, scriptMatches, SHELL_NAMES } from "./scriptText";

/** A chosen device on the Scripts page: the scripts to run on it, then what has run on it. */
export function DeviceScripts({ deviceId }: { deviceId: string }) {
  const [startedJobId, setStartedJobId] = useState<string>();
  return (
    <>
      <RunScriptCard deviceId={deviceId} onStarted={setStartedJobId} />
      {/* A run started above begins the history again, so it is at the top with its output open. */}
      <DeviceScriptRuns key={startedJobId ?? ""} deviceId={deviceId} startedJobId={startedJobId} />
    </>
  );
}

/**
 * The library's scripts for one device, favourites first and then by category, narrowed by typing. The server lists
 * only those for the device's platform, organization and site; one the person or the device's agent cannot run is
 * shown with why. Run opens the Run dialog for that script and device.
 */
function RunScriptCard({ deviceId, onStarted }: { deviceId: string; onStarted: (jobId: string) => void }) {
  const url = useUrlState();
  const toast = useToast();
  const client = useQueryClient();
  const categoryId = useId();
  const search = url.get("q");
  const category = url.get("category");
  const device = useApi<Device>(`/devices/${encodeURIComponent(deviceId)}`);
  const list = useList<Script>("/scripts", { deviceId });
  const categories = useScriptCategories();
  const [chosen, setChosen] = useState<string | null>(null);
  // The list carries no script text; the dialog's questions depend on it.
  const script = useApi<Script>(chosen ? `/scripts/${chosen}` : null);

  const d = device.data;
  const deviceReason = d ? cannotRunReason(d) : null;
  const shown = list.items.filter((s) => (!category || s.category === category) && scriptMatches(s, search));
  const offered = [...new Set(list.items.map((s) => s.category).filter(Boolean))];

  return (
    <Card title="Run a script" ariaLabel="Run a script">
      {deviceReason && (
        <Alert tone="info" className="mb-3">
          {deviceReason}
        </Alert>
      )}
      <div className="mb-3 flex flex-wrap items-start gap-3">
        <SearchInput value={search} onChange={(v) => url.set({ q: v })} delay={0} label="Search scripts" placeholder="Name, description or category" />
        <Field label="Category" htmlFor={categoryId} className="min-w-44">
          <Select id={categoryId} value={category} onChange={(e) => url.set({ category: e.target.value })}>
            <option value="">All</option>
            {[...new Set([...offered, ...(category ? [category] : [])])].map((c) => (
              <option key={c} value={c}>
                {c}
              </option>
            ))}
          </Select>
        </Field>
      </div>
      {list.isPending || device.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} compact />
      ) : device.isError ? (
        <ErrorState error={device.error} onRetry={() => void device.refetch()} compact />
      ) : shown.length === 0 ? (
        <EmptyState title={list.items.length === 0 ? "No script in the library runs on this device" : "No scripts match"} compact />
      ) : (
        <div className="max-h-96 overflow-y-auto rounded-md border border-line">
          {groupScripts(shown, categories.items).map((group) => (
            <section key={group.label} aria-label={group.label}>
              <h3 className="bg-raised px-3 py-1 text-xs font-medium text-muted">{group.label}</h3>
              <ul className="divide-y divide-line">
                {group.scripts.map((s) => {
                  const reason = deviceReason ?? (s.canRun ? cannotRunReason(device.data, s.shell) : "Your role does not run this script here.");
                  const summary = descriptionSummary(s.description);
                  return (
                    <li key={s.id} className="flex items-center gap-2 px-3 py-1.5">
                      <FavoriteStar script={s} />
                      <div className="min-w-0 flex-1">
                        <Link to={`/scripts/${s.id}`} className="text-sm font-medium hover:text-accent">
                          {s.name}
                        </Link>
                        {s.builtin && <BuiltinBadge className="ml-2" />}
                        <Badge className="ml-2">{SHELL_NAMES[s.shell] ?? s.shell}</Badge>
                        {summary && <p className="truncate text-xs text-muted">{summary}</p>}
                        {reason && !deviceReason && <p className="text-xs text-warn">{reason}</p>}
                      </div>
                      <Button
                        size="sm"
                        icon={<Play className="size-3.5" aria-hidden />}
                        aria-label={`Run ${s.name}`}
                        disabled={reason !== null}
                        loading={chosen === s.id && script.isPending}
                        onClick={() => setChosen(s.id)}
                      >
                        Run
                      </Button>
                    </li>
                  );
                })}
              </ul>
            </section>
          ))}
        </div>
      )}
      {list.items.length > 0 && <p className="mt-2 text-xs text-muted">{plural(shown.length, "script")}</p>}
      {chosen && script.isError && <ErrorState error={script.error} onRetry={() => void script.refetch()} compact />}
      <RunScriptDialog
        open={chosen !== null && script.data !== undefined && d !== undefined}
        onClose={() => setChosen(null)}
        script={script.data}
        device={d}
        onStarted={(job) => {
          toast.success(`Started ${job.scriptName} on ${d?.name ?? "the device"}.`);
          void client.invalidateQueries({ queryKey: pathKey(`/devices/${deviceId}/script-runs`) });
          onStarted(job.id);
        }}
      />
    </Card>
  );
}
