import { useList } from "../../api/hooks";
import type { Bmc } from "../../api/bmcTypes";
import { Card } from "../../components/ui";
import { BmcReading, BmcStateBadge } from "../bmc/BmcReading";

/**
 * What the server's management controller reports over Redfish (ADR-0098), on the Hardware tab of the computer the
 * controller is linked to: its own power, health, temperatures, fans, power supplies and event log. The same power
 * supply, fan and temperature items feed the computer's hardware alerts. Shown only for a computer that has a controller
 * linked to it; a site's Server hardware tab links one.
 */
export function BmcCard({ deviceId }: { deviceId: string }) {
  const q = useList<Bmc>(`/devices/${deviceId}/bmc`, undefined, { refetchInterval: 60_000 });
  if (q.isPending || q.isError || q.items.length === 0) return null;
  return (
    <>
      {q.items.map((b) => (
        <Card key={b.id} title={`Management controller: ${b.name}`} actions={<BmcStateBadge bmc={b} />}>
          <BmcReading bmc={b} />
        </Card>
      ))}
    </>
  );
}
