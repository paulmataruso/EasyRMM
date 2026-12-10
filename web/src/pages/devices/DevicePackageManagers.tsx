import { Wrench } from "lucide-react";
import { api, errorMessage } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { Device, Inventory, ManagerState } from "../../api/types";
import { Badge, Button, Card } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";

/**
 * What the card says of one package manager. Green only for one that was run and worked (ADR-0107); a manager that is
 * not there, or is there and did not work when it was checked, is amber with the reason.
 */
export function managerSummary(m: ManagerState): { tone: "ok" | "warn"; label: string; detail: string } {
  if (m.ok) return { tone: "ok", label: "Working", detail: m.version ? `Version ${m.version}` : "" };
  return { tone: "warn", label: m.present ? "Needs attention" : "Not installed", detail: m.reason ?? "" };
}

function Row({ name, state }: { name: string; state: ManagerState }) {
  const s = managerSummary(state);
  return (
    <li className="flex flex-wrap items-baseline gap-x-3 gap-y-1 py-1.5">
      <span className="w-28 text-sm font-medium">{name}</span>
      <Badge tone={s.tone}>{s.label}</Badge>
      {s.detail && <span className="min-w-0 text-xs text-muted break-words">{s.detail}</span>}
    </li>
  );
}

/**
 * winget and Chocolatey on a Windows computer (ADR-0107): the server has the computer install and verify them after the
 * agent is installed, and again when one is missing or does not work. This card shows what the agent last reported, and
 * the Repair button that has the computer try again now. Nothing here can fail the agent.
 */
export function PackageManagersCard({ device, inventory }: { device: Device; inventory: Inventory }) {
  const repair = useApiMutation(() => api.post(`/devices/${device.id}/package-managers/repair`), {
    invalidate: [`/devices/${device.id}/inventory`],
  });
  const pm = inventory.packageManagers;
  const all = pm?.winget.ok && pm.choco.ok;
  return (
    <Card
      className="mb-3"
      title="Package managers"
      actions={
        device.canManageSoftware && (
          <Button size="sm" variant="secondary" icon={<Wrench className="size-4" aria-hidden />} loading={repair.isPending} disabled={!device.online || repair.isSuccess} onClick={() => repair.mutate()}>
            Repair
          </Button>
        )
      }
    >
      {pm ? (
        <>
          <ul className="divide-y divide-line">
            <Row name="winget" state={pm.winget} />
            <Row name="Chocolatey" state={pm.choco} />
          </ul>
          <p className="mt-2 text-xs text-muted">
            {pm.checkedAt ? (
              <>
                Checked <span title={formatDateTime(pm.checkedAt)}>{formatRelative(pm.checkedAt)}</span>.
              </>
            ) : (
              "Not checked yet. The server asks this computer to install and check them shortly."
            )}
            {!all && " If one is missing or does not work, the server tries again by itself, a few times a day at first."}
          </p>
        </>
      ) : (
        <p className="text-sm text-muted">
          This computer&rsquo;s agent does not report its package managers. Update the agent, and winget and Chocolatey are installed and checked.
        </p>
      )}
      {repair.isSuccess && (
        <p role="status" className="mt-2 text-xs text-muted">
          Repair started. It can take several minutes; this card shows the result when the computer reports.
        </p>
      )}
      {repair.isError && (
        <p role="alert" className="mt-2 text-xs text-danger">
          {errorMessage(repair.error)}
        </p>
      )}
    </Card>
  );
}
