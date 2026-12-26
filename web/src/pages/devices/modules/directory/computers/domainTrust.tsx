import { useEffect, useState, type ReactNode } from "react";
import { Link2 } from "lucide-react";
import { adAccountName, SEALED_AD_TEXT, useAdAccountFor } from "../../../../../api/adAccount";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Button, InlineError, TextField } from "../../../../../components/ui";
import type { DeviceAction } from "../../../DeviceActions";
import { failureText, runWinmod, type WinmodOutcome } from "../../winmod";

interface Trust {
  domain: string;
  ok: boolean;
}

/** Offered on a Windows computer with an agent; the computer itself says whether it is a domain member. */
export function useDomainTrustAction(d: Device): { action: DeviceAction | null; dialog: ReactNode } {
  const { can } = useAuth();
  const [open, setOpen] = useState(false);
  if (d.platform !== "windows" || !d.agent || !can("ad.manage")) return { action: null, dialog: null };
  return {
    action: { id: "domain-trust", label: "Domain trust…", icon: <Link2 className="size-4" aria-hidden />, onSelect: () => setOpen(true) },
    dialog: open ? <DomainTrustDialog device={d} onClose={() => setOpen(false)} /> : null,
  };
}

/** What a finished run that gave no data says. */
function why(o: WinmodOutcome<unknown>): string {
  return o.failure ? failureText(o.failure) : (o.lost ?? "The computer did not answer.");
}

/** Tests the computer's trust with its domain when it opens, and repairs it when asked. */
export function DomainTrustDialog({ device: d, onClose }: { device: Device; onClose: () => void }) {
  const [trust, setTrust] = useState<Trust | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [error, setError] = useState<unknown>(null);
  const [typed, setTyped] = useState("");
  const [busy, setBusy] = useState(false);
  const [repaired, setRepaired] = useState(false);
  const account = useAdAccountFor(d.id);
  const ready = Boolean(account.data?.applies && account.data.ready);
  useEffect(() => {
    let live = true;
    runWinmod<Trust>(d.id, "domain_member.trust_test")
      .then((o) => {
        if (!live) return;
        if (o.data) setTrust(o.data);
        else setProblem(why(o));
      })
      .catch((e: unknown) => live && setError(e));
    return () => {
      live = false;
    };
  }, [d.id]);
  const repair = async () => {
    setBusy(true);
    setError(null);
    setProblem(null);
    try {
      const o = await runWinmod<Trust>(d.id, "domain_member.trust_repair", { computer: d.name }, `domain_member.trust_repair:${d.name}`);
      if (o.data) {
        setTrust(o.data);
        setRepaired(true);
      } else setProblem(why(o));
    } catch (e) {
      setError(e);
    } finally {
      setBusy(false);
    }
  };
  return (
    <Dialog
      open
      onClose={onClose}
      dismissible={!busy}
      title={`Domain trust of ${d.name}`}
      description="The computer's own password with its domain. When it no longer matches, nobody can sign in to the computer with a domain account."
      footer={
        <>
          <Button onClick={onClose} disabled={busy}>
            Close
          </Button>
          {trust && !repaired && (
            <Button variant="primary" onClick={() => void repair()} loading={busy} disabled={!ready || typed !== d.name}>
              Repair trust
            </Button>
          )}
        </>
      }
    >
      <div className="flex flex-col gap-3">
        {!trust && !problem && !error && <p className="text-sm text-muted">Testing the trust…</p>}
        {trust && repaired && <Alert tone="ok">The trust with {trust.domain} was repaired.</Alert>}
        {trust && !repaired && (
          <>
            <Alert tone={trust.ok ? "ok" : "warn"}>
              {trust.ok ? `The trust with ${trust.domain} is working.` : `The trust with ${trust.domain} is broken.`}
            </Alert>
            {account.data?.applies ? (
              <p className="text-sm text-muted">A repair signs in as {adAccountName(account.data)} and gives the computer a new password.</p>
            ) : (
              account.data && <Alert tone="warn">No Active Directory account is set for this computer. Set one on the organization&apos;s or the site&apos;s Credentials page.</Alert>
            )}
            {account.data?.applies && !account.data.ready && <Alert tone="warn">{SEALED_AD_TEXT}</Alert>}
            <TextField label={`Type ${d.name} to repair`} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
          </>
        )}
        <InlineError error={error} />
        {problem && <Alert tone="danger">{problem}</Alert>}
      </div>
    </Dialog>
  );
}
