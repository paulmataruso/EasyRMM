import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Badge, Button, Card, EmptyState } from "../../../../../components/ui";
import { enumText } from "../core/vmText";
import type { VmDetail } from "../types";
import { ChangeDialog } from "./useSettings";

type Service = VmDetail["integrationServices"][number];

/** What each service does, by its GUID: the names Hyper-V prints are translated, so they are never what a service is told apart by. */
const ABOUT: Record<string, string> = {
  "84eaae65-2f2e-45f5-9bb5-0e857dc8eb47": "Tells the host the guest is running.",
  "9f8233ac-be49-4c79-8ee3-e7e1985b2077": "Lets the host shut the guest down cleanly.",
  "2497f4de-e9fa-4204-80e4-4b75c46419c0": "Keeps the guest's clock the same as the host's.",
  "2a34b1c2-fd73-4043-8a5b-dd2159bc743f": "Passes settings between the host and the guest.",
  "5ced1297-4598-4915-a5fc-ad21bb4d02a4": "Lets backups take a consistent copy of the guest's disks.",
  "6c09bb55-d683-4da0-8931-c9bf705f6480": "Lets the host copy files into the guest.",
};

/** The integration services of the VM: each on or off, by its GUID. They change while the VM runs. */
export function ServicesCard({ device, vm, blocked }: { device: Device; vm: VmDetail; blocked: string | null }) {
  const [asking, setAsking] = useState<Service | null>(null);
  return (
    <Card title="Integration services" padded={false}>
      {vm.integrationServices.length === 0 ? (
        <EmptyState compact title="No integration services">Hyper-V did not list any for this virtual machine.</EmptyState>
      ) : (
        <ul className="divide-y divide-line">
          {vm.integrationServices.map((s) => (
            <li key={s.id} className="flex flex-wrap items-center gap-x-3 gap-y-1 px-4 py-2.5 text-sm">
              <div className="min-w-0 flex-1">
                <div className="font-medium">{s.name}</div>
                {ABOUT[s.id] && <div className="text-xs text-muted">{ABOUT[s.id]}</div>}
              </div>
              <Badge tone={s.enabled ? "ok" : "neutral"}>{s.enabled ? "On" : "Off"}</Badge>
              <span className="w-24 text-xs text-muted">{s.enabled ? enumText(s.status) : ""}</span>
              <Button size="sm" disabled={blocked !== null} title={blocked ?? undefined} onClick={() => setAsking(s)}>
                {s.enabled ? "Turn off" : "Turn on"}
              </Button>
            </li>
          ))}
        </ul>
      )}
      {asking && (
        <ChangeDialog
          device={device}
          vm={vm}
          action="hyperv.vm_integration_set"
          tier={2}
          params={{ serviceId: asking.id, enabled: !asking.enabled }}
          title={`${asking.enabled ? "Turn off" : "Turn on"} ${asking.name} for ${vm.name}?`}
          confirmLabel={asking.enabled ? "Turn off" : "Turn on"}
          onClose={() => setAsking(null)}
        >
          <p>
            {asking.enabled
              ? "The host stops using this service with the guest. The virtual machine keeps running."
              : "The host starts using this service with the guest. The guest needs its integration components for it to answer."}
          </p>
        </ChangeDialog>
      )}
    </Card>
  );
}
