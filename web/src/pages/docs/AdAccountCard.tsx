// The Active Directory account of an organization or a site (ADR-0125): set, replaced and removed here, each with a
// second factor, and used by EasyRMM where a job needs a domain user. The password field only writes.

import { useState, type FormEvent } from "react";
import { Copy, Eye, Network } from "lucide-react";
import { api, request } from "../../api/client";
import type { AdAccount, AdAccountCardData } from "../../api/adAccount";
import { useApi, useApiMutation } from "../../api/hooks";
import type { WinmodResult } from "../../api/types";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { KeystoreNotice } from "../../components/keystore/KeystoreNotice";
import { RevealSecretDialog } from "../../components/keystore/RevealSecretDialog";
import { useToast } from "../../components/Toast";
import { Alert, Button, Card, EmptyState, ErrorState, InlineError, KeyValueList, Spinner, TextField } from "../../components/ui";
import { formatDateTime } from "../../lib/format";

const FINISHED = new Set(["succeeded", "failed", "timed_out", "canceled", "expired", "lost"]);

export function AdAccountCard({ subject, id, organizationId }: { subject: "organization" | "site"; id: string; organizationId: string }) {
  const params = { subject: `${subject}:${id}` };
  const card = useApi<AdAccountCardData>("/ad-account", params, { refetchOnWindowFocus: false });
  const [editing, setEditing] = useState(false);
  const [removing, setRemoving] = useState(false);
  const [reading, setReading] = useState<"reveal" | "copy" | null>(null);
  const toast = useToast();
  const remove = useApiMutation(() => request("DELETE", "/ad-account", { params }), {
    invalidate: ["/ad-account", "/credentials", "/devices", "/audit"],
    onSuccess: () => {
      toast.success("The Active Directory account was removed.");
      setRemoving(false);
    },
  });
  const data = card.data;
  const own = data?.own ?? null;
  const shown = own ?? data?.inherited ?? null;
  const place = subject === "site" ? "site" : "organization";
  return (
    <Card
      title="Active Directory"
      actions={
        data?.canManage && (
          <div className="flex gap-2">
            {own && (
              <Button size="sm" variant="danger-ghost" onClick={() => setRemoving(true)}>
                Remove
              </Button>
            )}
            <Button size="sm" variant={own ? "secondary" : "primary"} onClick={() => setEditing(true)}>
              {own ? "Replace" : subject === "site" && shown ? "Set one for this site" : "Set account"}
            </Button>
          </div>
        )
      }
    >
      <p className="mb-3 text-sm text-muted">
        A domain account that EasyRMM uses where a job needs one: changes made in a computer's Directory view, a Windows Backup to a network share, and installing the agent in a domain-joined Hyper-V machine. A site's account is used for that site's computers in place of the organization's.
      </p>
      <KeystoreNotice organizationId={organizationId} className="mb-3" />
      {card.isPending ? (
        <Spinner />
      ) : card.isError ? (
        <ErrorState error={card.error} onRetry={() => void card.refetch()} compact />
      ) : !shown ? (
        <EmptyState compact icon={<Network className="size-5" aria-hidden />} title="No Active Directory account">
          Until one is set, directory changes are made as the domain controller itself, and the other two ask for an account each time.
        </EmptyState>
      ) : (
        <div className="flex flex-col gap-3">
          {!own && <Alert tone="info">This site has no account of its own, so the organization's applies.</Alert>}
          <AccountFacts account={shown} place={own ? place : "organization"} />
          <div className="flex flex-wrap gap-2">
            {shown.canReveal && (
              <>
                <Button size="sm" icon={<Eye className="size-3.5" aria-hidden />} onClick={() => setReading("reveal")}>
                  Show password
                </Button>
                <Button size="sm" icon={<Copy className="size-3.5" aria-hidden />} onClick={() => setReading("copy")}>
                  Copy password
                </Button>
              </>
            )}
          </div>
          {data?.canTest && <TestAccount subject={params.subject} key={shown.id} />}
        </div>
      )}
      {editing && <AccountDialog subject={params.subject} current={own} onClose={() => setEditing(false)} />}
      {reading && shown && <RevealSecretDialog credential={{ id: shown.id, name: "Active Directory account" }} purpose={reading} onClose={() => setReading(null)} />}
      <ConfirmDialog
        open={removing}
        onClose={() => {
          setRemoving(false);
          remove.reset();
        }}
        onConfirm={() => remove.mutate()}
        title="Remove the Active Directory account"
        confirmLabel="Remove account"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        <p>
          Remove the stored account of this {place}? {subject === "site" ? "The organization's account applies again, if there is one." : "Directory changes are then made as the domain controller itself."} This needs your second factor.
        </p>
      </ConfirmDialog>
    </Card>
  );
}

function AccountFacts({ account, place }: { account: AdAccount; place: string }) {
  return (
    <KeyValueList
      narrow
      items={[
        ["Account", account.username || "Set (your role does not show the name)"],
        ["Set for", `The ${place}`],
        ["Password set", account.setAt ? `${formatDateTime(account.setAt)}${account.setBy ? ` by ${account.setBy}` : ""}` : "Not set"],
      ]}
    />
  );
}

function AccountDialog({ subject, current, onClose }: { subject: string; current: AdAccount | null; onClose: () => void }) {
  const toast = useToast();
  const [username, setUsername] = useState(current?.username ?? "");
  const [secret, setSecret] = useState("");
  const save = useApiMutation(() => request("PUT", "/ad-account", { params: { subject }, body: { username: username.trim(), secret } }), {
    invalidate: ["/ad-account", "/credentials", "/devices", "/audit"],
    onSuccess: () => {
      toast.success("The Active Directory account was saved.");
      setSecret("");
      onClose();
    },
  });
  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate();
  };
  return (
    <Dialog
      open
      onClose={onClose}
      title={current ? "Replace the Active Directory account" : "Set the Active Directory account"}
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" type="submit" form="ad-account-form" loading={save.isPending} disabled={username.trim() === "" || secret === ""}>
            Save
          </Button>
        </>
      }
    >
      <form id="ad-account-form" onSubmit={submit} className="flex flex-col gap-3" autoComplete="off">
        <TextField label="User name" hint="With its domain: DOMAIN\user or user@domain.example." value={username} onChange={(e) => setUsername(e.target.value)} maxLength={169} autoComplete="off" spellCheck={false} required />
        <TextField label="Password" type="password" hint="Sealed in the keystore. It is not shown here again." value={secret} onChange={(e) => setSecret(e.target.value)} maxLength={256} autoComplete="new-password" required />
        <p className="text-xs text-muted">Give it only the rights the work needs, such as a delegated account. Saving asks for your second factor.</p>
        <InlineError error={save.error} fields={["username", "secret"]} />
      </form>
    </Dialog>
  );
}

/** Has a domain controller sign in as the account, and says what it answered. */
function TestAccount({ subject }: { subject: string }) {
  const start = useApiMutation(() => api.post<{ runId: string; controller: string }>(`/ad-account/test?subject=${subject}`, {}));
  const runId = start.data?.runId ?? null;
  const run = useApi<WinmodResult>(runId ? `/winmod/runs/${runId}` : null, undefined, {
    refetchInterval: (d) => (d && (d.ok !== undefined || FINISHED.has(d.status)) ? false : 2_000),
    refetchOnWindowFocus: false,
  });
  const r = run.data;
  const running = start.isPending || (runId !== null && !run.isError && (!r || (r.ok === undefined && !FINISHED.has(r.status))));
  const controller = start.data?.controller;
  return (
    <div className="flex flex-col gap-2 border-t border-line pt-3">
      <div>
        <Button size="sm" onClick={() => start.mutate()} loading={running}>
          Test on a domain controller
        </Button>
      </div>
      {running && controller && <p className="text-xs text-muted">Asking {controller}…</p>}
      <InlineError error={start.error ?? run.error} />
      {!running && r?.ok === true && <Alert tone="ok">{controller} accepted this user name and password.</Alert>}
      {!running && r && r.ok !== true && (
        <Alert tone="warn" title="The test did not pass">
          {r.failure?.message ?? r.error ?? "The controller did not answer."}
        </Alert>
      )}
    </div>
  );
}
