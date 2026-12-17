import { useState, type FormEvent } from "react";
import { api, fieldError } from "../../../api/client";
import { useApi, useApiMutation } from "../../../api/hooks";
import { useToast } from "../../../components/Toast";
import { Alert, Button, Card, ErrorState, InlineError, Spinner, TextField } from "../../../components/ui";
import { formatDateTime } from "../../../lib/format";

interface ProtectionSettings {
  enabled: boolean;
  passwordSet: boolean;
  passwordUpdatedAt: string | null;
}

/**
 * The Windows agent's tamper protection of an organization (ADR-0116): the switch, and the one uninstall password. Setting
 * or showing the password asks for a second factor (the API client opens the step-up dialog); the server audits both.
 */
export function TamperProtectionCard({ organizationId }: { organizationId: string }) {
  const toast = useToast();
  const path = `/organizations/${organizationId}/agent-protection`;
  const q = useApi<ProtectionSettings>(path);
  const [editing, setEditing] = useState(false);
  const [password, setPassword] = useState("");
  const [shown, setShown] = useState<string | null>(null);

  const toggle = useApiMutation((enabled: boolean) => api.put<ProtectionSettings>(path, { enabled }), {
    invalidate: [path, "/audit"],
    onSuccess: (r) => toast.success(r.enabled ? "Tamper protection is on." : "Tamper protection is off."),
  });
  const save = useApiMutation((value: string) => api.put<ProtectionSettings>(`${path}/password`, { password: value }), {
    invalidate: [path, "/audit"],
    onSuccess: () => {
      toast.success("Uninstall password saved.");
      setEditing(false);
      setPassword("");
      setShown(null);
    },
  });
  const reveal = useApiMutation(() => api.post<{ password: string }>(`${path}/password/reveal`), {
    invalidate: ["/audit"],
    onSuccess: (r) => setShown(r.password),
  });

  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate(password);
  };

  return (
    <Card title="Tamper protection (Windows)">
      <div className="flex max-w-2xl flex-col gap-3.5">
        <p className="text-sm text-muted">
          On company-owned Windows computers a standard user cannot stop, disable or remove the agent, and it does not appear in Programs and
          Features. An administrator needs the uninstall password to remove it, and any attempt raises an alert here at once.
        </p>
        {q.isPending ? (
          <Spinner />
        ) : q.isError ? (
          <ErrorState error={q.error} onRetry={() => void q.refetch()} compact />
        ) : (
          <>
            <label className="flex items-start gap-2.5 text-sm">
              <input
                type="checkbox"
                className="mt-0.5 size-4 accent-accent"
                checked={q.data.enabled}
                disabled={toggle.isPending || (!q.data.passwordSet && !q.data.enabled)}
                onChange={(e) => toggle.mutate(e.target.checked)}
              />
              <span>
                <span className="font-medium text-fg">Protect the agent on Windows computers</span>
                <span className="block text-xs text-muted">
                  {q.data.passwordSet ? "Computers pick it up at their next check-in." : "Set the uninstall password first."}
                </span>
              </span>
            </label>
            <div className="flex flex-col gap-2 text-sm">
              <span className="font-medium text-fg">Uninstall password</span>
              <span className="text-muted">
                {q.data.passwordSet ? `Set ${formatDateTime(q.data.passwordUpdatedAt)}.` : "Not set."}
                {shown !== null && (
                  <>
                    {" "}
                    <code className="rounded bg-surface-2 px-1.5 py-0.5 font-mono text-fg">{shown}</code>
                  </>
                )}
              </span>
              {editing ? (
                <form onSubmit={submit} className="flex flex-col gap-2">
                  <TextField
                    label="New password"
                    type="password"
                    autoComplete="new-password"
                    value={password}
                    onChange={(e) => setPassword(e.target.value)}
                    hint="8 to 128 characters. Asks for your second factor."
                    error={fieldError(save.error, "password")}
                  />
                  <div className="flex gap-2">
                    <Button type="submit" variant="primary" size="sm" loading={save.isPending} disabled={password === ""}>
                      Save password
                    </Button>
                    <Button
                      size="sm"
                      onClick={() => {
                        setEditing(false);
                        setPassword("");
                      }}
                    >
                      Cancel
                    </Button>
                  </div>
                </form>
              ) : (
                <div className="flex gap-2">
                  <Button size="sm" onClick={() => setEditing(true)}>
                    {q.data.passwordSet ? "Change password" : "Set password"}
                  </Button>
                  {q.data.passwordSet &&
                    (shown === null ? (
                      <Button size="sm" loading={reveal.isPending} onClick={() => reveal.mutate()}>
                        Show password
                      </Button>
                    ) : (
                      <Button size="sm" onClick={() => setShown(null)}>
                        Hide password
                      </Button>
                    ))}
                </div>
              )}
            </div>
            <Alert tone="warn">One password protects every computer in this organization: if it leaks, it works on all of them.</Alert>
          </>
        )}
        <InlineError error={toggle.error ?? reveal.error} />
      </div>
    </Card>
  );
}
