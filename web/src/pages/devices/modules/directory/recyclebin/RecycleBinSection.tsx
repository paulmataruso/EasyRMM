import { useCallback, useEffect, useRef, useState } from "react";
import { Search } from "lucide-react";
import { Alert, Badge, Button, Card, InlineError, Input, Select, TableWrap, TextField } from "../../../../../components/ui";
import { formatDateTime } from "../../../../../lib/format";
import { SkeletonGrid } from "../../skeletons";
import { ActionDialog, Done } from "../ActionDialog";
import { OuPicker } from "../OuPicker";
import { useFirstPage } from "../useFirstPage";
import { confirmFor, useWinmod } from "../useWinmod";

/** `active_directory.recyclebin_list`'s result (ADR-0127). */
export interface DeletedObject {
  id: string;
  name: string;
  sam: string;
  type: "user" | "group" | "computer" | "ou" | "other";
  parent: string;
  parentDeleted: boolean;
  deletedAt: string | null;
}
export interface DeletedPage {
  enabled: boolean;
  forest: string;
  lifetimeDays: number;
  items: DeletedObject[];
  next: string | null;
  scanned: number;
}

const TYPES = [
  ["all", "All types"],
  ["user", "Users"],
  ["group", "Groups"],
  ["computer", "Computers"],
  ["ou", "Organizational units"],
  ["other", "Other"],
] as const;
const TYPE_LABEL: Record<DeletedObject["type"], string> = { user: "User", group: "Group", computer: "Computer", ou: "Organizational unit", other: "Other" };

/** The domain's Recycle Bin: turn it on, or see what was deleted and put it back. */
export function RecycleBinSection({ deviceId, canManage }: { deviceId: string; canManage: boolean }) {
  const run = useWinmod(deviceId);
  const first = useFirstPage<DeletedPage>(deviceId, "recyclebin_list", { pageSize: 100 });
  // What the person asked for (a search, a further page) replaces the automatic first page.
  const asked = useRef(false);
  const [page, setPage] = useState<DeletedPage | null>(null);
  const [match, setMatch] = useState("");
  const [kind, setKind] = useState<(typeof TYPES)[number][0]>("all");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [restoring, setRestoring] = useState<DeletedObject | null>(null);
  const [enabling, setEnabling] = useState(false);

  const load = useCallback(
    async (after?: string) => {
      setBusy(true);
      setError(null);
      setProblem(null);
      try {
        const params: Record<string, unknown> = { pageSize: 100 };
        if (match.trim()) params.match = match.trim();
        if (kind !== "all") params.kind = kind;
        if (after) params.after = after;
        asked.current = true;
        const r = await run<DeletedPage>("recyclebin_list", params);
        if (!r.ok || !r.data) {
          setProblem(r.failure?.message ?? "The controller did not answer.");
          return;
        }
        const got = r.data;
        setPage((old) => (after && old ? { ...got, items: [...old.items, ...got.items] } : got));
      } catch (e) {
        setError(e);
      } finally {
        setBusy(false);
      }
    },
    [run, match, kind],
  );

  useEffect(() => {
    if (first.page && !asked.current) setPage(first.page);
  }, [first.page]);

  return (
    <Card title="Recycle Bin">
      <InlineError error={error ?? first.error} />
      {(problem ?? first.problem) && <Alert tone="warn">{problem ?? first.problem}</Alert>}
      {!page && first.loading && !problem && <SkeletonGrid columns={5} rows={3} />}
      {page && !page.enabled && (
        <div className="flex flex-col items-start gap-3 text-sm">
          <p className="text-muted">
            The Recycle Bin is off. A deleted user, group, computer or organizational unit is gone for good. Turning it on keeps
            deleted objects for {page.lifetimeDays} days, so they can be restored here with their memberships. Objects deleted before
            that cannot be brought back.
          </p>
          {canManage && (
            <Button size="sm" onClick={() => setEnabling(true)}>
              Turn on the Recycle Bin
            </Button>
          )}
        </div>
      )}
      {page?.enabled && (
        <>
          <p className="mb-3 text-sm text-muted">
            A deleted object can be restored for {page.lifetimeDays} days. Restoring an organizational unit does not restore what was
            inside it: restore the unit first, then its contents.
          </p>
          <form
            className="mb-3 flex flex-wrap items-center gap-2"
            onSubmit={(e) => {
              e.preventDefault();
              void load();
            }}
          >
            <Input
              aria-label="Search deleted objects by name"
              placeholder="Name or sign-in name starts with…"
              value={match}
              onChange={(e) => setMatch(e.target.value)}
              className="max-w-xs"
              maxLength={64}
            />
            <Select aria-label="Type of deleted object" value={kind} onChange={(e) => setKind(e.target.value as typeof kind)} className="w-auto">
              {TYPES.map(([v, l]) => (
                <option key={v} value={v}>
                  {l}
                </option>
              ))}
            </Select>
            <Button type="submit" size="sm" icon={<Search className="size-3.5" aria-hidden />} loading={busy}>
              Find deleted
            </Button>
          </form>
          {page.items.length === 0 ? (
            <p className="text-sm text-muted">No deleted object matches.</p>
          ) : (
            <TableWrap>
              <table className="table-base">
                <thead>
                  <tr>
                    <th scope="col">Name</th>
                    <th scope="col">Type</th>
                    <th scope="col">Was in</th>
                    <th scope="col">Deleted</th>
                    <th scope="col">
                      <span className="sr-only">Actions</span>
                    </th>
                  </tr>
                </thead>
                <tbody>
                  {page.items.map((o) => (
                    <tr key={o.id}>
                      <td>
                        {o.name}
                        {o.sam && <div className="font-mono text-xs text-muted">{o.sam}</div>}
                      </td>
                      <td>{TYPE_LABEL[o.type]}</td>
                      <td>
                        <span className="font-mono text-xs break-all">{o.parent}</span> {o.parentDeleted && <Badge tone="warn">Deleted too</Badge>}
                      </td>
                      <td>{o.deletedAt ? formatDateTime(o.deletedAt) : "Not reported"}</td>
                      <td className="text-right">
                        {canManage && (
                          <Button size="sm" onClick={() => setRestoring(o)}>
                            Restore
                          </Button>
                        )}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </TableWrap>
          )}
          {page.next && (
            <Button className="mt-3" size="sm" onClick={() => void load(page.next!)} loading={busy}>
              Show more
            </Button>
          )}
        </>
      )}
      {restoring && (
        <RestoreDialog
          key={restoring.id}
          deviceId={deviceId}
          object={restoring}
          onClose={(changed) => {
            setRestoring(null);
            if (changed) void load();
          }}
        />
      )}
      {page && (
        <ActionDialog
          open={enabling}
          title="Turn on the Recycle Bin"
          description={`This applies to the whole forest, ${page.forest}.`}
          verb="Turn on"
          danger
          confirmWord={page.forest}
          submit={() => run("recyclebin_enable", { forest: page.forest }, confirmFor("recyclebin_enable", page.forest))}
          done={() => <Done>The Recycle Bin is on.</Done>}
          onClose={(changed) => {
            setEnabling(false);
            if (changed) void load();
          }}
        >
          <Alert tone="warn" title="This cannot be undone">
            The Recycle Bin is turned on for every domain in the forest and can never be turned off again.
          </Alert>
        </ActionDialog>
      )}
    </Card>
  );
}

function RestoreDialog({ deviceId, object, onClose }: { deviceId: string; object: DeletedObject; onClose: (changed: boolean) => void }) {
  const run = useWinmod(deviceId);
  // A deleted parent cannot take the object back, so another place has to be chosen.
  const [elsewhere, setElsewhere] = useState(object.parentDeleted);
  const [target, setTarget] = useState("");
  const [needService, setNeedService] = useState(false);
  const [service, setService] = useState("");
  const phrase = `service-account:${object.sam}`;

  const submit = async () => {
    const params: Record<string, unknown> = { id: object.id };
    if (elsewhere) params.targetOu = target;
    if (needService) params.serviceConfirm = service;
    const r = await run<{ restoredTo: string }>("recyclebin_restore", params, confirmFor("recyclebin_restore", object.id));
    if (r.failure?.code === "service_account_confirmation_required") setNeedService(true);
    return r;
  };

  return (
    <ActionDialog
      open
      title={`Restore ${object.name}`}
      description={`The deleted ${TYPE_LABEL[object.type].toLowerCase()} comes back with its memberships.`}
      verb="Restore"
      confirmWord={object.name}
      ready={(!elsewhere || target !== "") && (!needService || service === phrase)}
      submit={submit}
      done={(r) => <Done>Restored to {r.data?.restoredTo}.</Done>}
      onClose={onClose}
    >
      {object.parentDeleted && (
        <Alert tone="warn">
          The place it was in is deleted too. Restore that organizational unit first, or choose another one.
        </Alert>
      )}
      <label className="flex flex-col gap-1 text-sm">
        <span className="text-xs text-muted">Restore to</span>
        <Select value={elsewhere ? "other" : "last"} onChange={(e) => setElsewhere(e.target.value === "other")}>
          <option value="last" disabled={object.parentDeleted}>
            Where it was
          </option>
          <option value="other">Another organizational unit</option>
        </Select>
      </label>
      {elsewhere ? <OuPicker deviceId={deviceId} value={target} onChange={setTarget} /> : <p className="font-mono text-xs break-all">{object.parent}</p>}
      {needService && (
        <TextField label={`Type ${phrase} to confirm it is a service account`} value={service} onChange={(e) => setService(e.target.value)} autoComplete="off" />
      )}
    </ActionDialog>
  );
}
