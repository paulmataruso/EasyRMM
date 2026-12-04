import { api } from "../../../api/client";
import { useApi, useApiMutation } from "../../../api/hooks";
import { useToast } from "../../../components/Toast";
import { Alert, Card, ErrorState, InlineError, Spinner } from "../../../components/ui";
import type { LevelTabProps } from "../levelTabs";

interface RdpOrgSettings {
  sharedEnabled: boolean;
}

/**
 * The "Remote access" tab of an organization (ADR-0079, slice 4): the one switch that lets a device carry a saved RDP
 * credential that every technician here can sign in with, without seeing it. It is off until an organization
 * administrator turns it on, and turning it on or off asks for a second factor.
 */
export function RemoteAccessTab({ level, id }: LevelTabProps) {
  if (level !== "organization") return null;
  return (
    <div className="flex flex-col gap-4">
      <SharedCredentialsCard id={id} />
    </div>
  );
}

function SharedCredentialsCard({ id }: { id: string }) {
  const toast = useToast();
  const path = `/organizations/${id}/rdp-credentials-settings`;
  const q = useApi<RdpOrgSettings>(path);
  const set = useApiMutation((sharedEnabled: boolean) => api.put<RdpOrgSettings>(path, { sharedEnabled }), {
    invalidate: [path, "/audit"],
    onSuccess: (r) => toast.success(r.sharedEnabled ? "Shared credentials are on." : "Shared credentials are off."),
  });
  return (
    <Card title="Saved RDP credentials">
      <div className="flex max-w-2xl flex-col gap-3.5">
        <p className="text-sm text-muted">
          A technician can save a Remote Desktop credential for themselves on a computer. They sign in with it by choosing it
          and never see the password.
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
                checked={q.data.sharedEnabled}
                disabled={set.isPending}
                onChange={(e) => set.mutate(e.target.checked)}
              />
              <span>
                <span className="font-medium text-fg">Allow one shared credential per computer</span>
                <span className="block text-xs text-muted">
                  Off by default. When on, a site administrator can save one credential on a computer that every technician
                  here can sign in with, without seeing it. One stolen session could then open many computers, so each use is
                  recorded. Turning it on or off asks for your second factor. Turning it off keeps the saved credentials and
                  stops their use at once.
                </span>
              </span>
            </label>
            {!q.data.sharedEnabled && <Alert tone="info">Credentials are personal: each person saves and uses their own.</Alert>}
          </>
        )}
        <InlineError error={set.error} />
      </div>
    </Card>
  );
}
