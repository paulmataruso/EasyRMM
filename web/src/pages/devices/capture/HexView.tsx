import { useMemo } from "react";
import { cx } from "../../../components/ui";
import { asciiChar, decodeBase64, hexByte, hexRows, inRange, offsetText } from "./captureText";

/**
 * The packet's bytes: offset, sixteen bytes in hex and the same as text, with the bytes of the chosen field marked.
 */
export function HexView({ bytes, marked }: { bytes: string; marked: number[] | undefined }) {
  const rows = useMemo(() => hexRows(decodeBase64(bytes)), [bytes]);
  return (
    <div role="region" aria-label="Packet bytes" className="font-mono text-xs leading-5">
      {rows.map((r) => (
        <div key={r.offset} className="flex gap-3 whitespace-pre">
          <span className="select-none text-muted">{offsetText(r.offset)}</span>
          <span>
            {r.bytes.map((b, i) => (
              <span key={i} className={cx(inRange(r.offset + i, marked) && "bg-accent text-white")}>
                {hexByte(b)}
                {i === 7 ? "  " : " "}
              </span>
            ))}
            {r.bytes.length < 16 && " ".repeat((16 - r.bytes.length) * 3 + (r.bytes.length <= 7 ? 1 : 0))}
          </span>
          <span>
            {r.bytes.map((b, i) => (
              <span key={i} className={cx(inRange(r.offset + i, marked) && "bg-accent text-white")}>
                {asciiChar(b)}
              </span>
            ))}
          </span>
        </div>
      ))}
    </div>
  );
}
