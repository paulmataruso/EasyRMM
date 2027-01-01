import { useState } from "react";
import { Link, useNavigate, useParams } from "react-router";
import { Pencil, Trash2 } from "lucide-react";
import { useApi, useList } from "../../api/hooks";
import { useAuth } from "../../auth/AuthContext";
import { BackupCell, ComplianceCell, DefenderCell } from "../devices/SecurityColumns";
import type { Device, DeviceGroupDetail } from "../../api/types";
import { AlertBubble, useAlertCountsByDevice } from "../../components/AlertBubble";
import {
  Badge,
  Button,
  Card,
  EmptyState,
  ErrorState,
  KeyValueList,
  PageHeader,
  Spinner,
  TableWrap,
} from "../../components/ui";
import { formatDateTime } from "../../lib/format";
import { DeleteGroupDialog, DeviceGroupDialog } from "./GroupDialogs";
import { LevelTabs } from "./levelTabs";

/**
 * A device group's page (ADR-0072): its devices on Overview, and the tabs the registry gives the group level (ADR-0143),
 * drawn as the organization and site pages draw theirs.
 */
export function GroupDetailPage() {
  const { id = "" } = useParams();
  const navigate = useNavigate();
  const { canAt } = useAuth();
  const group = useApi<DeviceGroupDetail>(`/device-groups/${id}`);
  const [editing, setEditing] = useState(false);
  const [deleting, setDeleting] = useState(false);

  if (group.isPending) return <Spinner />;
  if (group.isError) return <ErrorState error={group.error} onRetry={() => void group.refetch()} />;
  const g = group.data;

  return (
    <>
      <PageHeader
        breadcrumb={
          <>
            <Link to="/organizations" className="hover:text-fg">
              Organizations
            </Link>
            <span className="mx-1.5" aria-hidden>
              /
            </span>
            <Link to={`/organizations/${g.organizationId}`} className="hover:text-fg">
              {g.organizationName}
            </Link>
            <span className="mx-1.5" aria-hidden>
              /
            </span>
            <Link to={`/sites/${g.siteId}`} className="hover:text-fg">
              {g.siteName}
            </Link>
          </>
        }
        title={g.name}
        subtitle={g.description || undefined}
        actions={
          g.canManage && (
            <>
              <Button icon={<Pencil className="size-4" aria-hidden />} onClick={() => setEditing(true)}>
                Rename
              </Button>
              <Button variant="danger-ghost" icon={<Trash2 className="size-4" aria-hidden />} onClick={() => setDeleting(true)}>
                Delete
              </Button>
            </>
          )
        }
      />

      <LevelTabs
        level="group"
        id={g.id}
        name={g.name}
        organizationId={g.organizationId}
        siteId={g.siteId}
        // A group's authority to change its devices is the group record's own flag, not a scoped permission; everything
        // else is checked at the group's organization and site.
        can={(p) => (p === "device.edit" ? g.canEditDevices : canAt(p, { organizationId: g.organizationId, siteId: g.siteId }))}
        overview={<Overview group={g} />}
      />

      <DeviceGroupDialog open={editing} siteId={g.siteId} group={g} onClose={() => setEditing(false)} />
      <DeleteGroupDialog
        group={deleting ? g : null}
        siteName={g.siteName}
        onClose={() => {
          if (deleting) {
            setDeleting(false);
            navigate(`/sites/${g.siteId}`, { replace: true });
          }
        }}
      />
    </>
  );
}

function Overview({ group: g }: { group: DeviceGroupDetail }) {
  const devices = useList<Device>("/devices", { groupId: g.id });
  const alertCounts = useAlertCountsByDevice();
  // The same columns as the Devices list, shown when a device in the group has one.
  const showCompliance = devices.items.some((d) => d.compliance !== null);
  const showDefender = devices.items.some((d) => d.defender !== null);
  const showBackup = devices.items.some((d) => d.backup !== null);
  return (
    <div className="grid grid-cols-1 items-start gap-5 xl:grid-cols-3">
      <div className="xl:col-span-2">
        <Card
          title="Devices"
          padded={false}
          actions={
            <Link
              to={`/devices?organizationId=${g.organizationId}&siteId=${g.siteId}&groupId=${g.id}`}
              className="text-sm text-accent hover:underline"
            >
              Open in Devices
            </Link>
          }
        >
          {devices.isPending ? (
            <Spinner />
          ) : devices.isError ? (
            <ErrorState error={devices.error} onRetry={() => void devices.refetch()} compact />
          ) : devices.items.length === 0 ? (
            <EmptyState title="No devices in this group">Move a device here from its page or the navigation tree.</EmptyState>
          ) : (
            <TableWrap className="rounded-none border-0">
              <table className="table-base">
                <thead>
                  <tr>
                    <th>Device</th>
                    <th>Status</th>
                    <th>System</th>
                    {showCompliance && <th>Compliance</th>}
                    {showDefender && <th>Defender</th>}
                    {showBackup && <th>Backup</th>}
                  </tr>
                </thead>
                <tbody>
                  {devices.items.map((d) => (
                    <tr key={d.id}>
                      <td className="font-medium">
                        <Link to={`/devices/${d.id}`} className="hover:text-accent hover:underline">
                          {d.name}
                        </Link>
                        <AlertBubble count={alertCounts.get(d.id)} />
                      </td>
                      <td>
                        <Badge tone={d.online ? "ok" : "neutral"}>{d.online ? "Online" : "Offline"}</Badge>
                      </td>
                      <td className="max-w-md truncate text-muted">{d.osDescription || d.platform}</td>
                      {showCompliance && (
                        <td className="whitespace-nowrap">
                          <ComplianceCell device={d} />
                        </td>
                      )}
                      {showDefender && (
                        <td className="whitespace-nowrap">
                          <DefenderCell device={d} />
                        </td>
                      )}
                      {showBackup && (
                        <td className="whitespace-nowrap">
                          <BackupCell device={d} />
                        </td>
                      )}
                    </tr>
                  ))}
                </tbody>
              </table>
            </TableWrap>
          )}
        </Card>
      </div>
      <Card title="Details">
        <KeyValueList
          narrow
          items={[
            [
              "Organization",
              <Link to={`/organizations/${g.organizationId}`} className="text-accent hover:underline">
                {g.organizationName}
              </Link>,
            ],
            [
              "Site",
              <Link to={`/sites/${g.siteId}`} className="text-accent hover:underline">
                {g.siteName}
              </Link>,
            ],
            ["Devices", String(g.deviceCount)],
            ["Created", formatDateTime(g.createdAt)],
            ["Updated", formatDateTime(g.updatedAt)],
            ["Your access", g.canManage ? "Manage" : "View only"],
          ]}
        />
      </Card>
    </div>
  );
}
