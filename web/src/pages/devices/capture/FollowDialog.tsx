import { useEffect, useState } from "react";
import { Dialog } from "../../../components/Dialog";
import { Alert, Spinner, cx } from "../../../components/ui";
import { errorMessage } from "../../../api/client";
import { formatSize } from "../../../lib/format";
import { payloadText, type Followed } from "./captureText";
import { rpc } from "./useFrames";

/** One followed stream: what the client sent and what the server answered, in the order it went, as Wireshark's Follow does. */
export function FollowDialog({ id, protocol, filter, onClose }: { id: string; protocol: string; filter: string; onClose: () => void }) {
  const [data, setData] = useState<Followed | null>(null);
  const [error, setError] = useState<string | null>(null);
  useEffect(() => {
    let live = true;
    rpc<Followed>(id, "follow", { follow: protocol, filter })
      .then((d) => live && setData(d))
      .catch((e: unknown) => live && setError(errorMessage(e)));
    return () => {
      live = false;
    };
  }, [id, protocol, filter]);
  return (
    <Dialog open onClose={onClose} size="lg" title={`Follow ${protocol} stream`} description={filter}>
      {error ? (
        <Alert tone="danger">{error}</Alert>
      ) : !data ? (
        <Spinner />
      ) : (
        <div className="flex flex-col gap-2">
          <p className="text-xs text-muted">
            <span className="text-danger">Client</span> {data.chost}:{data.cport} sent {formatSize(data.cbytes)}; <span className="text-info">server</span> {data.shost}:{data.sport} sent {formatSize(data.sbytes)}.
          </p>
          <pre aria-label="Stream content" className="max-h-[60vh] overflow-auto whitespace-pre-wrap break-all rounded-md border border-line bg-surface p-2 font-mono text-xs">
            {data.payloads.map((p, i) => (
              <span key={i} className={cx(p.s ? "text-info" : "text-danger")}>
                {payloadText(p.d)}
              </span>
            ))}
          </pre>
        </div>
      )}
    </Dialog>
  );
}
