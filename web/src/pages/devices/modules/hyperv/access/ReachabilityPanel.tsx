import { Badge, InlineError, Spinner } from "../../../../../components/ui";
import type { Device } from "../../../../../api/types";
import { useWinmodRead } from "../../winmod";
import { refusalText } from "../refusals";
import { CONSOLE_PORT, type ConsoleInfoResult } from "./contract.gen";

/** The host's own facts about its console and its guest addresses (`console_info`); one read serves both dialogs. */
export function useConsoleInfo(device: Device, vmId: string) {
  return useWinmodRead<ConsoleInfoResult>(device.id, "hyperv.console_info", { vmId }, true, 30);
}

/**
 * What the host can say about reaching its console from your own computer (the `.rdp` file's route): whether the service
 * listens on port 2179 and whether its firewall has a rule for it. It never says the port is reachable: nothing here tested
 * it from your computer.
 */
export function ReachabilityPanel({ device, vmId }: { device: Device; vmId: string }) {
  const read = useConsoleInfo(device, vmId);
  const info = read.data?.data ?? null;
  const failure = read.data?.failure ?? null;
  return (
    <section aria-label="Reaching the console from your computer" className="rounded-md border border-line bg-raised p-3 text-sm">
      <h3 className="text-sm font-medium text-fg">From your own computer</h3>
      {read.data?.offline ? (
        <p className="mt-1 text-muted">The host is offline, so it cannot say anything about port {CONSOLE_PORT}.</p>
      ) : failure ? (
        <p className="mt-1 text-muted" role="status">{refusalText(failure)}</p>
      ) : read.data?.lost ? (
        <p className="mt-1 text-muted" role="status">{read.data.lost}</p>
      ) : read.error ? (
        <InlineError error={read.error} />
      ) : !info ? (
        <div className="mt-1"><Spinner label="Asking the host…" /></div>
      ) : (
        <ul className="mt-1 flex flex-col gap-1">
          <li className="flex items-center gap-2">
            <Badge tone={info.listening ? "ok" : "warn"}>{info.listening ? "Yes" : "No"}</Badge>
            <span>Hyper-V is listening on port {CONSOLE_PORT}</span>
          </li>
          <li className="flex items-center gap-2">
            <Badge tone={info.allowRule ? "ok" : "warn"}>{info.allowRule ? "Yes" : "No"}</Badge>
            <span>
              The host's firewall has a rule that allows port {CONSOLE_PORT}
              {info.allowRule ? (info.allowScopeAny ? ", from any address" : ", from some addresses only") : ""}
            </span>
          </li>
          <li className="flex items-center gap-2">
            <Badge tone="neutral">{info.enhancedMode ? "On" : "Off"}</Badge>
            <span>Enhanced session mode on the host</span>
          </li>
        </ul>
      )}
      <p className="mt-2 text-xs text-muted">Not tested from your computer. EasyRMM never opens the port for you.</p>
    </section>
  );
}
