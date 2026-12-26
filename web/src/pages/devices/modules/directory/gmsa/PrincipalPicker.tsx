import { useState } from "react";
import { X } from "lucide-react";
import { Button, Input, Select } from "../../../../../components/ui";
import type { ComputerPage, GroupPage } from "../types";
import { useWinmod } from "../useWinmod";
import type { GmsaPrincipal } from "./types";

/** The computers and groups that may read a service account's password: found by name, added to a list, removed from it. */
export function PrincipalPicker({ deviceId, value, onChange }: { deviceId: string; value: GmsaPrincipal[]; onChange: (v: GmsaPrincipal[]) => void }) {
  const run = useWinmod(deviceId);
  const [kind, setKind] = useState<"computer" | "group">("computer");
  const [q, setQ] = useState("");
  const [found, setFound] = useState<GmsaPrincipal[] | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  const search = async () => {
    setBusy(true);
    setProblem(null);
    try {
      const r = await run<ComputerPage | GroupPage>(kind === "computer" ? "computer_list" : "group_list", { scope: "subtree", match: q.trim(), pageSize: 20 });
      if (r.ok && r.data) setFound(r.data.items.map((i) => ({ id: i.id, name: i.name, kind })));
      else setProblem(r.failure?.message ?? "The controller did not answer.");
    } catch {
      setProblem("The search could not be run.");
    } finally {
      setBusy(false);
    }
  };

  return (
    <fieldset className="flex flex-col gap-2 text-sm">
      <legend className="text-xs text-muted">Computers and groups that may use the account</legend>
      {value.length === 0 ? (
        <p className="text-xs text-muted">None chosen yet.</p>
      ) : (
        <ul className="flex flex-wrap gap-2">
          {value.map((p) => (
            <li key={p.id} className="flex items-center gap-1">
              <span>
                {p.name} <span className="text-xs text-muted">({p.kind})</span>
              </span>
              <Button size="sm" variant="danger-ghost" aria-label={`Remove ${p.name}`} onClick={() => onChange(value.filter((v) => v.id !== p.id))}>
                <X className="size-3" aria-hidden />
              </Button>
            </li>
          ))}
        </ul>
      )}
      <div className="flex flex-wrap gap-2">
        <Select aria-label="What to find" value={kind} onChange={(e) => { setKind(e.target.value as "computer" | "group"); setFound(null); }} className="w-auto">
          <option value="computer">Computers</option>
          <option value="group">Groups</option>
        </Select>
        <Input
          aria-label="Find a computer or group"
          placeholder="Name starts with…"
          value={q}
          onChange={(e) => setQ(e.target.value)}
          onKeyDown={(e) => { if (e.key === "Enter") { e.preventDefault(); void search(); } }}
          className="w-auto flex-1"
        />
        <Button size="sm" onClick={() => void search()} loading={busy}>
          Find
        </Button>
      </div>
      {problem && <p className="text-xs text-danger">{problem}</p>}
      {found && found.length === 0 && <p className="text-xs text-muted">Nothing found.</p>}
      {found && found.length > 0 && (
        <ul className="flex flex-col gap-1">
          {found.map((f) => (
            <li key={f.id} className="flex items-center gap-2">
              <Button size="sm" aria-label={`Add ${f.name}`} disabled={value.some((v) => v.id === f.id)} onClick={() => onChange([...value, f])}>
                Add
              </Button>
              {f.name}
            </li>
          ))}
        </ul>
      )}
    </fieldset>
  );
}
