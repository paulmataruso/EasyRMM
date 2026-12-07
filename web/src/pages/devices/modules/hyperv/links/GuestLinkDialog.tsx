import { useState } from "react";
import { Link } from "react-router";
import { Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Badge, Button, InlineError, Spinner } from "../../../../../components/ui";
import { evidenceText, useDecide, useHostGuests, type GuestLink } from "./links";

/** What the dialog needs to name a VM: the host and the VM, not a whole device record, so the guest's own page can open it too. */
export interface GuestLinkTarget {
  hostId: string;
  hostName: string;
  vmId: string;
  vmName: string;
}

/**
 * "EasyRMM device": the answer to a proposal for one VM (ADR-0099 section 7). The server only proposes. Link, Not this device
 * and Unlink are a person's choices, and the choice is kept so the same computer is not proposed again.
 */
export function GuestLinkDialog({ target, onClose }: { target: GuestLinkTarget; onClose: () => void }) {
  const guests = useHostGuests(target.hostId);
  const row = guests.data?.items.find((l) => l.vmId === target.vmId) ?? null;
  return (
    <Dialog open onClose={onClose} title={`EasyRMM device of ${target.vmName}`} description={`Virtual machine on ${target.hostName}`} size="md">
      {guests.isPending ? (
        <Spinner />
      ) : guests.isError ? (
        <InlineError error={guests.error} />
      ) : !row ? (
        <Alert tone="info">This virtual machine is not known yet. The host reports its machines every few minutes.</Alert>
      ) : (
        <Body target={target} row={row} onClose={onClose} />
      )}
    </Dialog>
  );
}

function Body({ target, row, onClose }: { target: GuestLinkTarget; row: GuestLink; onClose: () => void }) {
  const toast = useToast();
  const [picked, setPicked] = useState<string | null>(null);
  const decide = useDecide(() => undefined);
  const choice = picked ?? row.candidates[0]?.id ?? null;
  const run = (decision: "link" | "refuse" | "unlink", guestDeviceId: string | undefined, done: string) =>
    decide.mutate({ hostId: target.hostId, vmId: target.vmId, decision, guestDeviceId }, { onSuccess: () => { toast.success(done); onClose(); } });

  if (row.linkState === "linked" && row.guest) {
    return (
      <div className="flex flex-col gap-3">
        <p className="text-sm">
          This virtual machine is the EasyRMM computer{" "}
          <Link to={`/devices/${row.guest.id}`} className="font-medium text-accent hover:underline">{row.guest.name}</Link>.
          {row.basis === "install_token_unconfirmed" && " It was linked when EasyRMM installed its agent, and its serial number and adapters have not been matched yet."}
        </p>
        <p className="text-sm text-muted">Console and remote desktop through the host also check your rights on that computer. If you unlink, that computer is not proposed for this machine again.</p>
        <InlineError error={decide.error} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose} disabled={decide.isPending}>Close</Button>
          <Button variant="danger" loading={decide.isPending} onClick={() => run("unlink", undefined, "Unlinked.")}>Unlink</Button>
        </div>
      </div>
    );
  }
  if (row.linkState === "proposed" && row.candidates.length > 0) {
    return (
      <div className="flex flex-col gap-3">
        <p className="text-sm">
          {row.candidates.length === 1 ? "This computer looks like this virtual machine." : "These computers look like this virtual machine. Choose the right one."} EasyRMM never links by itself: it is your decision.
        </p>
        <fieldset className="flex flex-col gap-2">
          <legend className="sr-only">Computers that look like this virtual machine</legend>
          {row.candidates.map((c) => (
            <label key={c.id} className="flex items-start gap-3 rounded-lg border border-line px-3 py-2 text-sm">
              <input type="radio" name="guest" className="mt-1" checked={choice === c.id} onChange={() => setPicked(c.id)} />
              <span>
                <span className="font-medium">{c.name}</span>
                <span className="block text-xs text-muted">{evidenceText(c.evidence)}</span>
              </span>
            </label>
          ))}
        </fieldset>
        <InlineError error={decide.error} />
        <div className="flex flex-wrap justify-end gap-2">
          <Button onClick={onClose} disabled={decide.isPending}>Not now</Button>
          <Button disabled={!choice || decide.isPending} onClick={() => choice && run("refuse", choice, "Kept. This computer will not be proposed again.")}>Not this device</Button>
          <Button variant="primary" disabled={!choice} loading={decide.isPending} onClick={() => choice && run("link", choice, "Linked.")}>Link</Button>
        </div>
      </div>
    );
  }
  return (
    <div className="flex flex-col gap-3">
      <p className="text-sm text-muted">
        {row.linkState === "refused"
          ? "You said the computers that look like this machine are not it. A new matching computer will be proposed."
          : "No EasyRMM computer of this organization has this machine's BIOS serial number or an adapter address. Once its agent is installed and reports, it is proposed here."}
      </p>
      <div className="flex justify-end"><Button onClick={onClose}>Close</Button></div>
    </div>
  );
}

/** The link's state as a badge, for a list. */
export function LinkBadge({ link }: { link: Pick<GuestLink, "linkState" | "guest" | "candidates"> }) {
  if (link.linkState === "linked" && link.guest) return <Badge tone="ok">{link.guest.name}</Badge>;
  if (link.linkState === "proposed") return <Badge tone="info">{link.candidates.length > 1 ? `${link.candidates.length} proposed` : "Proposed"}</Badge>;
  return <span className="text-muted">—</span>;
}
