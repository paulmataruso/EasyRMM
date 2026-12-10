import { api } from "../../../api/client";
import { useApi, useApiMutation } from "../../../api/hooks";
import { useAuth } from "../../../auth/AuthContext";
import { useToast } from "../../../components/Toast";
import { Alert, Card, ErrorState, InlineError, Spinner } from "../../../components/ui";
import type { Organization, Site } from "../../../api/types";
import { LevelAccounts } from "../../devices/modules/hyperv/credentials/Credentials";
import type { LevelTabProps } from "../levelTabs";

interface RdpOrgSettings {
  sharedEnabled: boolean;
}

/**
 * The "Remote access" tab of an organization, a site or a group: the accounts kept at this level that sign in to VM consoles
 * and remote desktop, which every computer below it uses unless a lower level has its own. On the organization it also holds
 * the one switch (ADR-0079, slice 4) that lets a level carry a shared account every technician here can sign in with without
 * seeing it. The switch is off until an organization administrator turns it on, and turning it on or off asks for a second factor.
 */
export function RemoteAccessTab({ level, id }: LevelTabProps) {
  const { canAt } = useAuth();
  const org = useApi<Organization>(level === "organization" ? `/organizations/${id}` : null);
  const site = useApi<Site>(level === "site" ? `/sites/${id}` : null);
  const group = useApi<{ name: string }>(level === "group" ? `/device-groups/${id}` : null);
  const name = org.data?.name ?? site.data?.name ?? group.data?.name ?? "";
  return (
    <div className="flex flex-col gap-4">
      {level === "organization" && canAt("org.manage", { organizationId: id }) && <SharedCredentialsCard id={id} />}
      {name !== "" && <LevelAccounts level={level} id={id} name={name} />}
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
