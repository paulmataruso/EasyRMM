import type { Device } from "../../../../api/types";
import { useAuth } from "../../../../auth/AuthContext";
import { Alert, Segmented } from "../../../../components/ui";
import { useUrlState } from "../../../../lib/urlState";
import { ModuleTab } from "../ModuleTab";
import { SkeletonKeyValue, SkeletonTable } from "../skeletons";
import { useWinmodRead } from "../winmod";
import { refusalText } from "./refusals";
import { SplitBrainBanner } from "./replica/Unplanned";
import { HYPERV_SECTIONS } from "./sections";
import type { HvStatus } from "./types";

/** Why the host cannot be managed yet, or null when it can (ADR-0099 section 9). The other sections wait for it. */
export function blockedReason(st: HvStatus | null): string | null {
  if (!st) return null;
  if (!st.supported) return "This computer cannot be managed: Hyper-V management needs Windows Server 2016 or later with the Hyper-V service installed.";
  if (st.tools === "missing") return "The Hyper-V PowerShell tools are not installed on this computer. Install them from the Overview.";
  if (st.serviceState !== "running") return "The Hyper-V Virtual Machine Management service is not running. See the Overview.";
  return null;
}

/**
 * The device page's "Hyper-V" tab (ADR-0099): the module's frame, and one section at a time chosen with the same
 * Segmented control as the Roles tab. The section, the VM and the VM's view are in the URL (`?tab=hyperv&section=machines&vm=<id>&view=summary`), so
 * a view can be linked and survives a reload.
 */
export function HyperVTab({ device }: { device: Device }) {
  const { canAt } = useAuth();
  const url = useUrlState();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const status = useWinmodRead<HvStatus>(device.id, "hyperv.status", {});
  const st = status.data?.data ?? null;
  const failure = status.data?.failure ?? null;
  const lost = status.data?.lost ?? null;
  const sections = HYPERV_SECTIONS.filter((s) => canAt(s.permission, at) && (s.when?.(st) ?? true));
  const section = sections.find((s) => s.id === url.get("section")) ?? sections[0];
  if (!section) return null;
  const Section = section.component;
  const blocked = section.id !== "overview" ? blockedReason(st) : null;
  return (
    <ModuleTab
      name="Hyper-V"
      asOf={st ? (status.data?.finishedAt ?? null) : null}
      refreshing={status.isFetching}
      loading={!st && !failure && !lost && !status.error}
      skeleton={
        <>
          <SkeletonKeyValue title="Host" rows={6} />
          <SkeletonTable title="Virtual machines" columns={5} rows={3} />
        </>
      }
      offline={status.data?.offline}
      unavailable={failure ? refusalText(failure) : (lost ?? undefined)}
    >
      <SplitBrainBanner device={device} />
      {sections.length > 1 && (
        <Segmented
          label="Hyper-V section"
          value={section.id}
          onChange={(id) => url.go({ section: id === sections[0]?.id ? null : id, vm: null, view: null })}
          options={sections.map((s) => ({ value: s.id, label: s.label }))}
        />
      )}
      {blocked ? <Alert tone="warn">{blocked}</Alert> : <Section key={section.id} device={device} />}
    </ModuleTab>
  );
}
