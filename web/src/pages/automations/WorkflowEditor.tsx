import { useMemo, useRef, useState, type DragEvent, type PointerEvent } from "react";
import { Link, useParams } from "react-router";
import { GitBranch, History, Play, Save, Timer, Zap, type LucideIcon } from "lucide-react";
import { api, errorMessage } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, ErrorState, InlineError, PageHeader, Spinner, TextareaField, TextField, cx } from "../../components/ui";
import { NodePanel } from "./NodePanel";
import {
  NODE_HEIGHT,
  NODE_LABEL,
  NODE_WIDTH,
  connect,
  defaultConfig,
  describe,
  edgePath,
  nextId,
  removeNode,
  type NodeType,
  type Workflow,
  type WorkflowGraph,
  type WorkflowNode,
} from "./model";

const ICON: Record<NodeType, LucideIcon> = { trigger: Zap, condition: GitBranch, action: Play, delay: Timer };
const ACCENT: Record<NodeType, string> = { trigger: "border-l-accent", condition: "border-l-warn", action: "border-l-ok", delay: "border-l-info" };
const PALETTE_TYPE = "application/x-easyrmm-node";

export function WorkflowEditor() {
  const { id = "" } = useParams();
  const workflow = useApi<Workflow>(`/automations/${id}`);
  if (workflow.isPending) return <Spinner />;
  if (workflow.isError) return <ErrorState error={workflow.error} onRetry={() => void workflow.refetch()} />;
  return <Editor key={`${workflow.data.id}:${workflow.data.updatedAt}`} workflow={workflow.data} />;
}

/** A connection being made: from this node's output (the answer it is for, on a condition) to the node clicked next. */
interface Linking {
  source: string;
  label?: string;
}

function Editor({ workflow }: { workflow: Workflow }) {
  const toast = useToast();
  const readOnly = !workflow.canManage;
  const [name, setName] = useState(workflow.name);
  const [description, setDescription] = useState(workflow.description);
  const [graph, setGraph] = useState<WorkflowGraph>(workflow.graph);
  const [dirty, setDirty] = useState(false);
  const [selected, setSelected] = useState<string | null>(null);
  const [linking, setLinking] = useState<Linking | null>(null);
  const canvas = useRef<HTMLDivElement>(null);

  const change = (next: WorkflowGraph) => {
    setGraph(next);
    setDirty(true);
  };
  const selectedNode = graph.nodes.find((n) => n.id === selected) ?? null;

  const save = useApiMutation((enabled: boolean | undefined) => api.put<Workflow>(`/automations/${workflow.id}`, { name, description, graph, ...(enabled === undefined ? {} : { enabled }) }), {
    invalidate: ["/automations"],
    onSuccess: (w) => {
      setDirty(false);
      toast.success(w.enabled ? "Saved. The workflow is on." : "Saved.");
    },
  });
  const run = useApiMutation(() => api.post<{ executionId: string }>(`/automations/${workflow.id}/execute`), {
    invalidate: ["/automations"],
    onSuccess: () => toast.success("Started. Its steps appear under History."),
  });

  function add(type: NodeType, at?: { x: number; y: number }) {
    if (readOnly) return;
    if (type === "trigger" && graph.nodes.some((n) => n.type === "trigger")) {
      toast.error("A workflow has one trigger.");
      return;
    }
    const idx = graph.nodes.length;
    const position = at ?? { x: 40 + (idx % 4) * (NODE_WIDTH + 50), y: 40 + Math.floor(idx / 4) * (NODE_HEIGHT + 50) };
    const node: WorkflowNode = { id: nextId(graph.nodes, type), type, config: defaultConfig(type), position };
    change({ ...graph, nodes: [...graph.nodes, node] });
    setSelected(node.id);
  }

  function onDrop(e: DragEvent) {
    const type = e.dataTransfer.getData(PALETTE_TYPE) as NodeType;
    if (!type) return;
    e.preventDefault();
    const box = canvas.current?.getBoundingClientRect();
    add(type, {
      x: Math.max(0, Math.round(e.clientX - (box?.left ?? 0) + (canvas.current?.scrollLeft ?? 0) - NODE_WIDTH / 2)),
      y: Math.max(0, Math.round(e.clientY - (box?.top ?? 0) + (canvas.current?.scrollTop ?? 0) - NODE_HEIGHT / 2)),
    });
  }

  function pick(id: string) {
    if (linking && linking.source !== id) {
      const next = connect(graph, linking.source, id, linking.label);
      if (next === graph) toast.error("That connection is not possible: it repeats one, enters the trigger or makes the workflow loop.");
      else change(next);
      setLinking(null);
    }
    setSelected(id);
  }

  const size = useMemo(
    () => ({
      w: Math.max(900, ...graph.nodes.map((n) => n.position.x + NODE_WIDTH + 80)),
      h: Math.max(520, ...graph.nodes.map((n) => n.position.y + NODE_HEIGHT + 120)),
    }),
    [graph.nodes],
  );

  const move = (id: string, x: number, y: number) =>
    change({ ...graph, nodes: graph.nodes.map((n) => (n.id === id ? { ...n, position: { x: Math.max(0, Math.round(x)), y: Math.max(0, Math.round(y)) } } : n)) });

  return (
    <>
      <PageHeader
        breadcrumb={<Link to="/automations" className="hover:text-fg">Automations</Link>}
        title={
          <span className="flex items-center gap-2">
            {workflow.name}
            <Badge tone={workflow.enabled ? "ok" : "neutral"}>{workflow.enabled ? "On" : "Off"}</Badge>
          </span>
        }
        actions={
          <>
            <Link to={`/automations/${workflow.id}/history`} className="inline-flex items-center gap-1 rounded-md px-2 py-1.5 text-sm text-muted hover:bg-hover hover:text-fg">
              <History className="size-4" aria-hidden />
              History
            </Link>
            {!readOnly && (
              <>
                <Button
                  icon={<Play className="size-4" aria-hidden />}
                  loading={run.isPending}
                  disabled={dirty}
                  title={dirty ? "Save first: Run now runs the saved workflow." : undefined}
                  onClick={() => run.mutate(undefined, { onError: (e) => toast.error(errorMessage(e)) })}
                >
                  Run now
                </Button>
                <Button loading={save.isPending && save.variables !== undefined} onClick={() => save.mutate(!workflow.enabled)}>
                  {workflow.enabled ? "Turn off" : "Save and turn on"}
                </Button>
                <Button variant="primary" icon={<Save className="size-4" aria-hidden />} loading={save.isPending && save.variables === undefined} disabled={!dirty} onClick={() => save.mutate(undefined)}>
                  Save
                </Button>
              </>
            )}
          </>
        }
      />
      {save.isError && (
        <Alert tone="danger" title="Not saved" className="mb-3">
          <InlineError error={save.error} />
        </Alert>
      )}
      {linking && (
        <Alert tone="info" className="mb-3">
          Choose the node that comes next
          {linking.label ? ` when the answer is ${linking.label}` : ""}.{" "}
          <button type="button" className="underline" onClick={() => setLinking(null)}>
            Cancel
          </button>
        </Alert>
      )}
      <div className="grid gap-3 lg:grid-cols-[11rem_minmax(0,1fr)_18rem]">
        <Card title="Add a step" padded>
          <ul className="flex flex-col gap-2" aria-label="Palette">
            {(["trigger", "condition", "action", "delay"] as NodeType[]).map((t) => {
              const Icon = ICON[t];
              return (
                <li key={t}>
                  <button
                    type="button"
                    draggable={!readOnly}
                    disabled={readOnly}
                    onDragStart={(e) => e.dataTransfer.setData(PALETTE_TYPE, t)}
                    onClick={() => add(t)}
                    className={cx("flex w-full items-center gap-2 rounded-md border border-line border-l-4 bg-raised px-2.5 py-2 text-left text-sm hover:bg-hover disabled:opacity-55", ACCENT[t])}
                    aria-label={`Add ${NODE_LABEL[t].toLowerCase()}`}
                  >
                    <Icon className="size-4 shrink-0" aria-hidden />
                    {NODE_LABEL[t]}
                  </button>
                </li>
              );
            })}
          </ul>
          <p className="mt-3 text-xs text-muted">Drag a step onto the canvas, or click it to add it.</p>
        </Card>

        <div
          ref={canvas}
          className="relative h-[34rem] overflow-auto rounded-lg border border-line bg-canvas"
          style={{ backgroundImage: "radial-gradient(var(--line) 1px, transparent 1px)", backgroundSize: "20px 20px" }}
          onDragOver={(e) => e.preventDefault()}
          onDrop={onDrop}
          data-testid="canvas"
        >
          <div className="relative" style={{ width: size.w, height: size.h }} onClick={() => setSelected(null)}>
            <svg width={size.w} height={size.h} className="pointer-events-none absolute inset-0" aria-hidden>
              {graph.edges.map((e) => {
                const from = graph.nodes.find((n) => n.id === e.source);
                const to = graph.nodes.find((n) => n.id === e.target);
                if (!from || !to) return null;
                const offset = from.type === "condition" ? (e.label === "false" ? 14 : -14) : 0;
                const { d, mid } = edgePath(from, to, offset);
                return (
                  <g key={`${e.source}>${e.target}:${e.label ?? ""}`} data-edge={`${e.source}>${e.target}`}>
                    <path d={d} fill="none" stroke="var(--line-strong)" strokeWidth={2} />
                    {e.label && (
                      <text x={mid.x} y={mid.y - 6} textAnchor="middle" fontSize="11" fill="var(--muted)">
                        {e.label}
                      </text>
                    )}
                  </g>
                );
              })}
            </svg>
            {graph.nodes.map((n) => (
              <NodeCard
                key={n.id}
                node={n}
                selected={n.id === selected}
                readOnly={readOnly}
                onSelect={() => pick(n.id)}
                onMove={(x, y) => move(n.id, x, y)}
                onLink={(label) => setLinking({ source: n.id, label })}
              />
            ))}
            {graph.nodes.length === 0 && (
              <p className="absolute inset-x-0 top-24 text-center text-sm text-muted">Start with a trigger: add one from the left.</p>
            )}
          </div>
        </div>

        <Card padded>
          {selectedNode ? (
            <NodePanel
              node={selectedNode}
              organizationId={workflow.organizationId}
              nodes={graph.nodes}
              edges={graph.edges}
              readOnly={readOnly}
              onConfig={(config) => change({ ...graph, nodes: graph.nodes.map((n) => (n.id === selectedNode.id ? { ...n, config } : n)) })}
              onDelete={() => {
                change(removeNode(graph, selectedNode.id));
                setSelected(null);
              }}
              onRemoveEdge={(edge) => change({ ...graph, edges: graph.edges.filter((x) => x !== edge) })}
            />
          ) : (
            <div className="flex flex-col gap-3">
              <h3 className="text-sm font-semibold text-fg">Workflow</h3>
              <TextField
                label="Name"
                value={name}
                maxLength={200}
                disabled={readOnly}
                onChange={(e) => {
                  setName(e.target.value);
                  setDirty(true);
                }}
              />
              <TextareaField
                label="Description"
                value={description}
                maxLength={2000}
                disabled={readOnly}
                onChange={(e) => {
                  setDescription(e.target.value);
                  setDirty(true);
                }}
              />
              <p className="text-xs text-muted">Select a step to set it up. Turning the workflow on checks that it can run.</p>
            </div>
          )}
        </Card>
      </div>
    </>
  );
}

function NodeCard({ node, selected, readOnly, onSelect, onMove, onLink }: {
  node: WorkflowNode;
  selected: boolean;
  readOnly: boolean;
  onSelect: () => void;
  onMove: (x: number, y: number) => void;
  onLink: (label?: string) => void;
}) {
  const drag = useRef<{ px: number; py: number; x: number; y: number } | null>(null);
  const Icon = ICON[node.type];

  function down(e: PointerEvent<HTMLButtonElement>) {
    if (readOnly) return;
    drag.current = { px: e.clientX, py: e.clientY, x: node.position.x, y: node.position.y };
    e.currentTarget.setPointerCapture?.(e.pointerId);
  }
  function moveTo(e: PointerEvent<HTMLButtonElement>) {
    const d = drag.current;
    if (d) onMove(d.x + e.clientX - d.px, d.y + e.clientY - d.py);
  }
  function up() {
    drag.current = null;
  }

  return (
    <div
      data-node={node.id}
      className={cx(
        "absolute rounded-md border border-l-4 bg-surface shadow-sm",
        ACCENT[node.type],
        selected ? "border-accent ring-2 ring-accent/40" : "border-line",
      )}
      style={{ left: node.position.x, top: node.position.y, width: NODE_WIDTH, height: NODE_HEIGHT }}
      onClick={(e) => e.stopPropagation()}
    >
      <button
        type="button"
        className="flex h-[3.1rem] w-full cursor-grab touch-none flex-col items-start justify-center gap-0.5 px-2.5 text-left active:cursor-grabbing"
        aria-label={`${NODE_LABEL[node.type]} ${node.id}: ${describe(node)}`}
        aria-pressed={selected}
        onClick={onSelect}
        onPointerDown={down}
        onPointerMove={moveTo}
        onPointerUp={up}
        onPointerCancel={up}
      >
        <span className="flex items-center gap-1.5 text-xs font-semibold text-fg">
          <Icon className="size-3.5" aria-hidden />
          {NODE_LABEL[node.type]}
        </span>
        <span className="w-full truncate text-xs text-muted">{describe(node)}</span>
      </button>
      {!readOnly && (
        <div className="flex justify-end gap-1 px-1.5 pb-1">
          {node.type === "condition" ? (
            <>
              <LinkButton label={`Connect ${node.id} when true`} onClick={() => onLink("true")}>
                true →
              </LinkButton>
              <LinkButton label={`Connect ${node.id} when false`} onClick={() => onLink("false")}>
                false →
              </LinkButton>
            </>
          ) : (
            <LinkButton label={`Connect ${node.id} to the next step`} onClick={() => onLink(undefined)}>
              next →
            </LinkButton>
          )}
        </div>
      )}
    </div>
  );
}

function LinkButton({ label, onClick, children }: { label: string; onClick: () => void; children: string }) {
  return (
    <button type="button" aria-label={label} onClick={onClick} className="rounded px-1.5 py-0.5 text-[11px] text-muted hover:bg-hover hover:text-fg">
      {children}
    </button>
  );
}
