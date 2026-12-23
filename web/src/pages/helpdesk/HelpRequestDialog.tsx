// One help request, as a card over the list (ADR-0121): what the person wrote, their screenshots, the history, and
// what can be done with it.
import { useState, type FormEvent } from "react";
import { MonitorPlay } from "lucide-react";
import { Link } from "react-router";
import { api, apiUrl } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { Alert, Button, ErrorState, InlineError, KeyValueList, Spinner, TextareaField } from "../../components/ui";
import { formatDateTime } from "../../lib/format";
import { eventText, StateBadge } from "./helpText";
import { useConnect } from "./useConnect";
import type { HelpRequestDetail } from "./types";

export const MAX_MESSAGE = 500;

export function HelpRequestDialog({ id, onClose }: { id: string; onClose: () => void }) {
  const q = useApi<HelpRequestDetail>(id ? `/help-requests/${encodeURIComponent(id)}` : null, undefined, {
    // A question to the person is answered within two minutes.
    refetchInterval: (data) => (data?.connect?.status === "waiting" ? 2_000 : 15_000),
  });
  const r = q.data;
  return (
    <Dialog
      open={id !== ""}
      onClose={onClose}
      size="lg"
      title={r ? `Help request ${r.reference}` : "Help request"}
      description={r ? `${r.user} on ${r.deviceName}` : undefined}
      footer={<Button onClick={onClose}>Close window</Button>}
    >
      {q.isPending ? <Spinner /> : q.isError ? <ErrorState error={q.error} onRetry={() => void q.refetch()} compact /> : <Detail key={q.data.id} request={q.data} />}
    </Dialog>
  );
}

function Detail({ request: r }: { request: HelpRequestDetail }) {
  const path = `/help-requests/${encodeURIComponent(r.id)}`;
  const invalidate = ["/help-requests"];
  const take = useApiMutation(() => api.post(`${path}/take`), { invalidate });
  const reopen = useApiMutation(() => api.post(`${path}/reopen`), { invalidate });
  const [closing, setClosing] = useState<string | null>(null);
  const [note, setNote] = useState("");
  const close = useApiMutation((message: string) => api.post(`${path}/close`, { message }), { invalidate, onSuccess: () => setClosing(null) });
  const addNote = useApiMutation((text: string) => api.post(`${path}/notes`, { note: text }), { invalidate, onSuccess: () => setNote("") });
  const connect = useConnect(r);

  return (
    <div className="flex flex-col gap-4">
      <p className="rounded-md border border-line bg-hover/40 p-3 text-sm break-words whitespace-pre-wrap">{r.text}</p>
      <KeyValueList
        items={[
          ["State", <StateBadge key="state" state={r.state} />],
          ["Person", r.user],
          [
            "Computer",
            <Link key="device" className="text-accent hover:underline" to={`/devices/${encodeURIComponent(r.deviceId)}`}>
              {r.deviceName}
            </Link>,
          ],
          ["Place", [r.organizationName, r.siteName].filter(Boolean).join(" · ")],
          ["Sent", formatDateTime(r.createdAt)],
          ["Assigned to", r.assigneeName || "Nobody"],
          ...(r.closingMessage ? ([["Message to the person", r.closingMessage]] as [string, string][]) : []),
        ]}
      />

      {(r.canSeeScreen || r.canManage) && (
        <div className="flex flex-wrap gap-2">
          {r.canSeeScreen && r.state !== "closed" && (
            <Button variant="primary" onClick={connect.ask} loading={connect.asking} disabled={connect.waiting}>
              <MonitorPlay className="size-4" aria-hidden /> Connect
            </Button>
          )}
          {r.canManage && r.state === "open" && (
            <Button onClick={() => take.mutate(undefined)} loading={take.isPending}>
              Take
            </Button>
          )}
          {r.canManage && r.state !== "closed" && <Button onClick={() => setClosing("")}>Close request</Button>}
          {r.canManage && r.state === "closed" && (
            <Button onClick={() => reopen.mutate(undefined)} loading={reopen.isPending}>
              Reopen
            </Button>
          )}
        </div>
      )}
      <InlineError error={take.error ?? reopen.error} />
      {connect.panel}

      <Screenshots request={r} />

      <section aria-label="History">
        <h3 className="mb-1 text-sm font-semibold">History</h3>
        <ul className="space-y-1 text-sm">
          {r.events.map((e, i) => (
            <li key={`${e.at}-${i}`}>
              <span className="text-muted">{formatDateTime(e.at)} · </span>
              {eventText(e.kind, e.actor)}
              {e.note && <span className="block break-words whitespace-pre-wrap">{e.note}</span>}
            </li>
          ))}
        </ul>
      </section>

      {r.canManage && (
        <form
          className="flex flex-col gap-2"
          onSubmit={(e: FormEvent) => {
            e.preventDefault();
            if (note.trim()) addNote.mutate(note);
          }}
        >
          <TextareaField label="Note" hint="Only your team sees notes." value={note} maxLength={2000} onChange={(e) => setNote(e.target.value)} rows={2} />
          <InlineError error={addNote.error} />
          <div>
            <Button type="submit" loading={addNote.isPending} disabled={!note.trim()}>
              Add note
            </Button>
          </div>
        </form>
      )}

      <ConfirmDialog
        open={closing !== null}
        onClose={() => setClosing(null)}
        onConfirm={() => close.mutate(closing ?? "")}
        title={`Close ${r.reference}`}
        confirmLabel="Close request"
        loading={close.isPending}
        error={close.error}
      >
        <TextareaField
          label="Message to the person (optional)"
          hint="They see this on their computer."
          value={closing ?? ""}
          maxLength={MAX_MESSAGE}
          onChange={(e) => setClosing(e.target.value)}
          rows={3}
        />
      </ConfirmDialog>
    </div>
  );
}

/** Pictures are loaded only when asked for: each view is recorded. */
function Screenshots({ request: r }: { request: HelpRequestDetail }) {
  const [shown, setShown] = useState<string[]>([]);
  const [confirm, setConfirm] = useState(false);
  const path = `/help-requests/${encodeURIComponent(r.id)}/screenshots`;
  const remove = useApiMutation(() => api.del(path), { invalidate: ["/help-requests"], onSuccess: () => setConfirm(false) });
  if (r.shots.length === 0) return null;
  return (
    <section aria-label="Screenshots">
      <h3 className="mb-1 text-sm font-semibold">Screenshots</h3>
      {!r.canSeeScreen ? (
        <p className="text-sm text-muted">Seeing screenshots needs permission to open a remote desktop on this computer.</p>
      ) : (
        <div className="flex flex-col gap-2">
          {r.shots.map((s, i) =>
            shown.includes(s.id) ? (
              <a key={s.id} href={apiUrl(`${path}/${s.id}`)} target="_blank" rel="noreferrer" title="Open at full size">
                <img
                  src={apiUrl(`${path}/${s.id}`)}
                  width={s.width}
                  height={s.height}
                  alt={`Screenshot ${i + 1} of ${r.shots.length}`}
                  className="h-auto max-w-full rounded-md border border-line"
                />
              </a>
            ) : (
              <div key={s.id}>
                <Button onClick={() => setShown((ids) => [...ids, s.id])}>Show screenshot {i + 1}</Button>
              </div>
            ),
          )}
          <div>
            <Button variant="danger" onClick={() => setConfirm(true)}>
              Delete screenshots
            </Button>
          </div>
        </div>
      )}
      <ConfirmDialog
        open={confirm}
        onClose={() => setConfirm(false)}
        onConfirm={() => remove.mutate(undefined)}
        title="Delete screenshots"
        confirmLabel="Delete"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        <Alert tone="warn">The pictures are removed now. Backups taken before this still hold them.</Alert>
      </ConfirmDialog>
    </section>
  );
}
