// The shapes of automation workflows (server/internal/automation, ADR-0093) and the editor's pure helpers.

export type NodeType = "trigger" | "condition" | "action" | "delay";

export interface WorkflowNode {
  id: string;
  type: NodeType;
  /** The settings of the node's type; `kind` picks the trigger, condition or action. */
  config: Record<string, unknown>;
  position: { x: number; y: number };
}

export interface WorkflowEdge {
  source: string;
  target: string;
  /** "true" or "false" on an edge leaving a condition. */
  label?: string;
}

export interface WorkflowGraph {
  nodes: WorkflowNode[];
  edges: WorkflowEdge[];
}

export interface Workflow {
  id: string;
  organizationId: string;
  name: string;
  description: string;
  graph: WorkflowGraph;
  enabled: boolean;
  createdBy: string | null;
  createdAt: string;
  updatedAt: string;
  canManage: boolean;
}

export type RunState = "running" | "waiting" | "completed" | "failed";
export type StepState = "pending" | "running" | "waiting" | "completed" | "failed" | "skipped";

export interface RunStep {
  id: string;
  seq: number;
  nodeId: string;
  nodeType: NodeType;
  state: StepState;
  startedAt: string | null;
  completedAt: string | null;
  input?: Record<string, unknown>;
  output?: Record<string, unknown>;
  error?: string;
}

export interface WorkflowRun {
  id: string;
  workflowId: string;
  workflowName?: string;
  organizationId: string;
  triggerEvent: Record<string, unknown>;
  state: RunState;
  startedAt: string;
  completedAt: string | null;
  error?: string;
  /** Only when one execution is read. */
  steps?: RunStep[];
}

export const NODE_WIDTH = 190;
export const NODE_HEIGHT = 78;

export const NODE_LABEL: Record<NodeType, string> = {
  trigger: "Trigger",
  condition: "Condition",
  action: "Action",
  delay: "Delay",
};

export const TRIGGER_KINDS: [string, string][] = [
  ["alert", "An alert opens"],
  ["schedule", "On a schedule"],
  ["manual", "Run by hand"],
  ["device_online", "A device comes online"],
  ["device_offline", "A device goes offline"],
  ["device_added", "A device is added"],
  ["device_removed", "A device is removed"],
];

/** What each device trigger means, shown under the trigger's settings. */
export const DEVICE_TRIGGER_HINTS: Record<string, string> = {
  device_online: "Starts when a device that was reported offline checks in again.",
  device_offline: "Starts once when a device has missed three check-ins. A device that was already offline is not reported again.",
  device_added: "Starts when a new device enrolls, or when an enrollment request is approved.",
  device_removed: "Starts when a device is removed. The device is already gone, so its actions cannot act on it.",
};

export const CONDITION_KINDS: [string, string][] = [
  ["platform", "Device platform is"],
  ["group", "Device is in group"],
  ["tag", "Device has tag"],
  ["alert_kind", "Alert kind is"],
  ["expression", "Custom expression"],
];

export const ACTION_KINDS: [string, string][] = [
  ["run_script", "Run a script"],
  ["send_email", "Send an e-mail"],
  ["suppress_alert", "Suppress the alert"],
  ["add_tag", "Add a tag"],
  ["remove_tag", "Remove a tag"],
  ["move_group", "Move to a device group"],
];

export const PLATFORMS = ["windows", "linux", "macos", "other"];

/** What a new node of each type starts with. */
export function defaultConfig(type: NodeType): Record<string, unknown> {
  switch (type) {
    case "trigger":
      return { kind: "alert" };
    case "condition":
      return { kind: "platform", value: "windows" };
    case "action":
      return { kind: "add_tag", tag: "" };
    case "delay":
      return { minutes: 5 };
  }
}

/** A new node's id: the type and the first number not in use. */
export function nextId(nodes: WorkflowNode[], type: NodeType): string {
  const used = new Set(nodes.map((n) => n.id));
  for (let i = 1; ; i++) if (!used.has(`${type}-${i}`)) return `${type}-${i}`;
}

export function labelOf(list: [string, string][], kind: unknown): string {
  return list.find(([k]) => k === kind)?.[1] ?? "Not set";
}

const text = (v: unknown) => (typeof v === "string" ? v : "");

/** The one line a node's card shows under its title. */
export function describe(node: WorkflowNode): string {
  const c = node.config;
  switch (node.type) {
    case "trigger": {
      const base = labelOf(TRIGGER_KINDS, c.kind);
      if (c.kind === "schedule") return `${base}: ${text(c.cron) || "no schedule"}`;
      if (c.kind === "alert" && text(c.alertKind)) return `${base} (${text(c.alertKind)})`;
      return base;
    }
    case "condition": {
      if (c.kind === "expression") return text(c.expression) || "No expression";
      const label = labelOf(CONDITION_KINDS, c.kind);
      return text(c.value) ? `${label} ${text(c.value)}` : label;
    }
    case "action": {
      const label = labelOf(ACTION_KINDS, c.kind);
      if (c.kind === "add_tag" || c.kind === "remove_tag") return text(c.tag) ? `${label}: ${text(c.tag)}` : label;
      return label;
    }
    case "delay":
      return `Wait ${typeof c.minutes === "number" ? c.minutes : "?"} min`;
  }
}

/** Where an edge leaves a node (its right side) and enters another (its left side). */
export function edgePath(from: WorkflowNode, to: WorkflowNode, offset = 0): { d: string; mid: { x: number; y: number } } {
  const x1 = from.position.x + NODE_WIDTH;
  const y1 = from.position.y + NODE_HEIGHT / 2 + offset;
  const x2 = to.position.x;
  const y2 = to.position.y + NODE_HEIGHT / 2;
  const dx = Math.max(40, Math.abs(x2 - x1) / 2);
  return {
    d: `M ${x1} ${y1} C ${x1 + dx} ${y1}, ${x2 - dx} ${y2}, ${x2} ${y2}`,
    mid: { x: (x1 + x2) / 2, y: (y1 + y2) / 2 },
  };
}

/** Whether adding source -> target would make the graph loop. */
export function wouldLoop(edges: WorkflowEdge[], source: string, target: string): boolean {
  if (source === target) return true;
  const seen = new Set<string>();
  const stack = [target];
  while (stack.length > 0) {
    const id = stack.pop()!;
    if (id === source) return true;
    if (seen.has(id)) continue;
    seen.add(id);
    for (const e of edges) if (e.source === id) stack.push(e.target);
  }
  return false;
}

/** Removes a node and the edges that touch it. */
export function removeNode(graph: WorkflowGraph, id: string): WorkflowGraph {
  return {
    nodes: graph.nodes.filter((n) => n.id !== id),
    edges: graph.edges.filter((e) => e.source !== id && e.target !== id),
  };
}

/** Adds an edge, unless it is a repeat, leads into the trigger, or would loop. Returns the same graph when it does not. */
export function connect(graph: WorkflowGraph, source: string, target: string, label?: string): WorkflowGraph {
  const to = graph.nodes.find((n) => n.id === target);
  if (!to || to.type === "trigger") return graph;
  if (graph.edges.some((e) => e.source === source && e.target === target && (e.label ?? "") === (label ?? ""))) return graph;
  if (wouldLoop(graph.edges, source, target)) return graph;
  return { ...graph, edges: [...graph.edges, label ? { source, target, label } : { source, target }] };
}
