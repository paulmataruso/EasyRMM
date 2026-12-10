import { useState } from "react";
import { ChevronRight } from "lucide-react";
import { cx } from "../../../components/ui";
import type { TreeNode } from "./captureText";

/** The key of a node: its place in the tree, so that a selection survives the tree being drawn again. */
type Path = string;

/**
 * The protocol tree of one packet, as Wireshark shows it: a line for each protocol, each of them opened to its
 * fields. Choosing a line marks its bytes in the hex pane. The top lines start closed except the last protocol.
 */
export function DetailTree({ nodes, selected, onSelect }: { nodes: TreeNode[]; selected: Path | null; onSelect: (path: Path, node: TreeNode) => void }) {
  return (
    <ul role="tree" aria-label="Packet details" className="font-mono text-xs">
      {nodes.map((n, i) => (
        <Node key={i} node={n} path={String(i)} depth={0} initiallyOpen={i === nodes.length - 1} selected={selected} onSelect={onSelect} />
      ))}
    </ul>
  );
}

function Node({ node, path, depth, initiallyOpen, selected, onSelect }: {
  node: TreeNode;
  path: Path;
  depth: number;
  initiallyOpen: boolean;
  selected: Path | null;
  onSelect: (path: Path, node: TreeNode) => void;
}) {
  const kids = node.n ?? [];
  const [open, setOpen] = useState(initiallyOpen);
  const isSelected = selected === path;
  return (
    <li role="treeitem" aria-expanded={kids.length > 0 ? open : undefined} aria-selected={isSelected}>
      <div
        className={cx("flex cursor-default items-start gap-1 rounded-sm py-px pr-2", isSelected ? "bg-accent text-white" : "hover:bg-hover")}
        style={{ paddingLeft: depth * 14 + 4 }}
        onClick={() => onSelect(path, node)}
        onDoubleClick={() => kids.length > 0 && setOpen(!open)}
      >
        {kids.length > 0 ? (
          <button
            type="button"
            aria-label={open ? "Collapse" : "Expand"}
            onClick={(e) => {
              e.stopPropagation();
              setOpen(!open);
            }}
            className="mt-px shrink-0 rounded-sm focus-visible:outline-2 focus-visible:outline-accent"
          >
            <ChevronRight aria-hidden className={cx("size-3.5 transition-transform motion-reduce:transition-none", open && "rotate-90")} />
          </button>
        ) : (
          <span className="size-3.5 shrink-0" aria-hidden />
        )}
        <span className="whitespace-pre-wrap break-all">{node.l}</span>
      </div>
      {open && kids.length > 0 && (
        <ul role="group">
          {kids.map((k, i) => (
            <Node key={i} node={k} path={`${path}.${i}`} depth={depth + 1} initiallyOpen={false} selected={selected} onSelect={onSelect} />
          ))}
        </ul>
      )}
    </li>
  );
}
