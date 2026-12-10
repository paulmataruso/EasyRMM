// Packet capture (ADR-0107), a device's tab: choose an interface, optionally a filter, a duration and a size, and start; the
// agent captures with tcpdump (Linux) or pktmon (Windows) and sends the file to the server; the console opens it in a
// Wireshark-style viewer. A capture holds the traffic of the computer, credentials and personal data included, so starting,
// opening, downloading and deleting one ask for a second factor, are recorded, and a capture is deleted when its retention ends.
import { useEffect, useState, type FormEvent } from "react";
import { Eye, Network, Play, RefreshCw, Square, Trash2 } from "lucide-react";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { Device } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, EmptyState, ErrorState, Field, Input, InlineError, Select, SelectField, Spinner, TableWrap } from "../../components/ui";
import { formatDateTime, formatDuration, formatNumber, formatRelative, formatSize } from "../../lib/format";
import { useUrlState } from "../../lib/urlState";
import { CaptureViewer } from "./capture/CaptureViewer";
import { DownloadCapture } from "./capture/DownloadCapture";
import {
  DURATIONS,
  ENDED_WORDS,
  NEW_FORM,
  SIZES,
  STATE_WORDS,
  formProblem,
  isActive,
  startBody,
  type Capture,
  type CaptureInterfaces,
  type StartForm,
} from "./capture/captureText";

export function CapturePanel({ device }: { device: Device }) {
  const url = useUrlState();
  const open = url.get("capture");
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const mayRun = canAt("capture.run", at);
  const mayView = canAt("capture.view", at);
  const list = useApi<{ captures: Capture[] }>(mayView ? `/devices/${device.id}/captures` : null, undefined, {
    refetchInterval: (data) => (data?.captures.some((c) => isActive(c.state)) ? 3_000 : 30_000),
  });
  const captures = list.data?.captures ?? [];
  const current = open ? captures.find((c) => c.id === open && c.state === "ready") : undefined;
  if (current) return <CaptureViewer capture={current} onClose={() => url.set({ capture: null })} />;
  return (
    <div className="flex flex-col gap-4">
      {mayRun && <StartCard device={device} busy={captures.some((c) => isActive(c.state))} />}
      <Card title="Captures" actions={<Badge tone="neutral">Kept {formatDuration(7 * 86400)} after they finish</Badge>}>
        {!mayView ? (
          <p className="text-sm text-muted">You may start captures here but not read them.</p>
        ) : list.isPending ? (
          <Spinner />
        ) : list.isError ? (
          <ErrorState error={list.error} onRetry={() => void list.refetch()} compact />
        ) : captures.length === 0 ? (
          <EmptyState compact icon={<Network className="size-5" aria-hidden />} title="No captures yet">
            Start one above. It is kept for a few days, and deleted when you delete it.
          </EmptyState>
        ) : (
          <CaptureTable device={device} captures={captures} onOpen={(c) => url.set({ capture: c.id })} />
        )}
      </Card>
    </div>
  );
}

/** The interface list is the agent's: asked for when the tab opens and not yet known, and again on request. */
function useInterfaces(device: Device) {
  const path = `/devices/${device.id}/capture/interfaces`;
  const q = useApi<{ interfaces: CaptureInterfaces | null }>(path, undefined, {
    refetchInterval: (data) => (data?.interfaces == null ? 3_000 : false),
  });
  const refresh = useApiMutation(() => api.post(`${path}/refresh`), { invalidate: [path] });
  const asked = useState({ done: false })[0];
  const known = q.data?.interfaces ?? null;
  useEffect(() => {
    if (q.isSuccess && known === null && !asked.done) {
      asked.done = true;
      refresh.mutate(undefined);
    }
  }, [q.isSuccess, known, asked, refresh]);
  return { interfaces: known, loading: q.isPending, error: q.error, refresh };
}

function StartCard({ device, busy }: { device: Device; busy: boolean }) {
  const toast = useToast();
  const windows = device.platform === "windows";
  const { interfaces, loading, error, refresh } = useInterfaces(device);
  const [form, setForm] = useState<StartForm>(NEW_FORM);
  const [raw, setRaw] = useState(false);
  const set = (patch: Partial<StartForm>) => setForm((f) => ({ ...f, ...patch }));
  const start = useApiMutation((body: Record<string, unknown>) => api.post<Capture>(`/devices/${device.id}/captures`, body), {
    invalidate: [`/devices/${device.id}/captures`],
    onSuccess: () => toast.success("The capture is running. It ends at its time or size limit, or when you stop it."),
  });
  const problem = formProblem(form, device.platform);
  const first = interfaces?.interfaces[0]?.id;
  // The first interface is chosen until the person chooses another.
  useEffect(() => {
    if (interfaces && form.interfaceId === "" && first !== undefined && !windows) setForm((f) => ({ ...f, interfaceId: first }));
  }, [interfaces, first, windows, form.interfaceId]);

  function submit(e: FormEvent) {
    e.preventDefault();
    if (problem || busy) return;
    start.mutate(startBody(form, device.platform));
  }

  return (
    <Card
      title="Start a capture"
      actions={
        <Button size="sm" icon={<RefreshCw className="size-3.5" aria-hidden />} loading={refresh.isPending} onClick={() => refresh.mutate(undefined)}>
          Refresh interfaces
        </Button>
      }
    >
      <form onSubmit={submit} className="flex flex-col gap-3">
        {device.agent === null ? (
          <Alert tone="warn">This computer has no EasyRMM agent, so it cannot capture.</Alert>
        ) : loading ? (
          <Spinner />
        ) : (
          <>
            {interfaces === null && !error && <Alert tone="info">Asking the computer for its network interfaces. This takes a few seconds when it is online.</Alert>}
            {interfaces && !interfaces.present && (
              <Alert tone="info">
                {windows
                  ? "Packet Monitor (pktmon) was not found on this computer. It is part of Windows 10 version 1809, Windows Server 2019 and later."
                  : "tcpdump is not installed on this computer. The agent installs it from the system's package manager when the capture starts."}
              </Alert>
            )}
            <div className="grid gap-3 md:grid-cols-3">
              <SelectField label="Interface" value={form.interfaceId} onChange={(e) => set({ interfaceId: e.target.value })} disabled={!interfaces}>
                {(interfaces?.interfaces ?? []).map((i) => (
                  <option key={i.id} value={i.id}>
                    {i.name}
                    {i.addresses && i.addresses.length > 0 ? ` (${i.addresses.slice(0, 2).join(", ")})` : i.description && i.id !== "any" ? ` (${i.description})` : ""}
                    {i.up ? "" : " (down)"}
                  </option>
                ))}
              </SelectField>
              <SelectField label="Stop after" value={form.durationSeconds} onChange={(e) => set({ durationSeconds: Number(e.target.value) })}>
                {DURATIONS.map((d) => (
                  <option key={d.value} value={d.value}>
                    {d.label}
                  </option>
                ))}
              </SelectField>
              <SelectField
                label={windows ? "Keep at most" : "Stop at"}
                value={form.maxBytes}
                onChange={(e) => set({ maxBytes: Number(e.target.value) })}
                hint={windows ? "Windows keeps the newest packets within this size." : undefined}
              >
                {SIZES.map((s) => (
                  <option key={s.value} value={s.value}>
                    {s.label}
                  </option>
                ))}
              </SelectField>
            </div>
            {!raw ? (
              <div className="grid gap-3 md:grid-cols-3">
                <Field label="Host" htmlFor="cap-host" hint={windows ? "An IP address or a network, such as 10.0.0.0/24." : "A name, an IP address or a network."}>
                  <Input id="cap-host" value={form.host} onChange={(e) => set({ host: e.target.value })} placeholder="any" />
                </Field>
                <Field label="Port" htmlFor="cap-port">
                  <Input id="cap-port" inputMode="numeric" value={form.port} onChange={(e) => set({ port: e.target.value })} placeholder="any" />
                </Field>
                <SelectField label="Protocol" value={form.protocol} onChange={(e) => set({ protocol: e.target.value as StartForm["protocol"] })}>
                  <option value="">Any</option>
                  <option value="tcp">TCP</option>
                  <option value="udp">UDP</option>
                  <option value="icmp">ICMP</option>
                </SelectField>
              </div>
            ) : (
              <Field label="Capture filter (BPF)" htmlFor="cap-bpf" hint="The filter tcpdump takes, such as  host 10.0.0.5 and tcp port 443.">
                <Input id="cap-bpf" value={form.bpf} onChange={(e) => set({ bpf: e.target.value })} spellCheck={false} />
              </Field>
            )}
            <div className="flex flex-wrap items-center gap-4">
              <label className="flex items-center gap-2 text-sm">
                <input type="checkbox" checked={form.headersOnly} onChange={(e) => set({ headersOnly: e.target.checked })} />
                Headers only (the first 96 bytes of each packet; less data on a busy link)
              </label>
              {!windows && (
                <label className="flex items-center gap-2 text-sm">
                  <input
                    type="checkbox"
                    checked={raw}
                    onChange={(e) => {
                      setRaw(e.target.checked);
                      set({ host: "", port: "", protocol: "", bpf: "" });
                    }}
                  />
                  Write the capture filter myself
                </label>
              )}
            </div>
            {problem && <p className="text-xs text-danger">{problem}</p>}
            <InlineError error={start.error} />
            {busy && <p className="text-xs text-muted">A capture is running on this computer. Stop it, or wait for it, to start another.</p>}
            <p className="text-xs text-muted">
              A capture can hold passwords and personal data. Starting it asks for your second factor and is recorded; the file is kept on this server for a few
              days, and the agent runs the tool at a low priority within the limits above.
            </p>
            <div>
              <Button type="submit" variant="primary" icon={<Play className="size-3.5" aria-hidden />} loading={start.isPending} disabled={!!problem || busy || !interfaces}>
                Start capture
              </Button>
            </div>
          </>
        )}
      </form>
    </Card>
  );
}

function CaptureTable({ device, captures, onOpen }: { device: Device; captures: Capture[]; onOpen: (c: Capture) => void }) {
  const { canAt } = useAuth();
  const toast = useToast();
  const mayRun = canAt("capture.run", { organizationId: device.organizationId, siteId: device.siteId });
  const [deleting, setDeleting] = useState<Capture | null>(null);
  const done = { invalidate: [`/devices/${device.id}/captures`] };
  const stop = useApiMutation((c: Capture) => api.post(`/captures/${c.id}/stop`), { ...done, onSuccess: () => toast.success("Stopping. The file is sent to the server when the agent has closed it.") });
  const remove = useApiMutation((c: Capture) => api.del(`/captures/${c.id}`), {
    ...done,
    onSuccess: () => {
      setDeleting(null);
      toast.success("The capture is deleted.");
    },
  });
  return (
    <>
      <TableWrap>
        <table className="w-full text-left text-sm">
          <thead className="text-xs text-muted">
            <tr>
              <th className="py-1 pr-3 font-medium">Started</th>
              <th className="py-1 pr-3 font-medium">Interface and filter</th>
              <th className="py-1 pr-3 font-medium">State</th>
              <th className="py-1 pr-3 font-medium">Packets</th>
              <th className="py-1 pr-3 font-medium">Size</th>
              <th className="py-1 font-medium">
                <span className="sr-only">Actions</span>
              </th>
            </tr>
          </thead>
          <tbody>
            {captures.map((c) => {
              const w = STATE_WORDS[c.state];
              return (
                <tr key={c.id} className="border-t border-line align-top">
                  <td className="py-2 pr-3" title={formatDateTime(c.createdAt)}>
                    {formatRelative(c.createdAt)}
                    <div className="text-xs text-muted">{c.createdBy}</div>
                  </td>
                  <td className="py-2 pr-3">
                    {c.interfaceName}
                    {c.filter && <div className="font-mono text-xs text-muted">{c.filter}</div>}
                    {c.snapLen > 0 && <div className="text-xs text-muted">Headers only</div>}
                  </td>
                  <td className="py-2 pr-3">
                    <Badge tone={w.tone}>{w.label}</Badge>
                    {c.state === "failed" && c.error && <div className="mt-1 max-w-xs text-xs text-danger">{c.error}</div>}
                    {c.state === "ready" && c.endedBy && <div className="mt-1 text-xs text-muted">{ENDED_WORDS[c.endedBy]}</div>}
                    {c.state === "uploading" && <div className="mt-1 text-xs text-muted">{formatSize(c.receivedBytes)} received</div>}
                  </td>
                  <td className="py-2 pr-3">{c.packets === null ? "" : formatNumber(c.packets)}</td>
                  <td className="py-2 pr-3">{c.sizeBytes === null ? "" : formatSize(c.sizeBytes)}</td>
                  <td className="py-2">
                    <div className="flex flex-wrap justify-end gap-1.5">
                      {c.state === "ready" && (
                        <>
                          <Button size="sm" variant="primary" icon={<Eye className="size-3.5" aria-hidden />} onClick={() => onOpen(c)}>
                            Open
                          </Button>
                          <DownloadCapture id={c.id} label="Download" />
                        </>
                      )}
                      {mayRun && c.state === "running" && (
                        <Button size="sm" icon={<Square className="size-3.5" aria-hidden />} loading={stop.isPending} onClick={() => stop.mutate(c)}>
                          Stop
                        </Button>
                      )}
                      {mayRun && (
                        <Button size="sm" variant="danger-ghost" aria-label={`Delete the capture of ${c.interfaceName}`} icon={<Trash2 className="size-3.5" aria-hidden />} onClick={() => setDeleting(c)}>
                          Delete
                        </Button>
                      )}
                    </div>
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </TableWrap>
      <ConfirmDialog
        open={deleting !== null}
        onClose={() => setDeleting(null)}
        onConfirm={() => deleting && remove.mutate(deleting)}
        title="Delete this capture?"
        confirmLabel="Delete"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        The file is removed from the server and cannot be brought back. {deleting?.state === "running" ? "The capture on the computer stops." : ""} Deleting is recorded in the audit log.
      </ConfirmDialog>
    </>
  );
}
