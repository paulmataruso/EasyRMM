import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import { useToast } from "../../components/Toast";
import { Card, ErrorState, InlineError, Spinner } from "../../components/ui";

/** The session behaviour the console shows and writes (ADR-0145 C): today, who gives the six-digit code. */
export interface QuickAssistSessionOptions {
  codeFromTech: boolean;
}

/**
 * Settings: a small Quick Assist behaviour card (ADR-0145 C). One switch inverts the session code. Off (the default),
 * the caller reads the technician the code the support program shows them. On, the technician issues a code and reads
 * it to the caller, who types it in. The choice is a per-session snapshot taken when the session enrols, so changing it
 * never strands a running session. Whoever may change server-wide settings changes it; every change is audited.
 */
export function SessionOptionsCard() {
  const toast = useToast();
  const q = useApi<QuickAssistSessionOptions>("/quickassist/session-options");
  const save = useApiMutation((codeFromTech: boolean) => api.put<QuickAssistSessionOptions>("/quickassist/session-options", { codeFromTech }), {
    invalidate: ["/quickassist/session-options"],
    onSuccess: () => toast.success("Saved. New sessions use it."),
  });

  if (q.isPending) return <Spinner />;
  if (q.isError) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;

  return (
    <Card title="Quick Assist session options" ariaLabel="Quick Assist session options">
      <div className="max-w-xl space-y-3">
        <label className="flex items-start gap-2.5 text-sm">
          <input
            type="checkbox"
            className="mt-0.5 size-4 accent-accent"
            checked={q.data.codeFromTech}
            disabled={save.isPending}
            onChange={(e) => save.mutate(e.target.checked)}
          />
          <span>
            <span className="font-medium">The technician gives the code</span>
            <span className="block text-muted">
              Normally the user reads you the six-digit code their support program shows them. Turn this on to do the
              opposite: the user opens the program and waits, and you issue a code from the request and read it to them to
              type in. Either way no one is let in until a code is spoken on the phone. Each session remembers the setting
              from when it started.
            </span>
          </span>
        </label>
        {save.error && <InlineError error={save.error} />}
      </div>
    </Card>
  );
}
