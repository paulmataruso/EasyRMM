import type { ReactNode } from "react";
import { useApi } from "../../api/hooks";
import type { Device, DeviceJobKey } from "../../api/types";
import { Alert, Card } from "../../components/ui";
import { CodeBlock } from "../../components/Copy";

// The re-pin helper (ADR-0057, Console, "A device's page"). A device whose agent trusts no key the server can sign with, or
// also trusts one it never held, cannot be fixed by the server: it refuses every instruction. The command gives it the key on
// the computer itself, through a terminal that goes through MeshAgent (which does not depend on the agent's key or trust).

/** Shows nothing unless the device has to be given a key by hand. */
export function AgentKeyCard({ device, terminal }: { device: Device; terminal: ReactNode }) {
  const key = useApi<DeviceJobKey>(device.agent ? `/devices/${device.id}/job-key` : null, undefined, { refetchInterval: 30_000 });
  const k = key.data;
  if (!k || !k.needed) return null;
  return (
    <Card title="Signing key" className="mb-5">
      <div className="flex flex-col gap-3">
        <Alert tone={k.state === "needs_repin" ? "danger" : "warn"} title={k.state === "needs_repin" ? "Needs re-pinning" : "Trusts an unknown key"}>
          {k.reasons.join(" ")}
        </Alert>
        <ol className="flex list-decimal flex-col gap-3 pl-5 text-sm">
          <li>
            <span className="block">Open a terminal on the device through MeshAgent. It does not use the agent&apos;s keys.</span>
            <div className="mt-1.5">
              {k.canTerminal && device.canTerminal ? terminal : <span className="text-muted">A terminal is not available now: remote access is not connected, or you may not open one.</span>}
            </div>
          </li>
          <li>
            <span className="block">
              Run this in it as an administrator. It gives the agent key {k.generation} ({k.fingerprint}).
              {k.force && " It also drops the key this server never held, which is why it says --force. Check that you want that first."}
            </span>
            <div className="mt-1.5">
              <CodeBlock code={k.command} />
            </div>
          </li>
          <li>The agent reports its keys at its next heartbeat and this card goes away.</li>
        </ol>
      </div>
    </Card>
  );
}
