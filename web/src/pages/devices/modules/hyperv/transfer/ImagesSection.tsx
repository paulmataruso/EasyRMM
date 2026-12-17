import { useState } from "react";
import { MoreHorizontal } from "lucide-react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Button, EmptyState, IconButton, InlineError, TableWrap, Toolbar } from "../../../../../components/ui";
import { formatDateTime, formatSize } from "../../../../../lib/format";
import { useUrlState } from "../../../../../lib/urlState";
import { RowMenu, type RowMenuItem } from "../../../../../nav/RowMenu";
import { FileBrowserDialog } from "../../FileBrowserDialog";
import { SkeletonTable } from "../../skeletons";
import { useWinmodRead } from "../../winmod";
import { OFFLINE_REASON } from "../core/parts";
import { refusalText } from "../refusals";
import { FetchImageDialog } from "./FetchImageDialog";
import { AttachImageDialog, DeleteImageDialog, EjectImageDialog } from "./ImageDialogs";
import { drivesOf, mountedText, shortHash, stepText, type IsoList, type IsoRow } from "./images";

type Active = { kind: "attach" | "delete"; image: IsoRow } | { kind: "eject"; image: IsoRow; vm: { vmId: string; vmName: string } };

/**
 * The Images section of the Hyper-V tab (ADR-0117, WP-I): the DVD images of a folder of the host, what is downloading into it, and who may put an image in a
 * machine, take it out, or delete it. The hash shown is the one EasyRMM checked when it downloaded the file; an image copied there by hand has none.
 */
export function ImagesSection({ device }: { device: Device }) {
  const { canAt } = useAuth();
  const url = useUrlState();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const can = (p: Parameters<typeof canAt>[0]) => canAt(p, at);
  const folder = url.get("isoFolder");
  const [menu, setMenu] = useState<{ image: IsoRow; anchor: HTMLElement } | null>(null);
  const [active, setActive] = useState<Active | null>(null);
  const [fetching, setFetching] = useState(false);
  const [browsing, setBrowsing] = useState(false);
  const read = useWinmodRead<IsoList>(device.id, "hyperv.iso_list", { path: folder ?? "" }, Boolean(folder));
  const offline = read.data?.offline === true;
  const failure = read.data?.failure ?? null;
  const list = read.data?.data ?? null;
  if (folder && read.isPending && !read.data) return <SkeletonTable title="Images" columns={5} rows={3} />;

  const items = (image: IsoRow): RowMenuItem[] => {
    const manage = can("hyperv.manage");
    const out: RowMenuItem[] = [];
    if (!manage) return out;
    out.push({ key: "attach", label: "Put in a machine...", disabled: offline, onSelect: () => setActive({ kind: "attach", image }) });
    for (const m of drivesOf(image)) out.push({ key: `eject-${m.vmId}`, label: `Take out of ${m.vmName}...`, disabled: offline, onSelect: () => setActive({ kind: "eject", image, vm: { vmId: m.vmId, vmName: m.vmName } }) });
    const used = image.mountedOn.length > 0;
    out.push({ key: "delete", label: used ? "Delete... (a machine has it)" : "Delete...", tone: "danger", disabled: offline || used, onSelect: () => setActive({ kind: "delete", image }) });
    return out;
  };

  return (
    <div className="flex flex-col gap-3">
      <Toolbar>
        <div className="flex min-w-0 flex-1 flex-col">
          <span className="text-xs text-muted">Folder of images</span>
          <code className="break-all text-sm">{list?.folder ?? folder ?? "Not chosen"}</code>
        </div>
        <div className="ml-auto flex flex-wrap items-center gap-2">
          <Button onClick={() => setBrowsing(true)}>Choose folder</Button>
          {can("hyperv.manage") && (
            <Button variant="primary" disabled={offline || !folder} title={offline ? OFFLINE_REASON : !folder ? "Choose a folder first." : undefined} onClick={() => setFetching(true)}>
              Download image
            </Button>
          )}
        </div>
      </Toolbar>
      {failure && <InlineError error={new Error(refusalText(failure))} />}
      {list?.truncated && <Alert tone="warn">This folder holds more than 200 images. The first 200 are shown; pick a folder with fewer.</Alert>}
      {list && list.fetching.length > 0 && (
        <TableWrap>
          <table className="table-base">
            <caption className="sr-only">Downloads in progress</caption>
            <thead>
              <tr>
                <th scope="col">Downloading</th>
                <th scope="col">Step</th>
                <th scope="col">Done</th>
              </tr>
            </thead>
            <tbody>
              {list.fetching.map((f) => (
                <tr key={f.opId}>
                  <td className="break-all font-medium">{f.path}</td>
                  <td>{f.state === "interrupted" ? <Badge tone="warn">Stopped: resume or roll back in Tasks</Badge> : stepText(f.step)}</td>
                  <td className="tabular-nums">{f.step === "download" ? `${f.percent}%` : ""}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {!folder ? (
        <TableWrap>
          <EmptyState title="Choose the folder that holds your DVD images">Pick a folder on the host, such as D:\ISO. Images you download go there, and images already in it are listed.</EmptyState>
        </TableWrap>
      ) : list && list.items.length === 0 && !failure ? (
        <TableWrap>
          <EmptyState title="No DVD images in this folder">{can("hyperv.manage") ? "Download one, or choose another folder." : "Choose another folder."}</EmptyState>
        </TableWrap>
      ) : list ? (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Name</th>
                <th scope="col" className="hidden sm:table-cell">Size</th>
                <th scope="col" className="hidden md:table-cell">SHA-256</th>
                <th scope="col">In a drive of</th>
                <th scope="col"><span className="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              {list.items.map((i) => {
                const rowItems = items(i);
                return (
                  <tr
                    key={i.path}
                    onContextMenu={(e) => {
                      if (rowItems.length === 0) return;
                      e.preventDefault();
                      setMenu({ image: i, anchor: e.currentTarget });
                    }}
                  >
                    <td className="font-medium">
                      <div className="break-all">{i.name}</div>
                      <div className="text-xs font-normal text-muted">{i.modifiedAt ? formatDateTime(i.modifiedAt) : ""}</div>
                    </td>
                    <td className="hidden tabular-nums sm:table-cell">{formatSize(i.sizeBytes)}</td>
                    <td className="hidden md:table-cell">
                      {i.verified && i.sha256 ? (
                        <span title={i.sha256} className="font-mono text-xs">
                          {shortHash(i.sha256)} <Badge tone="ok">Checked</Badge>
                        </span>
                      ) : (
                        <span className="text-xs text-muted">Not checked here</span>
                      )}
                    </td>
                    <td>{i.mountedOn.length > 0 ? <span className="text-sm">{mountedText(i)}</span> : <Badge tone="neutral">Free</Badge>}</td>
                    <td className="text-right">
                      {rowItems.length > 0 && (
                        <IconButton label={`Actions for ${i.name}`} onClick={(e) => setMenu({ image: i, anchor: e.currentTarget })}>
                          <MoreHorizontal className="size-4" aria-hidden />
                        </IconButton>
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
          <div className="border-t border-line px-4 py-2 text-xs text-muted">
            {list.items.length} {list.items.length === 1 ? "image" : "images"}. A download is not listed until its SHA-256 matched; a partial one is never an image.
          </div>
        </TableWrap>
      ) : null}
      {menu && <RowMenu anchor={menu.anchor} label={menu.image.name} items={items(menu.image)} onClose={() => setMenu(null)} />}
      {active?.kind === "attach" && <AttachImageDialog device={device} image={active.image} onClose={() => setActive(null)} />}
      {active?.kind === "eject" && <EjectImageDialog device={device} image={active.image} vm={active.vm} onClose={() => setActive(null)} />}
      {active?.kind === "delete" && <DeleteImageDialog device={device} image={active.image} onClose={() => setActive(null)} />}
      {fetching && folder && <FetchImageDialog device={device} folder={folder} onClose={() => setFetching(false)} />}
      {browsing && (
        <FileBrowserDialog
          device={device}
          action="hyperv.host_browse"
          title="Choose the folder of DVD images"
          mode="folder"
          onPick={(p) => {
            url.set({ isoFolder: p });
            setBrowsing(false);
          }}
          onClose={() => setBrowsing(false)}
        />
      )}
    </div>
  );
}
