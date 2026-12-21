import { useEffect, useState } from "react";
import { ArrowLeft } from "lucide-react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Button, EmptyState, InlineError, Segmented } from "../../../../../components/ui";
import { useUrlState } from "../../../../../lib/urlState";
import { SkeletonKeyValue } from "../../skeletons";
import { useWinmodRead } from "../../winmod";
import { useHostGuests } from "../links/links";
import { refusalText } from "../refusals";
import type { VmDetail } from "../types";
import { VM_VIEWS, actionBlock, vmActions, type VmAction } from "../vmRegistry";
import { prefetchConsoleInfo } from "../access/actions";
import { enumText, stateTone, vmNote } from "./vmText";

/** One VM: the header with the same actions as its row's menu, and a Segmented choice of views (`&vm=<id>&view=<id>`). */
export function VmDetailPage({ device, vmId }: { device: Device; vmId: string }) {
  const { canAt } = useAuth();
  const url = useUrlState();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const can = (p: Parameters<typeof canAt>[0]) => canAt(p, at);
  const guests = useHostGuests(device.id, can("hyperv.view"));
  const read = useWinmodRead<VmDetail>(device.id, "hyperv.vm_get", { vmId });
  const [active, setActive] = useState<VmAction | null>(null);
  const back = () => url.set({ vm: null, view: null });
  const vm = read.data?.data ?? null;
  const failure = read.data?.failure ?? null;
  const offline = read.data?.offline === true;
  const views = VM_VIEWS.filter((v) => can(v.permission));
  const view = views.find((v) => v.id === url.get("view")) ?? views[0];
  // Warm the host's console facts once this VM loads, so a VM Console or RDP open from the header is as fast as a reopen: the
  // operator reads the page while the slow host read runs, and the server coalesces it with the open's own read.
  useEffect(() => {
    if (vm && can("device.remote_desktop")) prefetchConsoleInfo(device, vm);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [device.id, vm?.id]);

  const backButton = (
    <Button variant="ghost" size="sm" icon={<ArrowLeft className="size-3.5" aria-hidden />} onClick={back}>
      Virtual machines
    </Button>
  );
  if (!vm) {
    if (failure) {
      return (
        <div className="flex flex-col gap-3">
          <div>{backButton}</div>
          {failure.code === "not_found" ? <EmptyState title="This virtual machine is not on the host any more">{refusalText(failure)}</EmptyState> : <Alert tone="danger">{refusalText(failure)}</Alert>}
        </div>
      );
    }
    return (
      <div className="flex flex-col gap-3">
        <div>{backButton}</div>
        <InlineError error={read.error} />
        {!read.error && <SkeletonKeyValue title="Virtual machine" rows={6} />}
      </div>
    );
  }
  const link = guests.data?.items.find((l) => l.vmId === vm.id);
  const note = vmNote(vm);
  const actions = vmActions(vm, can);
  const View = view?.component;
  return (
    <div className="flex flex-col gap-4">
      <div>{backButton}</div>
      <header className="flex flex-wrap items-center gap-x-3 gap-y-2">
        <h3 className="text-lg font-semibold text-fg">{vm.name}</h3>
        <Badge tone={stateTone(vm.state)}>{enumText(vm.state)}</Badge>
        <div className="ml-auto flex flex-wrap gap-2">
          {actions.map((a) => {
            const block = actionBlock(a, vm, device, offline, link);
            return (
              <Button key={a.key} size="sm" variant={a.tone === "danger" ? "danger-ghost" : "secondary"} disabled={block !== null} title={block ?? undefined} onClick={() => setActive(a)}>
                {a.label}
              </Button>
            );
          })}
        </div>
      </header>
      {note && <Alert tone={vm.incomplete ? "warn" : "info"}>{note}</Alert>}
      {views.length > 1 && (
        <Segmented label="Virtual machine view" value={view?.id ?? ""} onChange={(id) => url.set({ view: id === views[0]?.id ? null : id })} options={views.map((v) => ({ value: v.id, label: v.label }))} />
      )}
      {View && view && <View key={view.id} device={device} vm={vm} />}
      {active && <active.dialog device={device} vm={vm} onClose={() => setActive(null)} />}
    </div>
  );
}
