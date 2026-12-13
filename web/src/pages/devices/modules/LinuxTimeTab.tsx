import { useEffect, useRef, useState } from "react";
import { api } from "../../../api/client";
import { useApiMutation } from "../../../api/hooks";
import type { Device } from "../../../api/types";
import { useAuth } from "../../../auth/AuthContext";
import { Dialog } from "../../../components/Dialog";
import { useToast } from "../../../components/Toast";
import { Badge, Button, Card, InlineError, KeyValueList, Spinner, TextField } from "../../../components/ui";
import { formatDateTime, formatRelative } from "../../../lib/format";
import { offsetText } from "../../time/timeText";
import { TimePolicyCard, useDeviceTime } from "./TimePolicyCard";

/**
 * The Time tab of a Linux computer (ADR-0086, amendment 1): its time zone and time service as the computer last
 * reported them, the policy that covers it, and a way to set its time servers and time zone by hand. EasyRMM sets the
 * sources of chrony and systemd-timesyncd; it installs nothing.
 */
export function LinuxTimeTab({ device }: { device: Device }) {
  const { canAt } = useAuth();
  const toast = useToast();
  const scope = { organizationId: device.organizationId, siteId: device.siteId };
  const configure = canAt("device.configure", scope);
  // After a read or a change is started, look often until the report comes in (or a minute passes).
  const [watching, setWatching] = useState(false);
  const time = useDeviceTime(device.id, watching);
  const [dialog, setDialog] = useState(false);
  useEffect(() => {
    if (!watching) return;
    const t = setTimeout(() => setWatching(false), 60_000);
    return () => clearTimeout(t);
  }, [watching]);

  // What the tab shows is read by itself: a report older than two minutes (or none) starts a read when the tab opens.
  const read = useApiMutation(() => api.post(`/devices/${device.id}/time/read`, {}), { onSuccess: () => setWatching(true) });
  const asked = useRef(false);
  const takenAt = time.data?.state.takenAt;
  const known = time.data?.state.known;
  useEffect(() => {
    if (time.data === undefined || asked.current || !device.agent?.online) return;
    if (known && takenAt && Date.now() - new Date(takenAt).getTime() < 2 * 60_000) return;
    asked.current = true;
    read.mutate();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [time.data === undefined, known, takenAt]);

  if (time.isPending) return <Spinner />;
  const t = time.data;
  const st = t?.state;
  return (
    <div className="flex flex-col gap-4">
      <TimePolicyCard time={t} />
      <Card
        title="Time"
        actions={
          configure && (
            <Button size="sm" onClick={() => setDialog(true)}>
              Change
            </Button>
          )
        }
      >
        {!st?.known ? (
          <p className="text-sm text-muted">{device.agent?.online ? "Reading this computer's time." : "This computer is not checking in, so its time has not been read."}</p>
        ) : (
          <KeyValueList
            items={[
              ["Time zone", st.timezone || "—"],
              ["Time service", st.service === "none" ? <Badge key="s" tone="warn">None found</Badge> : <Badge key="s" tone="info">{st.service}</Badge>],
              ["Synchronized", st.synchronized === null ? "Not reported" : st.synchronized ? <Badge key="y" tone="ok">Yes</Badge> : <Badge key="y" tone="warn">No</Badge>],
              ["Following", st.source || "—"],
              ["Off by", offsetText(st.offsetMs)],
              ["Servers set by EasyRMM", (st.servers ?? []).join(" ") || "None"],
              ["Read", st.takenAt ? <span key="r" title={formatDateTime(st.takenAt)}>{formatRelative(st.takenAt)}</span> : "Never"],
            ]}
          />
        )}
        <InlineError error={read.error ?? time.error} />
      </Card>
      {dialog && <LinuxTimeDialog device={device} servers={(st?.servers ?? []).join(" ")} zone={st?.timezone ?? ""} onClose={() => setDialog(false)} onStarted={() => setWatching(true)} />}
    </div>
  );
}

function LinuxTimeDialog({ device, servers: current, zone: currentZone, onClose, onStarted }: { device: Device; servers: string; zone: string; onClose: () => void; onStarted: () => void }) {
  const toast = useToast();
  const [servers, setServers] = useState(current);
  const [zone, setZone] = useState(currentZone);
  const save = useApiMutation((body: { ntpServers: string; timezone: string }) => api.post(`/devices/${device.id}/time/linux`, body), {
    invalidate: ["/devices"],
    onSuccess: () => {
      toast.success("Setting the time on this computer. Its report follows in a moment.");
      onStarted();
      onClose();
    },
  });
  const nothing = !servers.trim() && !zone.trim();
  return (
    <Dialog open onClose={onClose} title="Change the time settings" description={`Set the time servers and the time zone of ${device.name}. Leave a field empty to leave it alone.`}>
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          if (!nothing) save.mutate({ ntpServers: servers.trim(), timezone: zone.trim() });
        }}
      >
        <TextField label="Time servers" value={servers} onChange={(e) => setServers(e.target.value)} placeholder="time.cloudflare.com" hint="Host names or addresses separated by spaces, up to 8." autoFocus />
        <TextField label="Time zone" value={zone} onChange={(e) => setZone(e.target.value)} placeholder="America/New_York" hint="An IANA name from the computer's own list." />
        <InlineError error={save.error} />
        <div className="flex justify-end gap-2 border-t border-line pt-3">
          <Button onClick={onClose} disabled={save.isPending}>
            Cancel
          </Button>
          <Button type="submit" variant="primary" loading={save.isPending} disabled={nothing}>
            Set
          </Button>
        </div>
      </form>
    </Dialog>
  );
}
