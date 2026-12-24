// Settings > Import from TacticalRMM (ADR-0123): the imports made, and the wizard. Super administrators only.

import { useCallback, useState } from "react";
import { useApi, useList } from "../../../api/hooks";
import { Badge, Button, Card, cx, EmptyState, ErrorState, Spinner, TableWrap } from "../../../components/ui";
import { formatDateTime, plural } from "../../../lib/format";
import { useUrlState } from "../../../lib/urlState";
import { BASE, type Joins, type Plan, type Progress, type TrmmImport, type Visible } from "./api";
import { ChooseStep } from "./ChooseStep";
import { ConnectStep } from "./ConnectStep";
import { MoveStep } from "./MoveStep";
import { ImportStep, NO_JOINS, PreviewStep, type Zones } from "./PlanSteps";
import { ProgressStep } from "./ProgressStep";
import type { HeldKey } from "./shared";

const NEW = "new";

const STEPS = [
  { id: "connect", label: "Connect" },
  { id: "choose", label: "Choose sites" },
  { id: "preview", label: "Preview" },
  { id: "import", label: "Import" },
  { id: "move", label: "Move computers" },
  { id: "progress", label: "Progress" },
] as const;
type StepId = (typeof STEPS)[number]["id"];

export function TrmmImportTab() {
  const url = useUrlState();
  const open = url.get("import");
  // The wizard holds the API key: closing it, or leaving the page, unmounts it and the key is gone.
  if (open) return <Wizard importId={open === NEW ? null : open} />;
  return <ImportList />;
}

function resumeAt(imp: TrmmImport): StepId {
  if (imp.activeRunId || imp.importedAt) return "progress";
  return imp.sites.length > 0 ? "preview" : "choose";
}

function ImportList() {
  const url = useUrlState();
  const q = useList<TrmmImport>(BASE);
  if (q.isPending) return <Spinner />;
  if (q.isError) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;
  const start = (
    <Button variant="primary" onClick={() => url.set({ import: NEW, step: null })}>
      New import
    </Button>
  );
  return (
    <Card title="Imports" actions={q.items.length > 0 ? start : undefined} padded={false}>
      {q.items.length === 0 ? (
        <EmptyState title="Nothing imported yet" action={start}>
          Bring clients, sites and computers over from TacticalRMM, then have it install EasyRMM&rsquo;s agent on the computers you choose. TacticalRMM&rsquo;s agent stays.
        </EmptyState>
      ) : (
        <TableWrap className="rounded-none border-0">
          <table className="table-base">
            <thead>
              <tr>
                <th>TacticalRMM</th>
                <th>Started</th>
                <th>By</th>
                <th>Sites</th>
                <th>Status</th>
                <th>
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {q.items.map((i) => (
                <tr key={i.id}>
                  <td>
                    <span className="block font-medium">{i.address}</span>
                    <span className="block text-xs text-muted">Version {i.version}</span>
                  </td>
                  <td>{formatDateTime(i.createdAt)}</td>
                  <td>{i.createdBy}</td>
                  <td>{plural(i.sites.length, "site")}</td>
                  <td>
                    <Badge tone={i.activeRunId ? "info" : i.importedAt ? "ok" : "neutral"}>{i.activeRunId ? "Moving" : i.importedAt ? "Imported" : "Not imported"}</Badge>
                  </td>
                  <td className="text-right">
                    <Button size="sm" onClick={() => url.set({ import: i.id, step: resumeAt(i) })} aria-label={`Open the import from ${i.address}`}>
                      Open
                    </Button>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
    </Card>
  );
}

function Wizard({ importId }: { importId: string | null }) {
  const url = useUrlState();
  // The key is kept with the import it was entered for, in memory only.
  const [held, setHeld] = useState<{ id: string; value: string } | null>(null);
  const [visible, setVisible] = useState<Visible | null>(null);
  const [zones, setZones] = useState<Zones>({});
  const [joins, setJoins] = useState<Joins>(NO_JOINS);
  const [result, setResult] = useState<Plan | null>(null);
  const [runId, setRunId] = useState<string | null>(null);
  const [again, setAgain] = useState<string[]>([]);
  const q = useApi<Progress>(importId ? `${BASE}/${importId}` : null);
  const onVisible = useCallback((v: Visible) => setVisible(v), []);

  const imp = q.data?.import;
  const requested = url.get("step");
  const step: StepId = !importId ? "connect" : (STEPS.find((s) => s.id === requested && s.id !== "connect")?.id ?? (imp ? resumeAt(imp) : "choose"));
  const go = (s: StepId) => url.set({ step: s });
  const close = () => url.set({ import: null, step: null });
  const can: Record<StepId, boolean> = {
    connect: !importId,
    choose: Boolean(imp),
    preview: Boolean(imp && imp.sites.length > 0),
    import: Boolean(imp?.importedAt),
    move: Boolean(imp?.importedAt),
    progress: Boolean(imp?.importedAt),
  };
  const apiKey: HeldKey = {
    value: held && held.id === importId ? held.value : "",
    set: (value) => setHeld(importId && value ? { id: importId, value } : null),
  };

  return (
    <div className="flex flex-col gap-5">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <nav aria-label="Steps">
          <ol className="flex flex-wrap items-center gap-1 text-xs">
            {STEPS.map((s, i) => (
              <li key={s.id}>
                <button
                  type="button"
                  aria-current={s.id === step ? "step" : undefined}
                  disabled={!can[s.id] && s.id !== step}
                  onClick={() => go(s.id)}
                  className={cx(
                    "flex items-center gap-1.5 rounded-md px-1.5 py-1 font-medium",
                    s.id === step ? "bg-accent-soft text-fg" : "text-muted hover:text-fg disabled:opacity-60 disabled:hover:text-muted",
                  )}
                >
                  <span className={cx("grid size-5 place-items-center rounded-full border text-[11px] tabular-nums", s.id === step ? "border-accent bg-accent text-accent-fg" : "border-line")}>
                    {i + 1}
                  </span>
                  {s.label}
                </button>
              </li>
            ))}
          </ol>
        </nav>
        <Button size="sm" onClick={close}>
          Close
        </Button>
      </div>
      {imp && (
        <p className="text-sm text-muted">
          {imp.address}, TacticalRMM {imp.version}
        </p>
      )}
      {step === "connect" ? (
        <ConnectStep
          onConnected={(r, key) => {
            setHeld({ id: r.import.id, value: key });
            setVisible(r.visible);
            url.set({ import: r.import.id, step: "choose" });
          }}
        />
      ) : q.isError && !q.data ? (
        <ErrorState error={q.error} onRetry={() => void q.refetch()} />
      ) : !q.data || !imp ? (
        <Spinner />
      ) : (
        <>
          {step === "choose" && (
            <ChooseStep
              imp={imp}
              apiKey={apiKey}
              visible={visible}
              onVisible={onVisible}
              onSaved={() => {
                // Choices are for the sites as they were.
                setJoins(NO_JOINS);
                go("preview");
              }}
            />
          )}
          {step === "preview" && (
            <PreviewStep
              imp={imp}
              apiKey={apiKey}
              zones={zones}
              onZones={setZones}
              joins={joins}
              onJoins={setJoins}
              onImported={(plan) => {
                setResult(plan);
                go("import");
              }}
            />
          )}
          {step === "import" && <ImportStep imp={imp} result={result} onMove={() => go("move")} />}
          {step === "move" && (
            <MoveStep
              progress={q.data}
              preselected={again}
              onStarted={(run) => {
                setRunId(run.id);
                setAgain([]);
                go("progress");
              }}
            />
          )}
          {step === "progress" && (
            <ProgressStep
              progress={q.data}
              apiKey={apiKey}
              runId={runId}
              onRun={setRunId}
              onMoveAgain={(ids) => {
                setAgain(ids);
                go("move");
              }}
              refetch={() => void q.refetch()}
            />
          )}
        </>
      )}
    </div>
  );
}
