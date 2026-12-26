import { useState } from "react";
import type { Device } from "../../../api/types";
import { Card, Segmented } from "../../../components/ui";
import { CollectedLogsPanel } from "../CollectedLogs";
import { EventLogPanel } from "./EventLogTab";
import { useUrlState } from "../../../lib/urlState";

type Mode = "computer" | "collected";

/**
 * A device's event logs in two modes of one tab (ADR-0068, With ADR-0060). *On the computer* reads the computer's own
 * logs when asked, for holders of eventlog.view, as far back as the computer keeps them. *Collected* reads what the
 * collector stored on the server, for holders of log.view, as far back as the retention keeps it, also after the computer
 * is gone. A collected Windows event can be opened on the computer, where its message and XML are; if the log has moved
 * on, the computer says so.
 */
export function EventLogsTab({ device, live, collected, initialMode }: { device: Device; live: boolean; collected: boolean; initialMode: Mode }) {
  const url = useUrlState();
  const wanted = url.get("logs") || initialMode;
  const mode: Mode = (wanted === "collected" && collected) || !live ? "collected" : "computer";
  const setMode = (m: Mode) => url.go({ logs: m });
  const [opening, setOpening] = useState<{ log: string; record: number; time: string } | null>(null);

  const switcher =
    live && collected ? (
      <Segmented<Mode>
        label="Where the events are read from"
        value={mode}
        onChange={(m) => {
          setOpening(null);
          setMode(m);
        }}
        options={[
          { value: "computer", label: "On the computer" },
          { value: "collected", label: "Collected" },
        ]}
      />
    ) : null;

  if (mode === "computer" && live) return <EventLogPanel device={device} modeSwitch={switcher} opening={opening} />;
  return (
    <div className="flex flex-col gap-4">
      {switcher && (
        <Card padded>
          <div className="flex flex-wrap items-center gap-3">
            {switcher}
            <span className="text-sm text-muted">What the collector stored on the server: it holds history after the computer's own logs have wrapped, and works while the computer is off.</span>
          </div>
        </Card>
      )}
      <CollectedLogsPanel
        device={device}
        onOpenOnComputer={
          live
            ? (e) => {
                setOpening(e);
                setMode("computer");
              }
            : undefined
        }
      />
    </div>
  );
}
