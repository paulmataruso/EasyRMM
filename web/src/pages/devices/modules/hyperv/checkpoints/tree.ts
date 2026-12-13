/** One checkpoint as `checkpoint_list` answers it. `type` is the SnapshotType enum in snake case; it is never the localized text. */
export interface CheckpointRow {
  id: string;
  name: string;
  parentId: string;
  type: string;
  created: string;
}

/** What `checkpoint_list` answers. `now` is the checkpoint the VM is based on ("Now" is drawn under it); empty when the VM has none. */
export interface CheckpointList {
  vmId: string;
  checkpointType: string;
  now: string;
  total: number;
  truncated: boolean;
  items: CheckpointRow[];
}

export interface TreeNode {
  checkpoint: CheckpointRow;
  depth: number;
  hasChildren: boolean;
  /** Under this node the tree draws "Now". */
  isNow: boolean;
}

/**
 * The flat list as a tree, in the order it is drawn: a node, then its children (oldest first), each level indented one step deeper.
 * A node whose parent is not in the list (the list is cut at 500, or Hyper-V lost the parent) is a root; a loop in the parent links
 * cannot hang the page: each node is drawn once. When no node is "Now" (the VM has none, or the list does not hold it), `nowAtRoot` is true.
 */
export function buildTree(list: CheckpointRow[], now: string): { nodes: TreeNode[]; nowAtRoot: boolean } {
  const byId = new Map(list.map((c) => [c.id, c]));
  const children = new Map<string, CheckpointRow[]>();
  const roots: CheckpointRow[] = [];
  for (const c of list) {
    if (c.parentId && c.parentId !== c.id && byId.has(c.parentId)) {
      const kids = children.get(c.parentId) ?? [];
      kids.push(c);
      children.set(c.parentId, kids);
    } else {
      roots.push(c);
    }
  }
  const nodes: TreeNode[] = [];
  const seen = new Set<string>();
  const visit = (c: CheckpointRow, depth: number) => {
    if (seen.has(c.id)) return;
    seen.add(c.id);
    const kids = children.get(c.id) ?? [];
    nodes.push({ checkpoint: c, depth, hasChildren: kids.length > 0, isNow: c.id === now });
    for (const k of kids) visit(k, depth + 1);
  };
  for (const r of roots) visit(r, 0);
  // Nodes in a loop have no root: they are drawn as roots, once each.
  for (const c of list) visit(c, 0);
  return { nodes, nowAtRoot: !nodes.some((n) => n.isNow) };
}
