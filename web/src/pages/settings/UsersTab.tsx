import { useEffect, useRef, useState, type FormEvent } from "react";
import { Link, useNavigate } from "react-router";
import { ChevronRight, UserPlus, Users } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation, useList, usePrefetch } from "../../api/hooks";
import type { AuthOptions, InviteResult, User } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { CodeBlock, OneTimeNotice } from "../../components/Copy";
import { Dialog } from "../../components/Dialog";
import { OrganizationSelect, SearchInput } from "../../components/Filters";
import { describeAssignment, UserStatusBadge } from "../../components/StatusBadges";
import { useToast } from "../../components/Toast";
import { Button, EmptyState, ErrorState, InlineError, Spinner, TableWrap, TextField, Toolbar } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";
import { useRowKeys } from "../../lib/rowKeys";
import { useUrlState } from "../../lib/urlState";
import { AssignmentEditor, blankDraft, draftComplete, fromDraft, type DraftAssignment } from "./AssignmentEditor";
import { whyNotEmailed } from "./mailProblem";

/** The list of people. With `organizationId` it is that organization's People tab (ADR-0072): the same list, scope fixed. */
export function UsersTab({ organizationId: fixedOrganizationId }: { organizationId?: string } = {}) {
  const auth = useAuth();
  // On an organization's page, inviting is checked at that organization.
  const can = (p: "user.manage") => (fixedOrganizationId ? auth.canAt(p, { organizationId: fixedOrganizationId }) : auth.can(p));
  const url = useUrlState();
  const navigate = useNavigate();
  const prefetch = usePrefetch();
  const tableRef = useRef<HTMLDivElement>(null);
  const q = url.get("q");
  const organizationId = fixedOrganizationId ?? url.get("organizationId");
  const after = url.get("after");
  const list = useList<User>("/users", { q, organizationId, after, limit: 50 }, { keepPrevious: true });
  const inviting = url.get("invite") === "1";
  const filtered = Boolean(q || (organizationId && !fixedOrganizationId));
  // When nobody is here yet (no filter in play), the one "Invite user" lives in the empty state below, not the toolbar too.
  const noneYet = !list.isPending && !list.isError && list.items.length === 0 && !filtered;

  const warm = (id: string) => prefetch(`/users/${id}`);
  useRowKeys(tableRef, (link) => link.dataset.id && warm(link.dataset.id));

  return (
    <>
      <Toolbar>
        <SearchInput value={q} onChange={(v) => url.set({ q: v, after: null })} placeholder="Search by name or email" className="max-w-sm" />
        {!fixedOrganizationId && <OrganizationSelect value={organizationId} onChange={(v) => url.set({ organizationId: v, after: null })} />}
        <div className="flex-1" />
        {can("user.manage") && !noneYet && (
          <Button variant="primary" icon={<UserPlus className="size-4" aria-hidden />} onClick={() => url.set({ invite: "1" })}>
            Invite user
          </Button>
        )}
      </Toolbar>

      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : list.items.length === 0 ? (
        <EmptyState
          title={filtered ? "No users match these filters" : "No users to show"}
          icon={<Users className="size-8" aria-hidden />}
          action={
            !filtered && can("user.manage") && (
              <Button variant="primary" size="sm" icon={<UserPlus className="size-4" aria-hidden />} onClick={() => url.set({ invite: "1" })}>
                Invite user
              </Button>
            )
          }
        >
          {filtered ? "Try a different name, email or organization." : "Users appear here when they hold a role in an organization you can see."}
        </EmptyState>
      ) : (
        <>
          <TableWrap>
            <div ref={tableRef}>
              <table className="table-base">
                <thead>
                  <tr>
                    <th>User</th>
                    <th className="hidden md:table-cell">Roles</th>
                    <th>Status</th>
                    <th className="hidden sm:table-cell">Last sign-in</th>
                  </tr>
                </thead>
                <tbody>
                  {list.items.map((u) => (
                    <tr key={u.id} className="cursor-pointer align-top" onClick={() => navigate(`/users/${u.id}`)} onMouseEnter={() => warm(u.id)}>
                      <td>
                        <Link
                          to={`/users/${u.id}`}
                          className="font-medium hover:text-accent"
                          data-row-link
                          data-id={u.id}
                          onClick={(e) => e.stopPropagation()}
                          onFocus={() => warm(u.id)}
                        >
                          {u.displayName}
                        </Link>
                        {u.isSelf && <span className="ml-1.5 text-xs text-muted">(you)</span>}
                        <p className="text-xs text-muted">{u.email}</p>
                      </td>
                      <td className="hidden text-sm md:table-cell">
                        <ul>
                          {u.assignments.map((a, i) => (
                            <li key={i}>{describeAssignment(a)}</li>
                          ))}
                        </ul>
                        {u.hiddenAssignments > 0 && <p className="text-xs text-subtle">and {u.hiddenAssignments} outside your view</p>}
                      </td>
                      <td>
                        <UserStatusBadge user={u} />
                      </td>
                      <td className="hidden whitespace-nowrap text-muted sm:table-cell" title={u.lastLoginAt ? formatDateTime(u.lastLoginAt) : undefined}>
                        {formatRelative(u.lastLoginAt)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </TableWrap>
          <nav className="mt-3 flex items-center justify-between gap-2 text-sm text-muted" aria-label="Pagination">
            <span>
              Showing {list.items.length} user{list.items.length === 1 ? "" : "s"}
              {after ? " (later page)" : ""}
            </span>
            <div className="flex items-center gap-1">
              {after && (
                <Button size="sm" variant="ghost" onClick={() => url.set({ after: null })}>
                  First page
                </Button>
              )}
              {list.next && (
                <Button size="sm" variant="ghost" onClick={() => url.set({ after: list.next })}>
                  Next page
                  <ChevronRight className="size-4" aria-hidden />
                </Button>
              )}
            </div>
          </nav>
        </>
      )}

      <InviteDialog open={inviting && can("user.manage")} onClose={() => url.set({ invite: null })} defaultOrganizationId={organizationId} />
    </>
  );
}

function InviteDialog({ open, onClose, defaultOrganizationId }: { open: boolean; onClose: () => void; defaultOrganizationId: string }) {
  const toast = useToast();
  const navigate = useNavigate();
  const [email, setEmail] = useState("");
  const [displayName, setDisplayName] = useState("");
  const [drafts, setDrafts] = useState<DraftAssignment[]>([blankDraft()]);
  const [result, setResult] = useState<InviteResult | null>(null);
  // The server sends mail only with a mail server set up: the same fact that decides whether password reset is offered.
  const options = useApi<AuthOptions>("/auth/options", undefined, { staleTime: 300_000 });
  const mailReady = options.data?.passwordResetAvailable === true;

  const invite = useApiMutation(
    () => api.post<InviteResult>("/users", { email: email.trim(), displayName: displayName.trim(), assignments: drafts.map(fromDraft) }),
    {
      invalidate: ["/users", "/audit"],
      onSuccess: (res) => {
        if (res.emailed) {
          toast.success(`Invitation emailed to ${email.trim()}.`);
          close();
        } else {
          setResult(res);
        }
      },
    },
  );

  useEffect(() => {
    if (!open) return;
    setEmail("");
    setDisplayName("");
    setDrafts([{ ...blankDraft(), role: defaultOrganizationId ? "technician" : "", organizationId: defaultOrganizationId }]);
    setResult(null);
    invite.reset();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);

  function close() {
    onClose();
  }

  function submit(e: FormEvent) {
    e.preventDefault();
    invite.mutate(undefined);
  }

  if (result?.link) {
    return (
      <Dialog open={open} onClose={close} title="Copy the sign-up link" size="md" dismissible={false}>
        <div className="flex flex-col gap-3.5">
          <OneTimeNotice title="Copy this link now. It is shown only once.">
            {whyNotEmailed(result.mailProblem, email.trim(), result.mailReason)} The link works once and expires in 72 hours.
          </OneTimeNotice>
          <CodeBlock code={result.link} />
          <div className="flex justify-end gap-2">
            {result.user && (
              <Button
                onClick={() => {
                  close();
                  void navigate(`/users/${result.user?.id}`);
                }}
              >
                Open user
              </Button>
            )}
            <Button variant="primary" onClick={close}>
              Done
            </Button>
          </div>
        </div>
      </Dialog>
    );
  }

  return (
    <Dialog open={open} onClose={close} title="Invite user" description={options.data && !mailReady ? "No mail server is set up. A sign-up link will be shown to copy and give to the person. They choose a password from it, then set up an authenticator app." : "They choose a password from the invitation link, then set up an authenticator app."} size="lg">
      <form onSubmit={submit} className="flex flex-col gap-3.5">
        <div className="grid grid-cols-1 gap-3.5 sm:grid-cols-2">
          <TextField label="Email" type="email" value={email} onChange={(e) => setEmail(e.target.value)} error={fieldError(invite.error, "email")} required autoFocus />
          <TextField label="Name" value={displayName} onChange={(e) => setDisplayName(e.target.value)} error={fieldError(invite.error, "displayName")} required maxLength={200} />
        </div>
        <AssignmentEditor value={drafts} onChange={setDrafts} error={invite.error} />
        {options.data && (
          <p className="text-sm text-muted">
            {mailReady
              ? "The invitation is emailed to them, and the link is shown here if the email cannot be sent."
              : "No mail server is set up, so nothing is emailed. A sign-up link is shown next to copy and give to them."}
          </p>
        )}
        <InlineError error={invite.error} fields={["email", "displayName", "assignments", ...drafts.map((_, i) => `assignments.${i}`)]} />
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={close}>Cancel</Button>
          <Button type="submit" variant="primary" loading={invite.isPending} disabled={!email.trim() || !displayName.trim() || !drafts.every(draftComplete)}>
            {options.data && !mailReady ? "Create user" : "Send invitation"}
          </Button>
        </div>
      </form>
    </Dialog>
  );
}
