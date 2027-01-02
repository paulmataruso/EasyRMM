import { useEffect, useRef, useState, type FormEvent } from "react";
import { useQueries, useQueryClient } from "@tanstack/react-query";
import { Link, useNavigate } from "react-router";
import { Check, Copy, ExternalLink, LifeBuoy, MonitorUp, Plus, X } from "lucide-react";
import { api, fieldError, type QueryParams } from "../../api/client";
import { keyFor, pathKey, useApi, useApiMutation, useOrganizations } from "../../api/hooks";
import type { NewQuickAssistLink, Organization, QuickAssistLink, QuickAssistSession } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { Dialog } from "../../components/Dialog";
import { ScopeNote } from "../../components/ScopeNote";
import { useToast } from "../../components/Toast";
import { Button, buttonClasses, Card, EmptyState, ErrorState, Field, InlineError, PageHeader, SelectField, Spinner, Tabs, TableWrap, TextField } from "../../components/ui";
import { formatDateTime, formatRelative, plural } from "../../lib/format";
import { useUrlState } from "../../lib/urlState";
import { directScreenPath, openDirectScreenTab, openDirectScreenWindow } from "./screenWindow";
import { LinkEngineSelect, OrgEngineCard } from "./engines";
import { CLEANUP_TEXT, SessionDetail, UAC_NOTE } from "./SessionDetail";
import { useSessionStream } from "./useSessionStream";

type View = "requests" | "active" | "links" | "ended";
const VIEWS: View[] = ["requests", "active", "links", "ended"];

const END_REASON: Record<string, string> = {
  technician: "Ended by the technician",
  user: "Ended by the user",
  not_accepted: "Not accepted in time",
  declined: "Declined",
  code_failed: "The code was typed wrong three times",
  evicted: "Made room for a newer request",
  link_revoked: "The link was revoked",
  max_length: "Reached its maximum length",
  idle: "Ended after being idle",
  lost: "The computer stopped answering",
};

const ENGINE_NAME = { meshagent: "MeshAgent", direct: "Direct" } as const;

/** Which engine a session uses, why it is not the one chosen when it fell back, and how long its start took (ADR-0095). */
export function engineText(s: QuickAssistSession): string {
  if (!s.engine) return "";
  const accepted = s.steps?.["accepted"] ? new Date(s.steps["accepted"]).getTime() : null;
  const readyAt = s.steps?.[s.engine === "direct" ? "directFirstFrame" : "nodeOnline"];
  const ready = accepted !== null && readyAt ? ` ${s.engine === "direct" ? "First picture" : "Ready to control"} ${((new Date(readyAt).getTime() - accepted) / 1000).toFixed(1)} s after accept.` : "";
  return `. Engine: ${ENGINE_NAME[s.engine]}.${s.engineNote ? ` ${s.engineNote}. MeshAgent is used instead.` : ""}${ready}`;
}

/** An Extend button appears when a session is this close to its maximum length. */
export const EXTEND_WINDOW_MS = 15 * 60 * 1000;

const CLEANUP = CLEANUP_TEXT;

/**
 * Quick Assist (ADR-0080): links a technician gives a user, the requests waiting for the technician to accept by typing
 * the code the user reads out, the sessions running, and the ones that ended.
 */
export function QuickAssistPage() {
  const { can, canAt } = useAuth();
  const url = useUrlState();
  const orgs = useOrganizations();
  const requested = url.get("view");
  const view: View = VIEWS.includes(requested as View) ? (requested as View) : "requests";
  // The organizations whose Quick Assist the person may see. All of them unless one is chosen (ADR-0143 M11); an
  // installation with only one has nothing to choose.
  const list = (orgs.data?.items ?? []).filter((o) => canAt("quickassist.view", { organizationId: o.id }));
  const chosen = list.find((o) => o.id === url.get("organizationId"));
  const org = chosen?.id ?? (list.length === 1 ? (list[0]?.id ?? "") : "");
  const shown = org ? list.filter((o) => o.id === org) : list;
  const [made, setMade] = useState<NewQuickAssistLink | null>(null);

  return (
    <>
      <PageHeader
        title="Quick Assist"
        subtitle="Help a person whose computer is not enrolled: they open a link, read you a code, and you accept the request here. Nothing is installed, and the program removes itself when the session ends."
        actions={
          <>
            {list.length > 1 && (
              <SelectField label="Organization" value={org} onChange={(e) => url.set({ organizationId: e.target.value })}>
                <option value="">All organizations</option>
                {list.map((o) => (
                  <option key={o.id} value={o.id}>
                    {o.name}
                  </option>
                ))}
              </SelectField>
            )}
            {org ? (
              <NewLinkButtons org={org} onMade={setMade} />
            ) : (
              list.length > 1 &&
              can("quickassist.link.create") && (
                <Button disabled title="Choose an organization first">
                  <Plus className="size-4" aria-hidden /> New link
                </Button>
              )
            )}
          </>
        }
      />
      {made && <MadeDialog made={made} onClose={() => setMade(null)} />}
      {!can("quickassist.view") ? (
        <EmptyState title="Not available to your role" icon={<LifeBuoy className="size-8" aria-hidden />}>
          Quick Assist needs the permission to view it.
        </EmptyState>
      ) : (
        <>
          <PublicRequests />
          {orgs.isLoading ? (
            <Spinner />
          ) : list.length === 0 ? (
            <EmptyState title="No organization yet" icon={<LifeBuoy className="size-8" aria-hidden />}>
              Quick Assist links belong to an organization. Add one first.
            </EmptyState>
          ) : (
            <>
              <Tabs
                active={view}
                onChange={(v) => url.go({ view: v === "requests" ? null : v })}
                tabs={[
                  { id: "requests", label: "Requests" },
                  { id: "active", label: "Active" },
                  { id: "links", label: "Links" },
                  { id: "ended", label: "Ended" },
                ]}
              />
              {!org && <ScopeNote>Showing every organization. Choose one to make a link or to set its default remote engine.</ScopeNote>}
              {view === "links" ? <Links orgs={shown} many={!org} /> : <Sessions orgs={shown} many={!org} view={view} />}
            </>
          )}
        </>
      )}
    </>
  );
}

/** The break-fix caller's self-reported name (first and last), or "" when the session is not from the public page. */
export function requesterName(s: QuickAssistSession): string {
  return s.requester ? `${s.requester.first} ${s.requester.last}`.trim() : "";
}

/** The requester's name, with the computer, for a public-page session (ADR-0145: first and last name only). */
function RequesterCell({ s }: { s: QuickAssistSession }) {
  const name = requesterName(s);
  return (
    <td className="px-4 py-2">
      {name && <div className="font-medium">{name}</div>}
      <div className={name ? "text-xs text-muted" : "font-medium"}>{s.deviceName || "Unknown computer"}</div>
    </td>
  );
}

/**
 * Requests from the public Instant Support page (ADR-0080). They belong to no organization, so the normal per-organization
 * list cannot hold them: any technician who may use Quick Assist sees them here, accepts by typing the code, and keeps
 * working with the computer from this group until they choose to assign it to an organization. The group hides itself
 * when there are none, while it loads, and when the reader has no rights to it.
 */
function PublicRequests() {
  const { can, session } = useAuth();
  const toast = useToast();
  const q = useApi<{ sessions: QuickAssistSession[] }>("/quickassist/requests", { state: "requested,active" }, { refetchInterval: 5_000 });
  const inval = ["/quickassist"];
  const decline = useApiMutation((s: QuickAssistSession) => api.post(`/quickassist/sessions/${s.id}/decline`), { invalidate: inval, onSuccess: () => toast.success("Request declined.") });
  const end = useApiMutation((s: QuickAssistSession) => api.post(`/quickassist/sessions/${s.id}/end`), { invalidate: inval, onSuccess: () => toast.success("Session ended. The program is removing itself.") });
  const takeover = useApiMutation((s: QuickAssistSession) => api.post(`/quickassist/sessions/${s.id}/takeover`), { invalidate: inval, onSuccess: () => toast.success("You hold this session now.") });
  const install = useApiMutation((s: QuickAssistSession) => api.post(`/quickassist/sessions/${s.id}/install`), {
    invalidate: inval,
    onSuccess: () => toast.success("Asked. The user is shown a question on their screen and nothing is installed unless they agree."),
  });
  const extend = useApiMutation((s: QuickAssistSession) => api.post(`/quickassist/sessions/${s.id}/extend`), { invalidate: inval, onSuccess: () => toast.success("Session extended.") });
  const [accepting, setAccepting] = useState<QuickAssistSession | null>(null);
  const [detail, setDetail] = useState<string | null>(null);
  const openScreen = useOpenDirectScreen();

  // A 403 (no rights to the public queue) or any error hides the group rather than breaking the page.
  if (q.isPending || q.isError) return null;
  const rows = q.data.sessions ?? [];
  if (rows.length === 0) return null;
  const detailRow = rows.find((r) => r.id === detail);
  const nearEnd = (s: QuickAssistSession) => new Date(s.expiresAt).getTime() - Date.now() <= EXTEND_WINDOW_MS;

  return (
    <div className="mb-5" aria-label="Instant Support requests">
      <Card padded={false} title={`${plural(rows.length, "request")} from the public support page`}>
        <p className="border-b border-line px-4 py-2 text-sm text-muted">
          These came from your Instant Support page and belong to no organization. Accept one to start, then open the computer and assign it to an organization when you are ready.
        </p>
        <TableWrap>
          <table className="w-full text-sm">
            <thead>
              <tr className="text-left text-xs text-muted">
                <th className="px-4 py-2">Person and computer</th>
                <th className="px-4 py-2">Asked</th>
                <th className="px-4 py-2">Details</th>
                <th className="px-4 py-2" />
              </tr>
            </thead>
            <tbody>
              {rows.map((s) => (
                <tr key={s.id} className="border-t border-line">
                  <RequesterCell s={s} />
                  <td className="px-4 py-2" title={formatDateTime(s.requestedAt)}>
                    {formatRelative(s.requestedAt)}
                  </td>
                  <td className="px-4 py-2 text-muted">
                    {s.state === "requested" ? (
                      s.elevated ? "Full access" : "Not elevated: screen and inventory only"
                    ) : (
                      <>
                        {s.elevated ? "Full access" : "Not elevated: screen and inventory only"}
                        {s.disconnected ? ". Disconnected." : ""}
                        {s.meshDisconnected ? ". Remote tools disconnected." : ""}
                        {s.engine === "meshagent" && !s.meshDisconnected ? (s.steps?.["nodeOnline"] ? ". Remote control is ready." : ". Getting remote control ready.") : ""}
                        {engineText(s)}
                        {s.acceptedBy && s.acceptedBy === session?.user.id ? ". You hold it." : s.acceptedBy ? ". Held by another technician." : ""}
                      </>
                    )}
                  </td>
                  <td className="px-4 py-2 text-right whitespace-nowrap">
                    {s.state === "requested" ? (
                      can("quickassist.session") && (
                        <>
                          <Button size="sm" onClick={() => setAccepting(s)}>
                            <Check className="size-4" aria-hidden /> Accept
                          </Button>{" "}
                          <Button size="sm" variant="secondary" onClick={() => decline.mutate(s)}>
                            <X className="size-4" aria-hidden /> Decline
                          </Button>
                        </>
                      )
                    ) : (
                      <>
                        <Button size="sm" variant="secondary" onClick={() => setDetail(s.id)}>
                          Details
                        </Button>{" "}
                        {s.engine === "direct" && can("quickassist.session") && <ViewScreenButtons session={s} />}
                        {s.engine !== "direct" && s.acceptedBy === session?.user.id && can("device.remote_desktop") && <ConnectButton session={s} />}
                        {s.deviceId && (
                          <Link className="mr-2 text-accent hover:underline" to={`/devices/${s.deviceId}`}>
                            Open
                          </Link>
                        )}
                        {s.acceptedBy !== session?.user.id && can("quickassist.session.takeover") && (
                          <Button size="sm" variant="secondary" onClick={() => takeover.mutate(s)}>
                            Take over
                          </Button>
                        )}{" "}
                        {can("quickassist.install") && s.elevated && (
                          <>
                            <Button size="sm" variant="secondary" onClick={() => install.mutate(s)}>
                              Install agent
                            </Button>{" "}
                          </>
                        )}
                        {can("quickassist.session") && (s.extended || nearEnd(s)) && (
                          <>
                            <Button
                              size="sm"
                              variant="secondary"
                              disabled={s.extended || extend.isPending}
                              title={s.extended ? "This session was extended once already." : `Ends ${formatRelative(s.expiresAt)}. Add more time, once.`}
                              onClick={() => extend.mutate(s)}
                            >
                              {s.extended ? "Extended" : "Extend"}
                            </Button>{" "}
                          </>
                        )}
                        {can("quickassist.session") && (
                          <Button size="sm" variant="danger" onClick={() => end.mutate(s)}>
                            End session
                          </Button>
                        )}
                      </>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      </Card>
      {accepting && <AcceptControl session={accepting} onClose={() => setAccepting(null)} onAccepted={openScreen} />}
      {detailRow && <SessionDetail session={detailRow} onClose={() => setDetail(null)} />}
    </div>
  );
}

/**
 * One organization's answer for each organization on show, together. Any that fails fails the whole list, so that a
 * part of it is never shown as all of it.
 */
function useEachOrganization<T>(orgs: Organization[], path: (id: string) => string, params: QueryParams | undefined, refetchInterval: number | false) {
  const results = useQueries({
    queries: orgs.map((o) => ({
      queryKey: keyFor(path(o.id), params),
      queryFn: ({ signal }: { signal: AbortSignal }) => api.get<T>(path(o.id), params, signal),
      refetchInterval,
    })),
  });
  const failed = results.find((r) => r.isError);
  return {
    isLoading: results.some((r) => r.isPending),
    error: failed?.error ?? null,
    refetch: () => results.forEach((r) => void r.refetch()),
    answers: results.flatMap((r, i) => (r.data !== undefined && orgs[i] ? [{ org: orgs[i], data: r.data }] : [])),
  };
}

function Sessions({ orgs, many, view }: { orgs: Organization[]; many: boolean; view: Exclude<View, "links"> }) {
  const states = view === "requests" ? "requested" : view === "active" ? "active" : "declined,ended,lost";
  // With one organization a change is pushed at once, and the timer is a safety net while the push channel is up and the
  // only way while it is not. With all of them there is no channel each: the lists are read again when the count of
  // waiting requests changes, and on a slower timer.
  const live = useSessionStream(many ? "" : (orgs[0]?.id ?? ""));
  const q = useEachOrganization<{ sessions: QuickAssistSession[] }>(
    orgs,
    (id) => `/organizations/${id}/quickassist/sessions`,
    { state: states },
    many ? (view === "ended" ? 60_000 : 15_000) : live ? 20_000 : view === "ended" ? 30_000 : 3_000,
  );
  const client = useQueryClient();
  const waiting = useApi<{ waiting: number }>(many ? "/quickassist/waiting" : null, undefined, { refetchInterval: 5_000 }).data?.waiting;
  const seen = useRef(waiting);
  useEffect(() => {
    if (seen.current !== undefined && waiting !== seen.current) void client.invalidateQueries({ queryKey: pathKey("/organizations") });
    seen.current = waiting;
  }, [waiting, client]);
  const [accepting, setAccepting] = useState<QuickAssistSession | null>(null);
  const [detail, setDetail] = useState<string | null>(null);
  const openScreen = useOpenDirectScreen();
  const toast = useToast();
  const inval = ["/organizations", "/quickassist"];
  const decline = useApiMutation((s: QuickAssistSession) => api.post(`/quickassist/sessions/${s.id}/decline`), { invalidate: inval, onSuccess: () => toast.success("Request declined.") });
  const end = useApiMutation((s: QuickAssistSession) => api.post(`/quickassist/sessions/${s.id}/end`), { invalidate: inval, onSuccess: () => toast.success("Session ended. The program is removing itself.") });
  const takeover = useApiMutation((s: QuickAssistSession) => api.post(`/quickassist/sessions/${s.id}/takeover`), { invalidate: inval, onSuccess: () => toast.success("You hold this session now.") });
  const install = useApiMutation((s: QuickAssistSession) => api.post(`/quickassist/sessions/${s.id}/install`), {
    invalidate: inval,
    onSuccess: () => toast.success("Asked. The user is shown a question on their screen and nothing is installed unless they agree."),
  });
  const extend = useApiMutation((s: QuickAssistSession) => api.post(`/quickassist/sessions/${s.id}/extend`), { invalidate: inval, onSuccess: () => toast.success("Session extended.") });
  const { can, session } = useAuth();

  if (q.isLoading) return <Spinner />;
  if (q.error) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;
  const rows = q.answers.flatMap((a) => (a.data.sessions ?? []).map((s) => ({ ...s, organizationName: a.org.name })));
  if (many) rows.sort((a, b) => (b.endedAt ?? b.requestedAt).localeCompare(a.endedAt ?? a.requestedAt));
  const detailRow = rows.find((r) => r.id === detail);
  const nearEnd = (s: QuickAssistSession) => new Date(s.expiresAt).getTime() - Date.now() <= EXTEND_WINDOW_MS;
  if (rows.length === 0) {
    return (
      <EmptyState title={view === "requests" ? "No requests waiting" : view === "active" ? "No sessions running" : "Nothing has ended yet"} icon={<LifeBuoy className="size-8" aria-hidden />}>
        {view === "requests" ? "When a user opens a link and allows the session, it appears here within seconds." : "Sessions appear here while they last."}
      </EmptyState>
    );
  }
  return (
    <Card padded={false} title={plural(rows.length, view === "requests" ? "request" : "session")}>
      {view === "active" && (
        <p className="border-b border-line px-4 py-2 text-sm text-muted" data-testid="uac-note">
          {UAC_NOTE}
        </p>
      )}
      <TableWrap>
        <table className="w-full text-sm">
          <thead>
            <tr className="text-left text-xs text-muted">
              <th className="px-4 py-2">Computer</th>
              {many && <th className="px-4 py-2">Organization</th>}
              <th className="px-4 py-2">Link</th>
              <th className="px-4 py-2">{view === "ended" ? "Ended" : "Asked"}</th>
              <th className="px-4 py-2">Details</th>
              <th className="px-4 py-2" />
            </tr>
          </thead>
          <tbody>
            {rows.map((s) => (
              <tr key={s.id} className="border-t border-line">
                <td className="px-4 py-2 font-medium">{s.deviceName || "Unknown"}</td>
                {many && <td className="px-4 py-2">{s.organizationName}</td>}
                <td className="px-4 py-2">{s.linkName || "Unnamed link"}</td>
                <td className="px-4 py-2" title={formatDateTime(s.endedAt ?? s.requestedAt)}>
                  {formatRelative(s.endedAt ?? s.requestedAt)}
                </td>
                <td className="px-4 py-2 text-muted">
                  {view === "ended" ? (
                    <>
                      {END_REASON[s.endReason] ?? s.state}. {CLEANUP[s.cleanup]}.{engineText(s)}
                    </>
                  ) : (
                    <>
                      {s.elevated ? "Full access" : "Not elevated: screen and inventory only"}
                      {s.disconnected ? ". Disconnected." : ""}
                      {s.meshDisconnected ? ". Remote tools disconnected." : ""}
                      {view === "active" && s.engine === "meshagent" && !s.meshDisconnected ? (s.steps?.["nodeOnline"] ? ". Remote control is ready." : ". Getting remote control ready.") : ""}
                      {engineText(s)}
                      {s.acceptedBy && s.acceptedBy === session?.user.id ? ". You hold it." : s.acceptedBy ? ". Held by another technician." : ""}
                    </>
                  )}
                </td>
                <td className="px-4 py-2 text-right whitespace-nowrap">
                  {view === "requests" && can("quickassist.session") && (
                    <>
                      <Button size="sm" onClick={() => setAccepting(s)}>
                        <Check className="size-4" aria-hidden /> Accept
                      </Button>{" "}
                      <Button size="sm" variant="secondary" onClick={() => decline.mutate(s)}>
                        <X className="size-4" aria-hidden /> Decline
                      </Button>
                    </>
                  )}
                  {view !== "requests" && (
                    <>
                      <Button size="sm" variant="secondary" onClick={() => setDetail(s.id)}>
                        Details
                      </Button>{" "}
                    </>
                  )}
                  {view === "active" && (
                    <>
                      {s.engine === "direct" && can("quickassist.session") && <ViewScreenButtons session={s} />}
                      {s.engine !== "direct" && s.acceptedBy === session?.user.id && can("device.remote_desktop") && <ConnectButton session={s} />}
                      {s.deviceId && (
                        <Link className="mr-2 text-accent hover:underline" to={`/devices/${s.deviceId}`}>
                          Open
                        </Link>
                      )}
                      {s.acceptedBy !== session?.user.id && can("quickassist.session.takeover") && (
                        <Button size="sm" variant="secondary" onClick={() => takeover.mutate(s)}>
                          Take over
                        </Button>
                      )}{" "}
                      {can("quickassist.install") && s.elevated && (
                        <>
                          <Button size="sm" variant="secondary" onClick={() => install.mutate(s)}>
                            Install agent
                          </Button>{" "}
                        </>
                      )}
                      {can("quickassist.session") && (s.extended || nearEnd(s)) && (
                        <>
                          <Button
                            size="sm"
                            variant="secondary"
                            disabled={s.extended || extend.isPending}
                            title={s.extended ? "This session was extended once already." : `Ends ${formatRelative(s.expiresAt)}. Add more time, once.`}
                            onClick={() => extend.mutate(s)}
                          >
                            {s.extended ? "Extended" : "Extend"}
                          </Button>{" "}
                        </>
                      )}
                      <Button size="sm" variant="danger" onClick={() => end.mutate(s)}>
                        End session
                      </Button>
                    </>
                  )}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </TableWrap>
      {accepting && <AcceptControl session={accepting} onClose={() => setAccepting(null)} onAccepted={openScreen} />}
      {detailRow && <SessionDetail session={detailRow} onClose={() => setDetail(null)} />}
    </Card>
  );
}

/** Opens a Direct session's screen in its own window, falling back to opening it in place when the browser blocks the
 * pop-up (ADR-0145 B1); a no-op for a session that is not on the Direct engine. */
function useOpenDirectScreen(): (s: QuickAssistSession) => void {
  const navigate = useNavigate();
  const toast = useToast();
  return (s) => {
    if (s.engine !== "direct") return;
    if (!openDirectScreenWindow(s)) {
      toast.info("Your browser blocked the pop-up, so the screen opened here.");
      navigate(directScreenPath(s));
    }
  };
}

/**
 * The Direct engine's "View screen" action (ADR-0145 B1): a separate browser window by default, with a caret for a new
 * tab. If the browser blocks the pop-up the screen opens in place instead, so the technician is never stuck.
 */
function ViewScreenButtons({ session }: { session: QuickAssistSession }) {
  const navigate = useNavigate();
  const toast = useToast();
  return (
    <>
      <Button
        size="sm"
        onClick={() => {
          if (!openDirectScreenWindow(session)) {
            toast.info("Your browser blocked the pop-up, so the screen opened here.");
            navigate(directScreenPath(session));
          }
        }}
      >
        View screen
      </Button>
      <Button
        size="sm"
        variant="secondary"
        aria-label="Open the screen in a new tab"
        title="Open the screen in a new tab"
        onClick={() => {
          if (!openDirectScreenTab(session)) navigate(directScreenPath(session));
        }}
      >
        <ExternalLink className="size-4" aria-hidden />
      </Button>{" "}
    </>
  );
}

/**
 * Connect, the moment the computer is online for remote control (the list is pushed when it is): straight to the remote
 * desktop, with no wait on the device's page. The first time it is on the screen is the last step time of the start.
 */
function ConnectButton({ session }: { session: QuickAssistSession }) {
  const online = Boolean(session.steps?.["nodeOnline"]) && !session.meshDisconnected && Boolean(session.deviceId);
  const report = online && !session.steps?.["consoleReady"];
  useEffect(() => {
    // A measurement only: a failure changes nothing for the technician.
    if (report) void api.post(`/quickassist/sessions/${session.id}/ready-shown`).catch(() => undefined);
  }, [report, session.id]);
  if (!online) return null;
  return (
    <>
      <Link className={buttonClasses("primary", "sm")} to={`/devices/${session.deviceId}/remote/desktop`}>
        <MonitorUp className="size-4" aria-hidden /> Connect
      </Link>{" "}
    </>
  );
}

/** The caller's self-reported name, shown while accepting a public-page request (ADR-0145: first and last only). */
function RequesterBox({ session }: { session: QuickAssistSession }) {
  const name = requesterName(session);
  if (!name) return null;
  return (
    <div className="rounded-md border border-line bg-hover px-3 py-2 text-sm" data-testid="requester">
      <div className="font-medium">{name}</div>
      <div className="text-muted">They asked for support from your Instant Support page. Verify who they are on the phone before you accept.</div>
    </div>
  );
}

/** One request, accepted either way (ADR-0145 C): the caller reads a code they see (the default), or the technician
 * issues a code and reads it out (code-from-technician mode). */
function AcceptControl({ session, onClose, onAccepted }: { session: QuickAssistSession; onClose: () => void; onAccepted: (s: QuickAssistSession) => void }) {
  return session.codeFromTech ? <IssueCodeDialog session={session} onClose={onClose} /> : <AcceptDialog session={session} onClose={onClose} onAccepted={onAccepted} />;
}

/**
 * Code-from-technician mode (ADR-0145 C): the technician issues the six-digit code and reads it to the caller, who
 * types it into the runner. The server returns the code once, to this technician's console only; "Show a new code"
 * issues a fresh one. The request becomes active when the caller types the code in, which the list picks up.
 */
function IssueCodeDialog({ session, onClose }: { session: QuickAssistSession; onClose: () => void }) {
  const [code, setCode] = useState<string | null>(null);
  const issue = useApiMutation(() => api.post<QuickAssistSession & { code: string }>(`/quickassist/sessions/${session.id}/issue-code`), {
    invalidate: ["/organizations", "/quickassist"],
    onSuccess: (s) => setCode(s?.code ?? null),
  });
  return (
    <Dialog open onClose={onClose} title={`Accept ${session.deviceName || "this request"}`} description="Read this six-digit code to the caller on the phone. They type it into the support program to let you in.">
      <div className="space-y-3">
        <RequesterBox session={session} />
        {code === null ? (
          <p className="text-sm text-muted">Issue a code, then read it to the caller. Three wrong entries close the request.</p>
        ) : (
          <div className="rounded-md border border-line bg-hover px-3 py-3 text-center" role="status">
            <div className="text-xs text-muted">Read this code to the caller</div>
            <div className="mt-1 font-mono text-3xl font-bold tracking-widest" data-testid="issued-code">
              {code}
            </div>
            <div className="mt-1 text-xs text-muted">Waiting for them to type it into the support program…</div>
          </div>
        )}
        {issue.error && <InlineError error={issue.error} />}
        <div className="flex justify-end gap-2">
          <Button type="button" variant="secondary" onClick={onClose}>
            {code === null ? "Cancel" : "Close"}
          </Button>
          <Button type="button" onClick={() => issue.mutate()} disabled={issue.isPending}>
            {code === null ? "Issue a code" : "Show a new code"}
          </Button>
        </div>
      </div>
    </Dialog>
  );
}

/** The technician types the code the user reads out; the console never shows it. */
function AcceptDialog({ session, onClose, onAccepted }: { session: QuickAssistSession; onClose: () => void; onAccepted: (s: QuickAssistSession) => void }) {
  const [code, setCode] = useState("");
  const toast = useToast();
  const accept = useApiMutation((c: string) => api.post<QuickAssistSession>(`/quickassist/sessions/${session.id}/accept`, { code: c }), {
    invalidate: ["/organizations", "/quickassist"],
    onSuccess: (s) => {
      toast.success(`${session.deviceName || "The computer"} is in Active.`);
      onClose();
      if (s) onAccepted(s);
    },
  });
  const submit = (e: FormEvent) => {
    e.preventDefault();
    accept.mutate(code);
  };
  return (
    <Dialog open onClose={onClose} title={`Accept ${session.deviceName || "this request"}`} description="Ask the user for the six-digit code on their screen and type it here. Three wrong tries close the request.">
      <form onSubmit={submit} className="space-y-3">
        <RequesterBox session={session} />
        <Field label="Code from the user's screen" error={accept.error ? fieldError(accept.error, "code") ?? accept.error.message : null}>
          <input
            autoFocus
            inputMode="numeric"
            autoComplete="off"
            maxLength={6}
            aria-label="Code from the user's screen"
            className="w-40 rounded-md border border-line bg-surface px-3 py-2 font-mono text-lg tracking-widest"
            value={code}
            onChange={(e) => setCode(e.target.value.replace(/\D/g, ""))}
          />
        </Field>
        <div className="flex justify-end gap-2">
          <Button type="button" variant="secondary" onClick={onClose}>
            Cancel
          </Button>
          <Button type="submit" disabled={code.length !== 6 || accept.isPending}>
            Accept
          </Button>
        </div>
      </form>
    </Dialog>
  );
}

function Links({ orgs, many }: { orgs: Organization[]; many: boolean }) {
  const { can } = useAuth();
  const q = useEachOrganization<{ links: QuickAssistLink[] }>(orgs, (id) => `/organizations/${id}/quickassist/links`, undefined, false);
  const mode = useApi<{ mode: "own_test" | "open" }>("/quickassist/settings");
  const toast = useToast();
  const inval = ["/organizations", "/quickassist"];
  const revoke = useApiMutation((l: QuickAssistLink) => api.post(`/quickassist/links/${l.id}/revoke`), { invalidate: inval, onSuccess: () => toast.success("Link revoked.") });
  const pause = useApiMutation((l: QuickAssistLink) => api.post(`/quickassist/links/${l.id}/pause`, { paused: !l.paused }), { invalidate: inval });
  if (q.isLoading) return <Spinner />;
  if (q.error) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;
  const links = q.answers.flatMap((a) => (a.data.links ?? []).map((l) => ({ ...l, organizationName: a.org.name })));
  if (many) links.sort((a, b) => b.createdAt.localeCompare(a.createdAt));
  return (
    <>
      {!many && orgs[0] && (
        <div className="mb-3">
          <OrgEngineCard org={orgs[0].id} />
        </div>
      )}
      {mode.data?.mode === "own_test" && (
        <p className="mb-3 rounded-md bg-hover px-3 py-2 text-sm text-muted">
          Until the program is signed, only one-time test links can be made, and only the person who made a link can accept a session from it.
        </p>
      )}
      <Card
        padded={false}
        title={plural(links.length, "link")}
      >
        {links.length === 0 ? (
          <EmptyState title="No links yet" icon={<LifeBuoy className="size-8" aria-hidden />} compact>
            {many ? "Choose an organization above, then make a one-time link and send it to the user." : "Make a one-time link with New link above, send it to the user, and stay on the phone."}
          </EmptyState>
        ) : (
          <TableWrap>
            <table className="w-full text-sm">
              <thead>
                <tr className="text-left text-xs text-muted">
                  <th className="px-4 py-2">Name</th>
                  {many && <th className="px-4 py-2">Organization</th>}
                  <th className="px-4 py-2">Kind</th>
                  <th className="px-4 py-2">State</th>
                  <th className="px-4 py-2">Made</th>
                  <th className="px-4 py-2" />
                </tr>
              </thead>
              <tbody>
                {links.map((l) => (
                  <tr key={l.id} className="border-t border-line">
                    <td className="px-4 py-2 font-medium">{l.name || "Unnamed link"}</td>
                    {many && <td className="px-4 py-2">{l.organizationName}</td>}
                    <td className="px-4 py-2">{l.kind === "one_time" ? "One-time" : "Permanent"}{l.test ? " (test)" : ""}</td>
                    <td className="px-4 py-2">
                      {l.paused ? "Paused" : l.state === "active" ? "Active" : l.state === "used" ? "Used" : l.state === "expired" ? "Expired" : "Revoked"}
                      {l.stale && l.state === "active" && (
                        <span className="ml-2 rounded-full bg-hover px-2 py-0.5 text-xs text-muted" title="Not used for 90 days. It is revoked if it stays unused for 180.">
                          Stale
                        </span>
                      )}
                    </td>
                    <td className="px-4 py-2" title={formatDateTime(l.createdAt)}>
                      {formatRelative(l.createdAt)}
                    </td>
                    <td className="px-4 py-2 text-right whitespace-nowrap">
                      {l.kind === "permanent" && l.state === "active" && can("quickassist.link.permanent") && (
                        <Button size="sm" variant="secondary" onClick={() => pause.mutate(l)}>
                          {l.paused ? "Resume" : "Pause"}
                        </Button>
                      )}{" "}
                      {(l.state === "active" || l.state === "used") && (
                        <Button size="sm" variant="secondary" onClick={() => revoke.mutate(l)}>
                          Revoke
                        </Button>
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
    </>
  );
}

/**
 * One click makes a link (no name asked for: the server names it) and shows it. A permanent link, only while the link
 * mode is open and for those who may make one, has its own button; the server asks for the second factor.
 */
function NewLinkButtons({ org, onMade }: { org: string; onMade: (m: NewQuickAssistLink) => void }) {
  const { can } = useAuth();
  const mode = useApi<{ mode: "own_test" | "open" }>("/quickassist/settings");
  const [engine, setEngine] = useState("");
  const make = useApiMutation((kind: "one_time" | "permanent") => api.post<NewQuickAssistLink>(`/organizations/${org}/quickassist/links`, { kind, ...(engine ? { engine } : {}) }), {
    invalidate: ["/quickassist", "/organizations"],
    onSuccess: onMade,
  });
  const toast = useToast();
  useEffect(() => {
    if (make.error) toast.error(make.error instanceof Error ? make.error.message : "The link could not be made.");
  }, [make.error]); // eslint-disable-line react-hooks/exhaustive-deps
  if (!can("quickassist.link.create")) return null;
  return (
    <>
      <LinkEngineSelect value={engine} onChange={setEngine} />
      <Button onClick={() => make.mutate("one_time")} disabled={make.isPending}>
        <Plus className="size-4" aria-hidden /> New link
      </Button>
      {mode.data?.mode === "open" && can("quickassist.link.permanent") && (
        <Button variant="secondary" onClick={() => make.mutate("permanent")} disabled={make.isPending}>
          New permanent link
        </Button>
      )}
    </>
  );
}

function MadeDialog({ made, onClose }: { made: NewQuickAssistLink; onClose: () => void }) {
  const [copied, setCopied] = useState(false);
  const full = `${window.location.origin}${made.path}`;
  useEffect(() => setCopied(false), [full]);
  return (
    <Dialog open onClose={onClose} title="Send this link to the user" description="It is shown once. Stay on the phone: they will read you a six-digit code." size="lg">
      <div className="space-y-3">
        <p className="text-sm text-muted">{made.link.expiresAt ? `Works once, until ${formatDateTime(made.link.expiresAt)}.` : "A permanent link: it does not expire."}</p>
        <input readOnly aria-label="Link" className="w-full rounded-md border border-line bg-surface px-3 py-2 font-mono text-sm" value={full} onFocus={(e) => e.currentTarget.select()} />
        <div className="flex justify-end gap-2">
          <Button
            variant="secondary"
            onClick={() => {
              void navigator.clipboard?.writeText(full).then(() => setCopied(true));
            }}
          >
            <Copy className="size-4" aria-hidden /> {copied ? "Copied" : "Copy"}
          </Button>
          <Button onClick={onClose}>Done</Button>
        </div>
      </div>
    </Dialog>
  );
}
