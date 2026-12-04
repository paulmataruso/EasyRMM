import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import { useAuth } from "../../auth/AuthContext";
import { useToast } from "../../components/Toast";
import { Card, InlineError, SelectField } from "../../components/ui";

/** The engines a Quick Assist session can use (ADR-0095), in words a technician reads. */
export const ENGINES = [
  { value: "meshagent", label: "MeshAgent (the proven default)" },
  { value: "direct", label: "Direct (starts faster, newer)" },
] as const;

export const ENGINE_NOTE =
  "Direct runs inside the program the user already started, so there is nothing more to download. Neither engine can see or control Windows security prompts or the lock screen. If Direct cannot start on a computer, MeshAgent is used and the session says so.";

/** The engine for one link: empty means the organization's (or the platform's) default. */
export function LinkEngineSelect({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  return (
    <SelectField label="Remote engine" value={value} onChange={(e) => onChange(e.target.value)}>
      <option value="">Use the default</option>
      {ENGINES.map((e) => (
        <option key={e.value} value={e.value}>
          {e.label}
        </option>
      ))}
    </SelectField>
  );
}

/** The organization's default engine: set by who owns its Quick Assist settings, shown to who may view them. */
export function OrgEngineCard({ org }: { org: string }) {
  const { can } = useAuth();
  const toast = useToast();
  const q = useApi<{ engine: string }>(`/organizations/${org}/quickassist/engine`);
  const save = useApiMutation((engine: string) => api.put(`/organizations/${org}/quickassist/engine`, { engine }), {
    invalidate: [`/organizations/${org}/quickassist/engine`],
    onSuccess: () => toast.success("Saved."),
  });
  return (
    <Card title="Remote engine for this organization">
      <div className="max-w-md space-y-2">
        <SelectField label="Default engine" value={q.data?.engine ?? ""} disabled={!can("quickassist.engine.select") || q.isPending || save.isPending} onChange={(e) => save.mutate(e.target.value)}>
          <option value="">Use the platform default</option>
          {ENGINES.map((e) => (
            <option key={e.value} value={e.value}>
              {e.label}
            </option>
          ))}
        </SelectField>
        {!can("quickassist.engine.select") && <p className="text-xs text-muted">Only an organization administrator changes this.</p>}
        {save.error && <InlineError error={save.error} />}
        <p className="text-xs text-muted">A link can choose its own engine when it is made. {ENGINE_NOTE}</p>
      </div>
    </Card>
  );
}

/** The platform's default engine for each system (Settings > General). Direct is built for Windows only. */
export function PlatformEnginesCard({ defaults }: { defaults: { windows: string; linux: string } | undefined }) {
  const toast = useToast();
  const save = useApiMutation((patch: { windows?: string; linux?: string }) => api.put("/quickassist/settings", { engineDefaults: patch }), {
    invalidate: ["/quickassist"],
    onSuccess: () => toast.success("Saved."),
  });
  return (
    <Card title="Quick Assist remote engine">
      <div className="max-w-md space-y-3">
        <SelectField label="Windows computers" value={defaults?.windows ?? "meshagent"} disabled={save.isPending} onChange={(e) => save.mutate({ windows: e.target.value })}>
          {ENGINES.map((e) => (
            <option key={e.value} value={e.value}>
              {e.label}
            </option>
          ))}
        </SelectField>
        <SelectField label="Linux computers" value={defaults?.linux ?? "meshagent"} disabled={save.isPending} onChange={(e) => save.mutate({ linux: e.target.value })}>
          <option value="meshagent">{ENGINES[0].label}</option>
          <option value="direct" disabled>
            Direct (not built for Linux yet)
          </option>
        </SelectField>
        {save.error && <InlineError error={save.error} />}
        <p className="text-xs text-muted">Used when neither the link nor the organization chooses. {ENGINE_NOTE}</p>
      </div>
    </Card>
  );
}
