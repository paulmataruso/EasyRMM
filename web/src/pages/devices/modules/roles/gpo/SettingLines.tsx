import { Badge } from "../../../../../components/ui";
import type { SettingNode } from "./types";

const STATE_TONE: Record<string, "ok" | "warn" | "neutral"> = { Enabled: "ok", Disabled: "warn" };

function Line({ node, depth }: { node: SettingNode; depth: number }) {
  const kids = node.children ?? [];
  return (
    <li className="py-0.5">
      <div className="flex flex-wrap items-baseline gap-x-2 text-sm">
        <span className={depth === 0 ? "font-medium" : "text-muted"}>{node.label}</span>
        {node.state && <Badge tone={STATE_TONE[node.state] ?? "neutral"}>{node.state}</Badge>}
        {node.value && <span className="break-all">{node.value}</span>}
      </div>
      {kids.length > 0 && (
        <ul className="ml-4 border-l border-line pl-3">
          {kids.map((k, i) => (
            <Line key={i} node={k} depth={depth + 1} />
          ))}
        </ul>
      )}
    </li>
  );
}

/** The settings of an area as Microsoft's own report lists them, read-only: what a GPO holds where the console has no editor. */
export function SettingLines({ settings }: { settings: SettingNode[] }) {
  return (
    <ul>
      {settings.map((s, i) => (
        <Line key={i} node={s} depth={0} />
      ))}
    </ul>
  );
}
