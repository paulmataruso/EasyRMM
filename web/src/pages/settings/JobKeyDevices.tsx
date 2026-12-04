import { useState } from "react";
import { Link } from "react-router";
import { useApi } from "../../api/hooks";
import type { JobKeyDevices, JobKeyDeviceState, JobKeyStateCount } from "../../api/types";
import { Badge, Button, Card, ErrorState, Spinner, TableWrap, type Tone } from "../../components/ui";
import { formatRelative } from "../../lib/format";

// The devices' states in the ring (ADR-0057, Console): which agents trust the key every device is moved to, which are behind
// (and whether they are offline), and which have to be given a key by hand.

export const STATE_WORDS: Record<JobKeyDeviceState, { label: string; tone: Tone; text: string }> = {
  current: { label: "Current", tone: "ok", text: "Trusts the key devices are moved to, and no other." },
  moving: { label: "Moving", tone: "info", text: "Trusts the new key and an older one. The server hands over the rest by itself." },
  older: { label: "On an older key", tone: "warn", text: "Has not received the new key. It follows when it is online and next connects." },
  needs_repin: { label: "Needs re-pinning", tone: "danger", text: "Trusts no key the server can sign with. Give it the key on the computer: open the device." },
  unknown: { label: "Trusts an unknown key", tone: "warn", text: "Also trusts a key this server never held." },
  not_reporting: { label: "Not reporting", tone: "neutral", text: "Has not reported its keys: an older build, or not connected since." },
  cannot_follow: { label: "Cannot follow", tone: "danger", text: "Its agent update failed, so it stays on the build it has. Uninstall the agent and install it again." },
};

/** Settings > Job key > Devices: counts by state, and the devices of the state chosen. */
export function JobKeyDevicesCard({ counts }: { counts: JobKeyStateCount[] }) {
  const [state, setState] = useState<JobKeyDeviceState | "">("");
  const list = useApi<JobKeyDevices>(state === "" ? null : "/settings/job-key/devices", { state, limit: 100 }, { refetchInterval: 30_000 });
  const total = counts.reduce((n, c) => n + c.devices, 0);
  return (
    <Card title="Devices">
      <p className="mb-3 text-sm text-muted">
        {total.toLocaleString()} enrolled device{total === 1 ? "" : "s"}, by what their agents trust. Choose a state to list its devices.
      </p>
      <ul className="flex flex-wrap gap-2" aria-label="Devices by state">
        {counts.map((c) => {
          const w = STATE_WORDS[c.state];
          const active = state === c.state;
          return (
            <li key={c.state}>
              <button
                type="button"
                aria-pressed={active}
                title={w.text}
                onClick={() => setState(active ? "" : c.state)}
                className={`flex items-center gap-2 rounded border px-3 py-2 text-left text-sm ${active ? "border-accent bg-accent/10" : "border-line"}`}
              >
                <Badge tone={w.tone}>{w.label}</Badge>
                <span className="tabular-nums font-medium">{c.devices.toLocaleString()}</span>
                {c.offline > 0 && <span className="text-xs text-muted">{c.offline.toLocaleString()} offline</span>}
              </button>
            </li>
          );
        })}
      </ul>
      {state !== "" && (
        <div className="mt-4">
          {list.isPending && <Spinner />}
          {list.isError && <ErrorState error={list.error} onRetry={() => void list.refetch()} />}
          {list.data && (
            <>
              <p className="mb-2 text-sm text-muted">{STATE_WORDS[state].text}</p>
              <TableWrap>
                <table className="w-full text-sm">
                  <caption className="sr-only">Devices: {STATE_WORDS[state].label}</caption>
                  <thead>
                    <tr className="border-b border-line text-left text-xs text-muted">
                      <th className="px-3 py-2 font-medium">Device</th>
                      <th className="px-3 py-2 font-medium">Organization</th>
                      <th className="px-3 py-2 font-medium">Connection</th>
                      <th className="px-3 py-2 font-medium">Key generations</th>
                    </tr>
                  </thead>
                  <tbody>
                    {list.data.devices.map((d) => (
                      <tr key={d.id} className="border-b border-line last:border-0">
                        <td className="px-3 py-2">
                          <Link to={`/devices/${d.id}`} className="text-accent hover:underline">
                            {d.name}
                          </Link>
                        </td>
                        <td className="px-3 py-2">{d.organization}</td>
                        <td className="px-3 py-2">
                          {d.online ? <Badge tone="ok">Online</Badge> : <span className="text-muted">Offline{d.lastSeenAt ? `, seen ${formatRelative(d.lastSeenAt)}` : ", never seen"}</span>}
                        </td>
                        <td className="px-3 py-2 tabular-nums">{d.generations.length ? d.generations.join(", ") : "None reported"}</td>
                      </tr>
                    ))}
                    {list.data.devices.length === 0 && (
                      <tr>
                        <td colSpan={4} className="px-3 py-3 text-muted">
                          No device is in this state.
                        </td>
                      </tr>
                    )}
                  </tbody>
                </table>
              </TableWrap>
              <div className="mt-2">
                <Button size="sm" onClick={() => setState("")}>
                  Close the list
                </Button>
              </div>
            </>
          )}
        </div>
      )}
    </Card>
  );
}
