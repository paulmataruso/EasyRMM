import { useEffect, useState } from "react";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Button, InlineError, KeyValueList } from "../../../../../components/ui";
import { formatDateTime } from "../../../../../lib/format";
import { ActionDialog, Done } from "../ActionDialog";
import { OuPicker } from "../OuPicker";
import type { ComputerRow } from "../types";
import { confirmFor, useWinmod } from "../useWinmod";
import type { ComputerDetail } from "./types";

type Change = "enable" | "move" | "delete" | "reset";

const LAPS = { windows: "Stored (Windows LAPS)", legacy: "Stored (legacy LAPS)", none: "None stored" };
const when = (at: string | null) => (at ? formatDateTime(at) : "Never");

/** One computer account, read when it opens, with what may be done to it. */
export function ComputerDialog({
  deviceId,
  computer,
  canManage,
  onClose,
}: {
  deviceId: string;
  computer: ComputerRow;
  canManage: boolean;
  onClose: (changed: boolean) => void;
}) {
  const run = useWinmod(deviceId);
  const [detail, setDetail] = useState<ComputerDetail | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [error, setError] = useState<unknown>(null);
  const [change, setChange] = useState<Change | null>(null);
  const [ou, setOu] = useState("");
  const [keys, setKeys] = useState(false);
  useEffect(() => {
    let live = true;
    run<ComputerDetail>("computer_get", { id: computer.id })
      .then((r) => {
        if (!live) return;
        if (r.ok && r.data) setDetail(r.data);
        else setProblem(r.failure?.message ?? "The controller did not answer.");
      })
      .catch((e: unknown) => live && setError(e));
    return () => {
      live = false;
    };
  }, [run, computer.id]);

  if (change && detail) {
    const act = (name: string, params: Record<string, unknown> = {}) => run(name, { id: detail.id, ...params }, confirmFor(name, detail.id));
    const back = (changed: boolean) => (changed ? onClose(true) : setChange(null));
    if (change === "enable") {
      return (
        <ActionDialog open title={`Enable ${detail.name}`} description="The computer can sign in to the domain again." verb="Enable" confirmWord={detail.sam}
          submit={() => act("computer_enable")} done={() => <Done>The computer account was enabled.</Done>} onClose={back} />
      );
    }
    if (change === "move") {
      return (
        <ActionDialog open title={`Move ${detail.name}`} description="Group Policy of the new place applies to the computer." verb="Move" ready={ou !== "" && ou !== detail.ou}
          submit={() => act("computer_move", { targetOu: ou })} done={() => <Done>The computer account was moved.</Done>} onClose={back}>
          <OuPicker deviceId={deviceId} value={ou} onChange={setOu} />
        </ActionDialog>
      );
    }
    if (change === "reset") {
      return (
        <ActionDialog open title={`Reset the account of ${detail.name}`} verb="Reset account" danger confirmWord={detail.sam}
          description="The computer loses its trust with the domain: nobody can sign in to it with a domain account until it joins the domain again, or its trust is repaired on the computer."
          submit={() => act("computer_reset")} done={() => <Done>The account was reset. Repair the trust on the computer, or join it to the domain again.</Done>} onClose={back} />
      );
    }
    return (
      <ActionDialog open title={`Delete ${detail.name}`} verb="Delete" danger confirmWord={detail.sam} ready={detail.recoveryKeys === 0 || keys}
        description="The computer is removed from the domain's directory. It has to join again to be used in the domain."
        submit={() => act("computer_delete", keys ? { deleteRecoveryKeys: true } : {})} done={() => <Done>The computer account was deleted.</Done>} onClose={back}>
        {detail.recoveryKeys > 0 && (
          <label className="flex items-start gap-2 text-sm">
            <input type="checkbox" checked={keys} onChange={(e) => setKeys(e.target.checked)} />
            Also delete the {detail.recoveryKeys} BitLocker recovery {detail.recoveryKeys === 1 ? "key" : "keys"} stored with it. An encrypted drive can then no longer be unlocked with it.
          </label>
        )}
      </ActionDialog>
    );
  }

  const may = canManage && detail !== null && detail.refusal === "";
  return (
    <Dialog
      open
      onClose={() => onClose(false)}
      title={computer.name}
      size="lg"
      footer={
        <>
          {may && !detail.enabled && <Button onClick={() => setChange("enable")}>Enable</Button>}
          {may && <Button onClick={() => setChange("move")}>Move</Button>}
          {may && <Button onClick={() => setChange("reset")}>Reset account</Button>}
          {may && (
            <Button variant="danger" onClick={() => setChange("delete")}>
              Delete
            </Button>
          )}
          <Button onClick={() => onClose(false)}>Close</Button>
        </>
      }
    >
      <InlineError error={error} />
      {problem && <Alert tone="warn">{problem}</Alert>}
      {!detail && !problem && !error && <p className="text-sm text-muted">Reading the computer account…</p>}
      {detail && (
        <div className="flex flex-col gap-3">
          {detail.refusal && <Alert tone="info">This computer is only shown: {detail.refusal}.</Alert>}
          <KeyValueList
            items={[
              ["Name", detail.dnsName || detail.name],
              ["Operating system", [detail.os, detail.osVersion].filter(Boolean).join(" ") || "Not reported"],
              ["Organizational unit", <span key="ou" className="font-mono text-xs break-all">{detail.ou}</span>],
              ["State", detail.enabled ? "Enabled" : "Disabled"],
              ["Last signed in (to about two weeks)", when(detail.lastLogonApproxAt)],
              ["Computer password last changed", when(detail.passwordLastSetAt)],
              ["Created", detail.createdAt ? formatDateTime(detail.createdAt) : "Not reported"],
              ["Description", detail.description || "None"],
              ["Managed by", detail.managedBy || "Nobody"],
              ["Local administrator password (LAPS)", LAPS[detail.laps]],
              ["BitLocker recovery keys", String(detail.recoveryKeys)],
            ]}
          />
        </div>
      )}
    </Dialog>
  );
}
