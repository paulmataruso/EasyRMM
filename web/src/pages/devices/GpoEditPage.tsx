import { useEffect } from "react";
import { useParams } from "react-router";
import { useApi } from "../../api/hooks";
import type { Device } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { Alert, InlineError, Skeleton } from "../../components/ui";
import { GpoEditorLoader } from "./modules/roles/gpo/GpoEditor";
import { useGpoAccess } from "./modules/roles/gpo/useGpoAccess";

/**
 * The editor of one GPO in a window of its own (opened by the editor's Pop out): the whole window is the editor, with no console around it.
 * It asks for the same permissions as the Roles tab and changes go through the same actions.
 */
export function GpoEditPage() {
  const { id = "", gpoId = "" } = useParams();
  const device = useApi<Device>(`/devices/${id}`);
  const d = device.data;
  useEffect(() => {
    const previous = document.title;
    document.title = d ? `Group Policy · ${d.name} · EasyRMM` : "Group Policy · EasyRMM";
    return () => {
      document.title = previous;
    };
  }, [d]);
  return (
    <div className="flex h-full flex-col overflow-hidden bg-canvas">
      <header className="flex h-12 shrink-0 items-center gap-3 border-b border-line bg-surface px-4">
        <h1 className="truncate text-sm font-medium">{d?.name ?? "Device"}</h1>
        {d && <p className="hidden truncate text-xs text-muted sm:block">{d.organizationName} / {d.siteName}</p>}
      </header>
      <main className="min-h-0 flex-1 overflow-y-auto p-4">
        <InlineError error={device.error} />
        {!d ? !device.error && <Skeleton className="h-40 w-full" /> : <Editor device={d} gpoId={gpoId} />}
      </main>
    </div>
  );
}

function Editor({ device, gpoId }: { device: Device; gpoId: string }) {
  const { canAt } = useAuth();
  const { perms, other, writable } = useGpoAccess(device);
  if (!canAt("gpo.view", { organizationId: device.organizationId, siteId: device.siteId })) {
    return <Alert tone="warn">You may not read Group Policy on this computer.</Alert>;
  }
  return (
    <div className="flex flex-col gap-3">
      {other && <Alert tone="warn" title="This view only reads">The domain&apos;s changes go through {other.name}. Open Group Policy there to change anything.</Alert>}
      <GpoEditorLoader device={device} gpoId={gpoId} writable={writable} canEdit={perms.manage} popped />
    </div>
  );
}
