import { useState } from "react";
import { useNavigate } from "react-router";
import { Boxes, MoreHorizontal } from "lucide-react";
import { useApi } from "../../../api/hooks";
import type { Site } from "../../../api/types";
import { useAuth } from "../../../auth/AuthContext";
import { Alert, Badge, EmptyState, ErrorState, IconButton, Spinner, TableWrap } from "../../../components/ui";
import { formatRelative } from "../../../lib/format";
import { RowMenu, type RowMenuItem } from "../../../nav/RowMenu";
import { enumText, stateTone } from "../../devices/modules/hyperv/core/vmText";
import { GuestLinkDialog, LinkBadge } from "../../devices/modules/hyperv/links/GuestLinkDialog";
import { vmPath } from "../../devices/modules/hyperv/links/GuestOverview";
import { useFleet, type GuestLink } from "../../devices/modules/hyperv/links/links";
import type { LevelTabProps } from "../levelTabs";

/**
 * The "Virtual machines" tab of an organization or a site (ADR-0099 section 7): every virtual machine the Hyper-V hosts report,
 * with the EasyRMM computer each one is. A VM whose computer the viewer may not see shows no link. One menu for a row, opened
 * with a right-click or its button, as on the host's own list.
 */
export function VirtualMachinesTab({ level, id }: LevelTabProps) {
  const site = useApi<Site>(level === "site" ? `/sites/${id}` : null);
  if (level === "organization") return <Fleet orgId={id} />;
  return site.data ? <Fleet orgId={site.data.organizationId} siteId={id} /> : <Spinner />;
}

interface Open {
  link: GuestLink;
  anchor: HTMLElement;
}

function Fleet({ orgId, siteId }: { orgId: string; siteId?: string }) {
  const q = useFleet(orgId, siteId);
  const navigate = useNavigate();
  const { canAt } = useAuth();
  const [menu, setMenu] = useState<Open | null>(null);
  const [dialog, setDialog] = useState<GuestLink | null>(null);
  if (q.isPending) return <Spinner />;
  if (q.isError) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;
  const items = q.data.items;
  if (items.length === 0) {
    return (
      <TableWrap>
        <EmptyState icon={<Boxes className="size-5" aria-hidden />} title="No virtual machines yet">
          Virtual machines of the Hyper-V hosts show here once a host has reported them.
        </EmptyState>
      </TableWrap>
    );
  }
  const menuItems = (l: GuestLink): RowMenuItem[] => [
    { key: "vm", label: "Open on its host", onSelect: () => void navigate(vmPath(l)) },
    ...(l.guest ? [{ key: "device", label: `Open ${l.guest.name}`, onSelect: () => void navigate(`/devices/${l.guest?.id ?? ""}`) }] : []),
    ...(canAt("hyperv.manage", { organizationId: l.organizationId, siteId: l.siteId }) ? [{ key: "guest_link", label: "EasyRMM device…", onSelect: () => setDialog(l) }] : []),
  ];
  return (
    <div className="flex flex-col gap-3">
      {q.data.truncated && <Alert tone="info">Only the first virtual machines are shown. Open a site to see its own.</Alert>}
      <TableWrap>
        <table className="table-base">
          <thead>
            <tr>
              <th scope="col">Virtual machine</th>
              <th scope="col">State</th>
              <th scope="col">Host</th>
              <th scope="col">EasyRMM device</th>
              <th scope="col" className="hidden md:table-cell">Seen</th>
              <th scope="col"><span className="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody>
            {items.map((l) => (
              <tr
                key={l.hostId + l.vmId}
                onContextMenu={(e) => {
                  e.preventDefault();
                  setMenu({ link: l, anchor: e.currentTarget });
                }}
              >
                <td className="font-medium">{l.vmName || l.vmId}</td>
                <td><Badge tone={stateTone(l.state)}>{enumText(l.state)}</Badge></td>
                <td>{l.hostName}</td>
                <td><LinkBadge link={l} /></td>
                <td className="hidden md:table-cell text-muted">{formatRelative(l.seenAt)}</td>
                <td className="text-right">
                  <IconButton label={`Actions for ${l.vmName}`} onClick={(e) => setMenu({ link: l, anchor: e.currentTarget })}>
                    <MoreHorizontal className="size-4" aria-hidden />
                  </IconButton>
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </TableWrap>
      {menu && <RowMenu anchor={menu.anchor} label={menu.link.vmName} items={menuItems(menu.link)} onClose={() => setMenu(null)} />}
      {dialog && <GuestLinkDialog target={{ hostId: dialog.hostId, hostName: dialog.hostName, vmId: dialog.vmId, vmName: dialog.vmName }} onClose={() => setDialog(null)} />}
    </div>
  );
}
