import { useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { ChevronDown, ChevronRight, Lock } from "lucide-react";
import { Alert, Badge, Button, Card, InlineError, KeyValueList } from "../../../../../components/ui";
import { failureText, useWinmodRead } from "../../winmod";
import type { OuTree } from "../types";
import { CreateOuDialog, DeleteOuDialog, EditOuDialog, MoveOuDialog, RenameOuDialog } from "./OuDialogs";
import type { OuDetail } from "./types";

/** One level of the tree: the organizational units in `parent` (the domain itself when empty). */
function Level({ deviceId, parent, selected, onSelect }: { deviceId: string; parent: string; selected: string; onSelect: (dn: string) => void }) {
  const q = useWinmodRead<OuTree>(deviceId, "active_directory.ou_tree", parent ? { parent } : {});
  const [open, setOpen] = useState<string[]>([]);
  const items = q.data?.data?.items.filter((i) => i.kind === "ou");
  const problem = q.data?.failure ? failureText(q.data.failure) : (q.data && !q.data.data ? q.data.lost : null);
  return (
    <>
      <InlineError error={q.error} />
      {problem && <p className="text-xs text-danger">{problem}</p>}
      {!items && !problem && !q.error && <p className="text-xs text-muted">Reading…</p>}
      {items && items.length === 0 && <p className="text-xs text-muted">No organizational units here.</p>}
      {items && items.length > 0 && (
        <ul className={parent ? "ml-5 flex flex-col gap-0.5" : "flex flex-col gap-0.5"}>
          {items.map((i) => {
            const expanded = open.includes(i.dn);
            return (
              <li key={i.dn}>
                <div className="flex items-center gap-1">
                  <button
                    type="button"
                    className="rounded p-0.5 text-muted hover:text-ink"
                    aria-expanded={expanded}
                    aria-label={`${expanded ? "Close" : "Open"} ${i.name}`}
                    onClick={() => setOpen((o) => (expanded ? o.filter((d) => d !== i.dn) : [...o, i.dn]))}
                  >
                    {expanded ? <ChevronDown className="size-4" aria-hidden /> : <ChevronRight className="size-4" aria-hidden />}
                  </button>
                  <Button size="sm" variant={selected === i.dn ? "primary" : "ghost"} aria-current={selected === i.dn} onClick={() => onSelect(i.dn)}>
                    {i.name}
                  </Button>
                  {i.protectedFromDelete && <Lock className="size-3 text-muted" aria-label="Protected from accidental deletion" />}
                </div>
                {expanded && <Level deviceId={deviceId} parent={i.dn} selected={selected} onSelect={onSelect} />}
              </li>
            );
          })}
        </ul>
      )}
    </>
  );
}

const counted = (n: number, one: string, many: string) => `${n} ${n === 1 ? one : many}`;

type Action = "create" | "rename" | "edit" | "move" | "delete";

/** The Directory tab's "Organizational units": the tree, the selected unit, and what may be changed about it (ADR-0128). */
export function OrgUnitsSection({ deviceId, canManage, recycleBin }: { deviceId: string; canManage: boolean; recycleBin: boolean }) {
  const client = useQueryClient();
  const [selected, setSelected] = useState("");
  const [action, setAction] = useState<Action | null>(null);
  // The tree is opened afresh after a change: names and places may differ.
  const [generation, setGeneration] = useState(0);
  const root = useWinmodRead<OuTree>(deviceId, "active_directory.ou_tree", {});
  const detail = useWinmodRead<OuDetail>(deviceId, "active_directory.ou_get", { dn: selected }, selected !== "");
  const unit = selected ? (detail.data?.data ?? null) : null;
  const problem = detail.data?.failure ? failureText(detail.data.failure) : (detail.data && !detail.data.data ? detail.data.lost : null);

  const close = (changed: boolean, dn?: string) => {
    const was = action;
    setAction(null);
    if (!changed) return;
    if (was === "delete") setSelected("");
    else if (dn) setSelected(dn);
    setGeneration((g) => g + 1);
    client.removeQueries({ queryKey: ["winmod", deviceId], predicate: (q) => String(q.queryKey[2]).startsWith("active_directory.ou_") });
  };
  const domain = root.data?.data?.parent ?? "";

  return (
    <Card title="Organizational units">
      {canManage && (
        <div className="mb-3">
          <Button size="sm" onClick={() => setAction("create")} disabled={!domain || (unit !== null && !unit.writable)}>
            New organizational unit
          </Button>
        </div>
      )}
      <div className="grid grid-cols-1 items-start gap-4 lg:grid-cols-2">
        <div className="max-h-96 overflow-auto">
          <Level key={generation} deviceId={deviceId} parent="" selected={selected} onSelect={setSelected} />
        </div>
        <div className="flex flex-col gap-3">
          {!selected && <p className="text-sm text-muted">Choose an organizational unit to see what is in it.</p>}
          <InlineError error={selected ? detail.error : null} />
          {selected && problem && <Alert tone="warn">{problem}</Alert>}
          {selected && !unit && !problem && !detail.error && <p className="text-sm text-muted">Reading…</p>}
          {unit && (
            <>
              <h3 className="flex flex-wrap items-center gap-2 text-sm font-semibold">
                {unit.name}
                {!unit.writable && (
                  <Badge tone="info" icon={<Lock className="size-3" aria-hidden />} title={`Protected: ${unit.reason}. EasyRMM never changes it.`}>
                    Protected
                  </Badge>
                )}
              </h3>
              <KeyValueList
                items={[
                  ["Path", <span key="dn" className="font-mono text-xs break-all">{unit.dn}</span>],
                  ["Description", unit.description || "None"],
                  ["Protect from accidental deletion", unit.protectedFromDelete ? "On" : "Off"],
                  [
                    "Directly inside",
                    [
                      counted(unit.children.users, "user", "users"),
                      counted(unit.children.computers, "computer", "computers"),
                      counted(unit.children.groups, "group", "groups"),
                      counted(unit.children.units, "organizational unit", "organizational units"),
                      counted(unit.children.other, "other object", "other objects"),
                    ].join(", "),
                  ],
                  ["Inside at any depth", unit.inside >= 10000 ? "10,000 or more objects" : counted(unit.inside, "object", "objects")],
                  [
                    "Linked group policies",
                    unit.gpos.length === 0 ? (
                      "None"
                    ) : (
                      <ul key="gpos">
                        {unit.gpos.map((g) => (
                          <li key={g.id || g.name}>
                            {g.name || g.id}
                            {!g.enabled && <span className="text-muted"> (link off)</span>}
                            {g.enforced && <span className="text-muted"> (enforced)</span>}
                          </li>
                        ))}
                      </ul>
                    ),
                  ],
                  ...(unit.blocksInheritance ? ([["Inheritance", "Policies from above are blocked"]] as [string, string][]) : []),
                ]}
              />
              {canManage && unit.writable && (
                <div className="flex flex-wrap gap-2">
                  <Button size="sm" onClick={() => setAction("rename")}>
                    Rename
                  </Button>
                  <Button size="sm" onClick={() => setAction("edit")}>
                    Edit
                  </Button>
                  <Button size="sm" onClick={() => setAction("move")}>
                    Move
                  </Button>
                  <Button size="sm" variant="danger-ghost" onClick={() => setAction("delete")}>
                    Delete
                  </Button>
                </div>
              )}
            </>
          )}
        </div>
      </div>
      {action === "create" && <CreateOuDialog deviceId={deviceId} parent={unit ? unit.dn : domain} onClose={close} />}
      {unit && action === "rename" && <RenameOuDialog deviceId={deviceId} unit={unit} onClose={close} />}
      {unit && action === "edit" && <EditOuDialog deviceId={deviceId} unit={unit} onClose={close} />}
      {unit && action === "move" && <MoveOuDialog deviceId={deviceId} unit={unit} onClose={close} />}
      {unit && action === "delete" && <DeleteOuDialog deviceId={deviceId} unit={unit} recycleBin={recycleBin} onClose={close} />}
    </Card>
  );
}
