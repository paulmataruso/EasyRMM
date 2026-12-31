import { useState } from "react";
import { MoreHorizontal } from "lucide-react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Button, Card, EmptyState, IconButton, InlineError, TableWrap, Toolbar } from "../../../../../components/ui";
import { RowMenu, type RowMenuItem } from "../../../../../nav/RowMenu";
import { SkeletonTable } from "../../skeletons";
import { OFFLINE_REASON } from "../core/parts";
import { enumText } from "../core/vmText";
import { refusalText } from "../refusals";
import { useDeviceChange } from "../../../../../api/changes";
import { RevertBanner } from "../../../../../components/RevertBanner";
import { ChangeExternalSwitchDialog, CreateExternalSwitchDialog, RemoveExternalSwitchDialog } from "./ExternalSwitchDialogs";
import { ChangeSwitchDialog, CreateSwitchDialog, RemoveSwitchDialog } from "./SwitchDialogs";
import { useSwitches, type HvSwitch } from "./switches";

const EXTERNAL_NOTE =
  "An external switch carries this computer's own network. It is changed behind a timer: the computer puts it back by itself unless you keep the change.";

type Open = { kind: "create" | "create_external" } | { kind: "change" | "remove" | "bind" | "change_external" | "remove_external"; sw: HvSwitch };

/**
 * The host's virtual switches: what is there, who uses it, and the switches made, changed and removed here. A private or internal switch
 * is changed at once. An external one (and a private or internal one turned into one) is a change on trial: the computer arms its way back
 * first, the banner at the top counts down, and a person keeps the change or lets it go back.
 */
export function SwitchesSection({ device }: { device: Device }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const manage = canAt("hyperv.manage", at);
  const destroy = canAt("hyperv.destroy", at);
  const read = useSwitches(device);
  const trial = useDeviceChange(device.id).open;
  const [menu, setMenu] = useState<{ sw: HvSwitch; anchor: HTMLElement } | null>(null);
  const [open, setOpen] = useState<Open | null>(null);
  const offline = read.data?.offline === true;
  const failure = read.data?.failure ?? null;
  const list = read.data?.data ?? null;
  if (read.isPending && !read.data) return <SkeletonTable title="Virtual switches" columns={5} rows={3} />;
  if (failure) return <InlineError error={new Error(refusalText(failure))} />;
  if (!list) return <InlineError error={read.error ?? new Error(read.data?.lost ?? "The switches have not been read yet.")} />;

  const items = (sw: HvSwitch): RowMenuItem[] => {
    // One change on trial at a time: while one waits to be kept, nothing else here changes a switch (the server refuses it too).
    const block = offline ? OFFLINE_REASON : trial ? "A switch change is waiting to be kept" : null;
    const label = (text: string) => (block ? `${text} (${block.toLowerCase().replace(/\.$/, "")})` : text);
    if (sw.type === "external") {
      return [
        ...(manage ? [{ key: "change", label: label("Change"), disabled: block !== null, onSelect: () => setOpen({ kind: "change_external", sw }) }] : []),
        ...(destroy ? [{ key: "remove", label: label("Remove"), tone: "danger" as const, disabled: block !== null, onSelect: () => setOpen({ kind: "remove_external", sw }) }] : []),
      ];
    }
    return [
      ...(manage ? [{ key: "change", label: label("Change"), disabled: block !== null, onSelect: () => setOpen({ kind: "change", sw }) }] : []),
      ...(manage ? [{ key: "bind", label: label("Bind to a network adapter"), disabled: block !== null, onSelect: () => setOpen({ kind: "bind", sw }) }] : []),
      ...(destroy ? [{ key: "remove", label: label("Remove"), tone: "danger" as const, disabled: block !== null, onSelect: () => setOpen({ kind: "remove", sw }) }] : []),
    ];
  };
  const hasExternal = list.switches.some((s) => s.type === "external");

  return (
    <div className="flex flex-col gap-4">
      <RevertBanner deviceId={device.id} />
      {list.clusterNode && (
        <Alert tone="info" title="Cluster node">
          A switch must have the same name on every node. Make a new switch on each node. EasyRMM does not rename or remove one there: do that with Hyper-V Manager on each node.
        </Alert>
      )}
      {manage && (
        <Toolbar>
          <div className="ml-auto flex gap-2">
            <Button
              disabled={offline || trial !== null}
              title={offline ? OFFLINE_REASON : trial ? "A switch change is waiting to be kept" : undefined}
              onClick={() => setOpen({ kind: "create_external" })}
            >
              Create external switch
            </Button>
            <Button variant="primary" disabled={offline} title={offline ? OFFLINE_REASON : undefined} onClick={() => setOpen({ kind: "create" })}>
              Create switch
            </Button>
          </div>
        </Toolbar>
      )}
      {list.switches.length === 0 ? (
        <TableWrap>
          <EmptyState title="No virtual switches on this host yet">
            {manage ? "Create a private switch for virtual machines that only talk to each other, or an internal one that this computer can reach too." : "Switches made on this host show here."}
          </EmptyState>
        </TableWrap>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Name</th>
                <th scope="col">Type</th>
                <th scope="col" className="hidden sm:table-cell">Virtual machines</th>
                <th scope="col" className="hidden md:table-cell">Network adapter</th>
                <th scope="col" className="hidden lg:table-cell">Notes</th>
                <th scope="col"><span className="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              {list.switches.map((sw) => {
                const menuItems = items(sw);
                return (
                  <tr
                    key={sw.id}
                    onContextMenu={(e) => {
                      if (menuItems.length === 0) return;
                      e.preventDefault();
                      setMenu({ sw, anchor: e.currentTarget });
                    }}
                  >
                    <td className="font-medium">{sw.name}</td>
                    <td><Badge tone={sw.type === "external" ? "accent" : "neutral"}>{enumText(sw.type)}</Badge></td>
                    <td className="hidden sm:table-cell tabular-nums">{sw.vmCount}</td>
                    <td className="hidden md:table-cell">
                      {sw.type === "external" ? (
                        <>
                          {sw.boundAdapter || "—"}
                          {sw.embeddedTeaming && <span className="text-muted"> (team)</span>}
                          {sw.allowManagementOS && <div className="text-xs text-muted">Shared with this computer</div>}
                        </>
                      ) : (
                        <span className="text-muted">None</span>
                      )}
                    </td>
                    <td className="hidden lg:table-cell text-muted">{sw.notes || "—"}</td>
                    <td className="text-right">
                      {menuItems.length > 0 && (
                        <IconButton label={`Actions for ${sw.name}`} onClick={(e) => setMenu({ sw, anchor: e.currentTarget })}>
                          <MoreHorizontal className="size-4" aria-hidden />
                        </IconButton>
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
          {hasExternal && <p className="border-t border-line px-4 py-2 text-xs text-muted">{EXTERNAL_NOTE}</p>}
        </TableWrap>
      )}
      {list.adapters.length > 0 && (
        <Card title="Physical network adapters" padded={false}>
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Adapter</th>
                  <th scope="col" className="hidden sm:table-cell">Description</th>
                  <th scope="col">Link</th>
                </tr>
              </thead>
              <tbody>
                {list.adapters.map((a) => (
                  <tr key={a.id}>
                    <td>{a.name}</td>
                    <td className="hidden sm:table-cell text-muted">{a.description}</td>
                    <td><Badge tone={a.linkState === "up" ? "ok" : "neutral"}>{enumText(a.linkState)}</Badge></td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        </Card>
      )}
      {menu && <RowMenu anchor={menu.anchor} label={menu.sw.name} items={items(menu.sw)} onClose={() => setMenu(null)} />}
      {open?.kind === "create" && <CreateSwitchDialog device={device} clusterNode={list.clusterNode} onClose={() => setOpen(null)} />}
      {open?.kind === "create_external" && <CreateExternalSwitchDialog device={device} adapters={list.adapters} switches={list.switches} onClose={() => setOpen(null)} />}
      {open?.kind === "change" && <ChangeSwitchDialog device={device} sw={open.sw} onClose={() => setOpen(null)} />}
      {(open?.kind === "bind" || open?.kind === "change_external") && (
        <ChangeExternalSwitchDialog device={device} sw={open.sw} adapters={list.adapters} switches={list.switches} onClose={() => setOpen(null)} />
      )}
      {open?.kind === "remove_external" && <RemoveExternalSwitchDialog device={device} sw={open.sw} onClose={() => setOpen(null)} />}
      {open?.kind === "remove" && <RemoveSwitchDialog device={device} sw={open.sw} onClose={() => setOpen(null)} />}
    </div>
  );
}
