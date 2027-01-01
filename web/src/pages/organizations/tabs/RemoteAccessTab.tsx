import { Link } from "react-router";
import { api } from "../../../api/client";
import { useApi, useApiMutation } from "../../../api/hooks";
import { useAuth } from "../../../auth/AuthContext";
import { useToast } from "../../../components/Toast";
import { Alert, Card, ErrorState, InlineError, Spinner } from "../../../components/ui";
import type { DeviceGroupDetail, Site } from "../../../api/types";
import type { WallpaperShown } from "../../../api/wallpaperTypes";
import { AccountCards } from "../../devices/modules/hyperv/credentials/Credentials";
import type { LevelTabProps } from "../levelTabs";

interface RdpOrgSettings {
  sharedEnabled: boolean;
}

/**
 * The "Remote access" tab of an organization, a site or a group. At the organization it holds the one switch
 * (ADR-0079, slice 4) that lets a level carry shared accounts every technician here can sign in with without seeing
 * them; it is off until an organization administrator turns it on, and turning it on or off asks for a second factor.
 * At the organization and site the saved accounts are on the Credentials tab, so this tab points there. A group keeps
 * no keystore credentials, so its own saved accounts live here (ADR-0143). The organization and site also say which
 * session wallpaper the organization's computers show; it is chosen in Settings (ADR-0142).
 */
export function RemoteAccessTab({ level, id }: LevelTabProps) {
  const { canAt } = useAuth();
  if (level === "group") return <GroupAccounts id={id} />;
  return (
    <div className="flex flex-col gap-4">
      {level === "organization" && canAt("org.manage", { organizationId: id }) && <SharedCredentialsCard id={id} />}
      {level === "organization" ? <WallpaperCard organizationId={id} /> : <SiteWallpaper id={id} />}
      <p className="text-sm text-muted">
        The saved accounts that sign in to remote desktop and Hyper-V consoles are on the{" "}
        <Link to="?tab=credentials" className="text-accent hover:underline">
          Credentials tab
        </Link>
        .
      </p>
    </div>
  );
}

/** A site's computers show their organization's wallpaper. */
function SiteWallpaper({ id }: { id: string }) {
  const site = useApi<Site>(`/sites/${id}`);
  return site.data ? <WallpaperCard organizationId={site.data.organizationId} /> : null;
}

/** Which design the organization's computers show during a remote session, for who may be told (ADR-0142). */
function WallpaperCard({ organizationId }: { organizationId: string }) {
  const { canAt, canGlobal } = useAuth();
  const edits = canGlobal("settings.manage");
  const may = edits || canAt("org.manage", { organizationId });
  const q = useApi<WallpaperShown>(may ? `/wallpaper/organizations/${organizationId}` : null);
  if (!may) return null;
  return (
    <Card title="Session wallpaper">
      <div className="flex max-w-2xl flex-col gap-2 text-sm">
        {q.isPending ? (
          <Spinner />
        ) : q.isError ? (
          <ErrorState error={q.error} onRetry={() => void q.refetch()} compact />
        ) : (
          <p>
            {q.data.show ? (
              <>
                While a technician is connected, this organization&apos;s computers show the <span className="font-medium text-fg">{q.data.design}</span> design.
              </>
            ) : (
              "Off: this organization's computers keep their own wallpaper while a technician is connected."
            )}
          </p>
        )}
        <p className="text-muted">
          {edits ? (
            <Link to="/settings?tab=session-wallpaper" className="text-accent hover:underline">
              Change it in Settings, Session wallpaper
            </Link>
          ) : (
            "A platform administrator changes it, in Settings."
          )}
        </p>
      </div>
    </Card>
  );
}

/** A group keeps only its saved accounts, so they are shown here in place of the pointer the other levels carry. */
function GroupAccounts({ id }: { id: string }) {
  const group = useApi<DeviceGroupDetail>(`/device-groups/${id}`);
  if (group.isPending) return <Spinner />;
  if (group.isError) return <ErrorState error={group.error} onRetry={() => void group.refetch()} />;
  return <AccountCards level="group" id={id} name={group.data.name} />;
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
