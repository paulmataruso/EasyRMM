import { useEffect, useMemo, useRef, useState, type FormEvent } from "react";
import { Link, useNavigate } from "react-router";
import { Building2, Plus } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation, useOrganizations, usePrefetch } from "../../api/hooks";
import type { Organization, OrganizationInput } from "../../api/types";
import type { WallpaperShown } from "../../api/wallpaperTypes";
import { useAuth } from "../../auth/AuthContext";
import { Dialog } from "../../components/Dialog";
import { SearchInput } from "../../components/Filters";
import { useToast } from "../../components/Toast";
import { Button, EmptyState, ErrorState, InlineError, PageHeader, Spinner, TableWrap, TextareaField, TextField, Toolbar } from "../../components/ui";
import { browserTimeZone, formatDateTime, formatRelative, plural } from "../../lib/format";
import { useRowKeys } from "../../lib/rowKeys";
import { useUrlState } from "../../lib/urlState";
import { TimeZoneField } from "./SiteFormDialog";

export function OrganizationsPage() {
  const { can } = useAuth();
  const navigate = useNavigate();
  const url = useUrlState();
  const prefetch = usePrefetch();
  const list = useOrganizations();
  const tableRef = useRef<HTMLDivElement>(null);
  const search = url.get("q");
  const creating = url.get("new") === "1";
  const canCreate = can("org.create");

  // The list is small and returned in full, so filtering is immediate and local.
  const rows = useMemo(() => {
    const q = search.toLowerCase();
    return q
      ? list.items.filter((o) => o.name.toLowerCase().includes(q) || (o.primaryContact ? `${o.primaryContact.name} ${o.primaryContact.email}`.toLowerCase().includes(q) : false))
      : list.items;
  }, [list.items, search]);

  // Shown only when it tells the reader something: when their access differs between organizations.
  const accessVaries = new Set(list.items.map((o) => o.canManage)).size > 1;

  const warm = (id: string) => {
    prefetch(`/organizations/${id}`);
    prefetch(`/organizations/${id}/sites`);
  };
  useRowKeys(tableRef, (link) => link.dataset.id && warm(link.dataset.id));

  return (
    <>
      <PageHeader
        title="Organizations"
        subtitle="Customers you manage. Each organization contains sites, and sites contain device groups."
        actions={
          canCreate && (
            <Button variant="primary" icon={<Plus className="size-4" aria-hidden />} onClick={() => url.set({ new: "1" })}>
              New organization
            </Button>
          )
        }
      />
      <Toolbar>
        <SearchInput
          value={search}
          onChange={(v) => url.set({ q: v })}
          placeholder="Search organizations"
          className="max-w-sm"
          delay={0}
          readout={search && !list.isPending ? `${rows.length} of ${plural(list.items.length, "organization")}` : null}
        />
      </Toolbar>

      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : rows.length === 0 ? (
        <EmptyState
          title={search ? "No organizations match your search" : "No organizations yet"}
          icon={<Building2 className="size-8" aria-hidden />}
          action={
            canCreate && !search ? (
              <Button variant="primary" onClick={() => url.set({ new: "1" })}>
                Create your first organization
              </Button>
            ) : undefined
          }
        >
          {!search && (canCreate ? "Create an organization for each customer, then add its sites." : "You have not been given access to any organization yet. Ask an administrator.")}
        </EmptyState>
      ) : (
        <>
          <TableWrap>
            <div ref={tableRef}>
              <table className="table-base">
                <thead>
                  <tr>
                    <th>Name</th>
                    <th className="text-right">Sites</th>
                    {accessVaries && <th className="hidden sm:table-cell">Your access</th>}
                    <th className="hidden sm:table-cell">Updated</th>
                  </tr>
                </thead>
                <tbody>
                  {rows.map((o) => (
                    <tr key={o.id} className="cursor-pointer" onClick={() => navigate(`/organizations/${o.id}`)} onMouseEnter={() => warm(o.id)}>
                      <td>
                        <Link
                          to={`/organizations/${o.id}`}
                          className="rounded-sm font-medium hover:text-accent"
                          data-row-link
                          data-id={o.id}
                          onClick={(e) => e.stopPropagation()}
                          onFocus={() => warm(o.id)}
                        >
                          {o.name}
                        </Link>
                        {o.primaryContact && (
                          <p className="max-w-52 truncate text-xs text-muted sm:max-w-md">
                            {[o.primaryContact.name, o.primaryContact.email, o.primaryContact.phone].filter(Boolean).join(" · ")}
                          </p>
                        )}
                      </td>
                      <td className="text-right tabular-nums">{o.siteCount}</td>
                      {accessVaries && <td className="hidden text-muted sm:table-cell">{o.canManage ? "Can manage" : "View only"}</td>}
                      <td className="hidden whitespace-nowrap text-muted sm:table-cell" title={formatDateTime(o.updatedAt)}>
                        {formatRelative(o.updatedAt)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </TableWrap>
          <p className="mt-2 text-xs text-muted">
            {plural(rows.length, "organization")}
            <span className="hidden sm:inline">
              . Press <kbd>j</kbd> and <kbd>k</kbd> to move between rows, <kbd>/</kbd> to search.
            </span>
          </p>
        </>
      )}

      <OrganizationFormDialog
        open={creating && canCreate}
        onClose={() => url.set({ new: null })}
        onSaved={(org) => {
          // The dialog leaves the URL first, so Back from the new organization shows the list, not the dialog again.
          url.set({ new: null });
          void navigate(`/organizations/${org.id}`);
        }}
      />
    </>
  );
}

export function OrganizationFormDialog({ open, onClose, onSaved, organization }: {
  open: boolean;
  onClose: () => void;
  onSaved: (org: Organization) => void;
  organization?: Organization;
}) {
  const toast = useToast();
  const { can } = useAuth();
  // What computers show during a session is chosen under Settings; an organization's own administrator only reads it.
  const designs = can("settings.manage");
  const shown = useApi<WallpaperShown>(open && organization && !designs ? `/wallpaper/organizations/${organization.id}` : null);
  const [form, setForm] = useState<OrganizationInput>({ name: "", timezone: "" });
  useEffect(() => {
    if (open)
      setForm(
        organization
          ? { name: organization.name, timezone: organization.timezone, autoRepair: organization.autoRepair, sessionWallpaper: organization.sessionWallpaper, hypervAllowUnencryptedReplica: organization.hypervAllowUnencryptedReplica }
          : { name: "", timezone: browserTimeZone() },
      );
  }, [open, organization]);

  const save = useApiMutation(
    (req: OrganizationInput) =>
      organization ? api.put<Organization>(`/organizations/${organization.id}`, req) : api.post<Organization>("/organizations", req),
    {
      invalidate: ["/organizations", "/sites", "/audit"],
      onSuccess: (org) => {
        toast.success(organization ? "Organization updated." : `Organization “${org.name}” created.`);
        onSaved(org);
      },
    },
  );
  useEffect(() => {
    if (open) save.reset();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);

  function submit(e: FormEvent) {
    e.preventDefault();
    save.mutate({
      name: form.name.trim(),
      timezone: form.timezone.trim(),
      autoRepair: organization ? form.autoRepair : undefined,
      sessionWallpaper: organization && designs ? form.sessionWallpaper : undefined,
      hypervAllowUnencryptedReplica: organization ? form.hypervAllowUnencryptedReplica : undefined,
    });
  }
  // Organization names are unique on the server; only Super Administrators
  // rename, so an organization's own administrators cannot probe for others.
  const nameLocked = !!organization && !organization.canRename;

  return (
    <Dialog open={open} onClose={onClose} title={organization ? "Edit organization" : "New organization"}>
      <form onSubmit={submit} className="flex flex-col gap-3.5">
        <TextField
          label="Name"
          value={form.name}
          onChange={(e) => setForm((f) => ({ ...f, name: e.target.value }))}
          error={fieldError(save.error, "name")}
          hint={nameLocked ? "Only a Super Administrator can rename an organization." : undefined}
          required
          disabled={nameLocked}
          maxLength={200}
          autoFocus={!nameLocked}
        />
        <TimeZoneField
          value={form.timezone}
          onChange={(v) => setForm((f) => ({ ...f, timezone: v }))}
          error={fieldError(save.error, "timezone")}
          hint="Patching reports for this organization use it."
        />
        {organization && (
          <label className="flex items-start gap-2 text-sm">
            <input
              type="checkbox"
              className="mt-0.5"
              checked={form.autoRepair ?? true}
              onChange={(e) => setForm((f) => ({ ...f, autoRepair: e.target.checked }))}
            />
            <span>
              Repair agents automatically
              <span className="block text-muted">
                When MeshAgent or the EasyPatch agent stops working on a device, EasyRMM restarts it and, if that does not help, repairs it: at most once
                every 6 hours and 3 times a day for each. Repairs by hand stay available.
              </span>
            </span>
          </label>
        )}
        {organization && !designs && shown.data && (
          <p className="text-sm">
            Session wallpaper: {shown.data.design}
            <span className="block text-muted">
              {shown.data.show ? "Shown on the desktop during remote sessions." : "Not shown during remote sessions."}
            </span>
          </p>
        )}
        {organization && designs && (
          <label className="flex items-start gap-2 text-sm">
            <input
              type="checkbox"
              className="mt-0.5"
              checked={form.sessionWallpaper ?? true}
              onChange={(e) => setForm((f) => ({ ...f, sessionWallpaper: e.target.checked }))}
            />
            <span>
              Show device details on the desktop during remote sessions
              <span className="block text-muted">
                While a technician has a remote desktop session open on a Windows device, its desktop shows the computer's name, address,
                operating system, uptime, organization, site and the technician. The user's own wallpaper and settings are put back when the
                last session ends.
              </span>
              <Link to="/settings?tab=session-wallpaper" className="text-accent hover:underline">
                Choose its design under Settings, Session wallpaper
              </Link>
            </span>
          </label>
        )}
        {organization && (
          <label className="flex items-start gap-2 text-sm">
            <input
              type="checkbox"
              className="mt-0.5"
              checked={form.hypervAllowUnencryptedReplica ?? false}
              onChange={(e) => setForm((f) => ({ ...f, hypervAllowUnencryptedReplica: e.target.checked }))}
            />
            <span>
              Allow unencrypted Hyper-V replica and migration traffic
              <span className="block text-muted">
                Hyper-V Replica over Kerberos uses HTTP, and a live migration over TCP/IP sends the virtual machine&apos;s memory as it is: neither
                is encrypted on the network. Until this is on, EasyRMM does not set up replication for this organization&apos;s Hyper-V hosts, and
                does not move a virtual machine between them that way. Turning it on is recorded in the audit log, and every set-up of replication
                notes the warning on both hosts. Replication that is already set up is not stopped by turning it off.
              </span>
            </span>
          </label>
        )}
        <InlineError error={save.error} fields={["name", "timezone"]} />
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={onClose}>Cancel</Button>
          <Button type="submit" variant="primary" loading={save.isPending} disabled={!form.name.trim() || !form.timezone.trim()}>
            {organization ? "Save changes" : "Create organization"}
          </Button>
        </div>
      </form>
    </Dialog>
  );
}
