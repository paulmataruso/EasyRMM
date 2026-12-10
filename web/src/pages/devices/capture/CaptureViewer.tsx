import { useEffect, useState } from "react";
import { ArrowLeft, Waypoints } from "lucide-react";
import { api, errorMessage } from "../../../api/client";
import { Alert, Badge, Button, Card, Spinner } from "../../../components/ui";
import { formatNumber, formatSize } from "../../../lib/format";
import { DownloadCapture } from "./DownloadCapture";
import { DetailTree } from "./DetailTree";
import { FilterBar } from "./FilterBar";
import { FollowDialog } from "./FollowDialog";
import { HexView } from "./HexView";
import { PacketList } from "./PacketList";
import { DEFAULT_COLUMNS, nodeFilter, type Capture, type CaptureStatus, type FrameDetail, type TreeNode } from "./captureText";
import { rpc, useFrames } from "./useFrames";

/**
 * A finished capture, opened in the viewer: the packet list, the protocol tree and the bytes of the chosen packet, a display
 * filter, and Follow stream. sharkd, Wireshark's engine, runs in a container of its own that has no network; the server
 * relays these few requests to it (ADR-0107). Opening it asks for a second factor and is recorded.
 */
export function CaptureViewer({ capture, onClose }: { capture: Capture; onClose: () => void }) {
  const id = capture.id;
  const [status, setStatus] = useState<CaptureStatus | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [protocols, setProtocols] = useState<string[]>([]);

  useEffect(() => {
    let live = true;
    api
      .post<{ status: CaptureStatus }>(`/captures/${id}/open`)
      .then((r) => {
        if (!live) return;
        setStatus(r.status);
        rpc<{ protocols: string[] }>(id, "analyse").then((a) => live && setProtocols(a.protocols ?? [])).catch(() => undefined);
      })
      .catch((e: unknown) => live && setError(errorMessage(e)));
    return () => {
      live = false;
      // The server keeps a viewer's process only while the capture is open.
      void api.post(`/captures/${id}/close`).catch(() => undefined);
    };
  }, [id]);

  return (
    <div className="flex flex-col gap-3">
      <div className="flex flex-wrap items-center gap-2">
        <Button size="sm" icon={<ArrowLeft className="size-3.5" aria-hidden />} onClick={onClose}>
          Captures
        </Button>
        <h2 className="text-sm font-semibold">
          Capture of {capture.interfaceName}
          {capture.filter ? <span className="font-normal text-muted"> · {capture.filter}</span> : null}
        </h2>
        {status && <Badge tone="neutral">{formatNumber(status.frames)} packets</Badge>}
        {capture.sizeBytes !== null && <Badge tone="neutral">{formatSize(capture.sizeBytes)}</Badge>}
        <span className="grow" />
        <DownloadCapture id={id} />
      </div>
      {error && <Alert tone="danger">{error}</Alert>}
      {!error && !status && <Spinner label="Opening the capture…" />}
      {status && <Opened id={id} status={status} protocols={protocols} />}
    </div>
  );
}

function Opened({ id, status, protocols }: { id: string; status: CaptureStatus; protocols: string[] }) {
  const [filter, setFilter] = useState("");
  const [selected, setSelected] = useState<number | null>(null);
  const [frame, setFrame] = useState<FrameDetail | null>(null);
  const [frameError, setFrameError] = useState<string | null>(null);
  const [node, setNode] = useState<{ path: string; node: TreeNode } | null>(null);
  const [follow, setFollow] = useState<{ protocol: string; filter: string } | null>(null);
  const frames = useFrames(id, filter, status.frames);
  const columns = status.columns && status.columns.length > 0 ? status.columns : DEFAULT_COLUMNS;

  useEffect(() => {
    if (selected === null) return;
    let live = true;
    setFrameError(null);
    rpc<FrameDetail>(id, "frame", { frame: selected })
      .then((d) => {
        if (!live) return;
        setFrame(d);
        setNode(null);
      })
      .catch((e: unknown) => live && setFrameError(errorMessage(e)));
    return () => {
      live = false;
    };
  }, [id, selected]);

  const marked = node?.node.h;
  const nodeExpr = node ? nodeFilter(node.node) : null;

  return (
    <>
      <Card padded className="flex flex-col gap-2">
        <FilterBar id={id} applied={filter} onApply={setFilter} />
        {protocols.length > 0 && (
          <div className="flex flex-wrap items-center gap-1.5" aria-label="Protocols in this capture">
            <span className="text-xs text-muted">Protocols</span>
            {protocols
              .filter((p) => p !== "frame")
              .map((p) => (
                <button
                  key={p}
                  type="button"
                  onClick={() => setFilter(p)}
                  className="rounded border border-line px-1.5 py-0.5 font-mono text-xs hover:bg-hover focus-visible:outline-2 focus-visible:outline-accent"
                >
                  {p}
                </button>
              ))}
          </div>
        )}
      </Card>
      {frames.error != null && <Alert tone="danger">{errorMessage(frames.error)}</Alert>}
      <PacketList
        label="Packets"
        columns={columns}
        total={frames.total}
        row={frames.row}
        ensure={frames.ensure}
        selected={selected}
        onSelect={(num) => setSelected(num)}
      />
      <div className="grid gap-3 lg:grid-cols-2">
        <Card title="Packet details" actions={frame?.fol && frame.fol.length > 0 ? frame.fol.map(([p, f]) => (
          <Button key={p + f} size="sm" icon={<Waypoints className="size-3.5" aria-hidden />} onClick={() => setFollow({ protocol: p, filter: f })}>
            Follow {p} stream
          </Button>
        )) : undefined}>
          {selected === null ? (
            <p className="text-sm text-muted">Choose a packet to see its protocols and fields.</p>
          ) : frameError ? (
            <Alert tone="danger">{frameError}</Alert>
          ) : !frame ? (
            <Spinner />
          ) : (
            <div className="flex flex-col gap-2">
              <div className="max-h-72 overflow-auto">
                <DetailTree nodes={frame.tree} selected={node?.path ?? null} onSelect={(path, n) => setNode({ path, node: n })} />
              </div>
              {nodeExpr && (
                <div className="flex items-center gap-2 border-t border-line pt-2">
                  <code className="truncate text-xs">{nodeExpr}</code>
                  <Button size="sm" onClick={() => setFilter(nodeExpr)}>
                    Use as filter
                  </Button>
                </div>
              )}
            </div>
          )}
        </Card>
        <Card title="Packet bytes" actions={frame ? <Badge tone="neutral">{`${Math.floor((frame.bytes.length * 3) / 4)} bytes`}</Badge> : undefined}>
          {frame ? <div className="max-h-72 overflow-auto"><HexView bytes={frame.bytes} marked={marked} /></div> : <p className="text-sm text-muted">The bytes of the chosen packet show here.</p>}
        </Card>
      </div>
      {follow && <FollowDialog id={id} protocol={follow.protocol} filter={follow.filter} onClose={() => setFollow(null)} />}
    </>
  );
}
