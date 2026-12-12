import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { SettingsGrid, SettingsWide } from "../../../../../components/ui";
import type { VmDetail } from "../types";
import { SETTINGS_CARDS } from "./cards";
import { FirmwareCard } from "./FirmwareCard";
import { GeneralCard } from "./GeneralCard";
import { MemoryCard } from "./MemoryCard";
import { MeteringCard } from "./MeteringCard";
import { ProcessorCard } from "./ProcessorCard";
import { ServicesCard } from "./ServicesCard";
import { useSettingsBlock } from "./useSettings";

/**
 * A VM's Settings view (ADR-0099 section 9): one card per area, then the cards other packages add (disks and DVD, network adapters; `cards.ts`).
 * Why a card cannot be saved (rights, a clustered or half-made VM, an offline computer) is said once, above the cards, and on each button.
 */
export function SettingsView({ device, vm }: { device: Device; vm: VmDetail }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const blocked = useSettingsBlock(device, vm);
  const others = SETTINGS_CARDS.filter((c) => canAt(c.permission, at)).sort((a, b) => a.order - b.order);
  return (
    <div className="flex flex-col gap-4">
      {blocked && <p className="text-sm text-muted">{blocked}</p>}
      <SettingsGrid>
        <GeneralCard device={device} vm={vm} blocked={blocked} />
        <ProcessorCard device={device} vm={vm} blocked={blocked} />
        <MemoryCard device={device} vm={vm} blocked={blocked} />
        <FirmwareCard device={device} vm={vm} blocked={blocked} />
        <SettingsWide>
          <ServicesCard device={device} vm={vm} blocked={blocked} />
          <MeteringCard device={device} vm={vm} blocked={blocked} />
        </SettingsWide>
        {others.length > 0 && (
          <SettingsWide>
            {others.map((c) => (
              <c.component key={c.id} device={device} vm={vm} />
            ))}
          </SettingsWide>
        )}
      </SettingsGrid>
    </div>
  );
}
