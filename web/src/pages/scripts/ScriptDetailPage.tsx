import { useState } from "react";
import { Link, useNavigate, useParams } from "react-router";
import { Copy, Pencil, Play, Trash2 } from "lucide-react";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { Script } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { FROM_PARENT } from "../../lib/leaveForm";
import { Alert, buttonClasses, Button, Card, ErrorState, KeyValueList, Mono, PageHeader, Spinner } from "../../components/ui";
import { formatDateTime } from "../../lib/format";
import { JobsTable } from "../jobs/JobsPage";
import { FavoriteStar } from "./FavoriteStar";
import { BuiltinBadge, CodeView, ScriptDescription, SelfPatchingWarning } from "./parts";
import { RunScriptDialog } from "./RunScriptDialog";
import { useCanWriteScripts } from "./ScriptsPage";
import { fallbackText, formatBytes, formatSeconds, PLATFORM_NAMES, scriptScope, SHELL_NAMES, SHELL_PLATFORM } from "./scriptText";

export function ScriptDetailPage() {
  const { id = "" } = useParams();
  const { can } = useAuth();
  const navigate = useNavigate();
  const toast = useToast();
  const canWrite = useCanWriteScripts();
  const script = useApi<Script>(`/scripts/${id}`);
  const [running, setRunning] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const remove = useApiMutation(() => api.del(`/scripts/${id}`), {
    invalidate: ["/scripts"],
    onSuccess: () => {
      toast.success(`Deleted ${script.data?.name ?? "the script"}. Jobs that ran it keep their copy.`);
      navigate("/scripts", { replace: true });
    },
  });

  if (script.isPending) return <Spinner />;
  if (script.isError) return <ErrorState error={script.error} onRetry={() => void script.refetch()} />;
  const s = script.data;
  // Nobody changes or deletes a built-in script (ADR-0094); the server says so too.
  const editable = s.canEdit && !s.builtin;

  return (
    <>
      <PageHeader
        breadcrumb={
          <Link to="/scripts" className="hover:text-fg">
            Scripts
          </Link>
        }
        title={s.name}
        subtitle={
          <>
            {s.builtin && <BuiltinBadge className="mr-2" />}
            {SHELL_NAMES[s.shell] ?? s.shell} script · {scriptScope(s)}
          </>
        }
        actions={
          <>
            <FavoriteStar script={s} />
            {editable && (
              <Button variant="danger-ghost" icon={<Trash2 className="size-4" aria-hidden />} onClick={() => setDeleting(true)}>
                Delete
              </Button>
            )}
            {canWrite && (
              <Link to={`/scripts/new?from=${s.id}`} state={FROM_PARENT} className={buttonClasses("secondary")}>
                <Copy className="size-4" aria-hidden />
                Duplicate
              </Link>
            )}
            {editable && (
              <Link to={`/scripts/${s.id}/edit`} state={FROM_PARENT} className={buttonClasses("secondary")}>
                <Pencil className="size-4" aria-hidden />
                Edit
              </Link>
            )}
            {s.canRun && (
              <Button variant="primary" icon={<Play className="size-4" aria-hidden />} onClick={() => setRunning(true)}>
                Run
              </Button>
            )}
          </>
        }
      />

      {s.builtin && (
        <Alert tone="info" title="This is a built-in script" className="mb-5">
          It comes with EasyRMM and is updated when EasyRMM is upgraded, so it cannot be changed or deleted here.{" "}
          {canWrite ? (
            <>
              <strong className="font-medium">Duplicate</strong> makes a version of your own that you can change; an upgrade never touches it.
            </>
          ) : (
            "An administrator can duplicate it to make a version of your own."
          )}
        </Alert>
      )}

      <div className="grid grid-cols-1 items-start gap-5 xl:grid-cols-3">
        <div className="flex min-w-0 flex-col gap-5 xl:col-span-2">
          {s.description && (
            <Card title="Description">
              <ScriptDescription text={s.description} />
            </Card>
          )}
          <Card title="Script" className="min-w-0">
            <SelfPatchingWarning shell={s.shell} body={s.body ?? ""} className="mb-3" />
            <CodeView code={s.body ?? ""} label={`${s.name} script`} />
          </Card>
        </div>
        <Card title="Details">
          <KeyValueList
            narrow
            items={[
              ["Source", s.builtin ? "Built-in (comes with EasyRMM)" : "Yours"],
              ["Category", s.category || <span className="text-muted">None</span>],
              ["Runs in", scriptScope(s)],
              ["Platform", PLATFORM_NAMES[SHELL_PLATFORM[s.shell]] ?? "Unknown"],
              ["Shell", SHELL_NAMES[s.shell] ?? s.shell],
              ...(s.shell === "pwsh" ? [["Without PowerShell 7", fallbackText(s.pwshFallback)] as [string, string]] : []),
              ["Timeout", formatSeconds(s.timeoutSeconds)],
              ["Size", formatBytes(s.size)],
              ["SHA-256", <Mono key="h">{s.sha256}</Mono>],
              ["Updated", formatDateTime(s.updatedAt)],
              ["Added", formatDateTime(s.createdAt)],
            ]}
          />
        </Card>
      </div>

      {can("job.view") && (
        <section className="mt-5">
          <h2 className="mb-2 text-sm font-semibold">Recent jobs</h2>
          <JobsTable params={{ scriptId: s.id }} empty="This script has not run yet." />
        </section>
      )}

      <RunScriptDialog open={running} onClose={() => setRunning(false)} script={s} />
      <ConfirmDialog
        open={deleting}
        onClose={() => setDeleting(false)}
        onConfirm={() => remove.mutate()}
        title={`Delete ${s.name}?`}
        confirmLabel="Delete script"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
        confirmText={s.name}
      >
        It leaves the library at once. Jobs that already ran it keep their own copy and results; runs still waiting for a device go ahead.
      </ConfirmDialog>
    </>
  );
}
