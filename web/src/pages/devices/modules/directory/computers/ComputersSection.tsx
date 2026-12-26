import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Link } from "react-router";
import { useList } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { Alert, Badge, Button, Card, InlineError, TableWrap } from "../../../../../components/ui";
import { ActionDialog, Done } from "../ActionDialog";
import type { ComputerPage, ComputerRow } from "../types";
import { confirmFor, useWinmod } from "../useWinmod";
import { useFirstPage } from "../useFirstPage";
import { SkeletonGrid } from "../../skeletons";
import { ComputerDialog } from "./ComputerDialog";

/** The device of the organization that is this computer, by name: the short name or the full DNS name, ignoring case. */
export function deviceFor(c: Pick<ComputerRow, "name" | "dnsName">, devices: Device[]): Device | undefined {
  const short = c.name.toLowerCase();
  const full = c.dnsName.toLowerCase();
  return devices.find((d) =>
    [d.hostname, d.name].some((n) => {
      const x = n.toLowerCase();
      return x === short || (full !== "" && x === full);
    }),
  );
}

/** The computer accounts of the domain. A domain controller is shown and never offered a change. */
export function ComputersSection({ deviceId, organizationId, canManage }: { deviceId: string; organizationId: string; canManage: boolean }) {
  const run = useWinmod(deviceId);
  const first = useFirstPage<ComputerPage>(deviceId, "computer_list", { scope: "subtree", pageSize: 100 });
  const devices = useList<Device>("/devices", { organizationId }, { staleTime: 60_000 });
  const asked = useRef(false);
  const [rows, setRows] = useState<ComputerRow[] | null>(null);
  const [next, setNext] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [disabling, setDisabling] = useState<ComputerRow | null>(null);
  const [open, setOpen] = useState<ComputerRow | null>(null);
  const linked = useMemo(() => new Map((rows ?? []).map((c) => [c.id, deviceFor(c, devices.items)])), [rows, devices.items]);
  const load = useCallback(
    async (after?: string) => {
      setBusy(true);
      setError(null);
      setProblem(null);
      try {
        asked.current = Boolean(after);
        const r = await run<ComputerPage>("computer_list", { scope: "subtree", pageSize: 100, ...(after ? { after } : {}) });
        if (!r.ok || !r.data) return setProblem(r.failure?.message ?? "The controller did not answer.");
        const page = r.data;
        setRows((old) => (after && old ? [...old, ...page.items] : page.items));
        setNext(page.next);
      } catch (e) {
        setError(e);
      } finally {
        setBusy(false);
      }
    },
    [run],
  );
  useEffect(() => {
    if (first.page && !asked.current) {
      setRows(first.page.items);
      setNext(first.page.next);
    }
  }, [first.page]);
  return (
    <Card title="Computers">
      <InlineError error={error} />
      {(problem ?? first.problem) && !rows && <Alert tone="warn">{problem ?? first.problem}</Alert>}
      {problem && rows && <Alert tone="warn">{problem}</Alert>}
      {!rows && first.loading && !problem && <SkeletonGrid columns={4} rows={5} />}
      {rows && (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Name</th>
                <th scope="col">Operating system</th>
                <th scope="col">State</th>
                <th scope="col">
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {rows.map((c) => {
                const device = linked.get(c.id);
                return (
                  <tr key={c.id}>
                    <td>
                      {device ? (
                        <Link to={`/devices/${device.id}`} className="text-accent underline">
                          {c.dnsName || c.name}
                        </Link>
                      ) : (
                        c.dnsName || c.name
                      )}
                    </td>
                    <td className="text-muted">{c.os}</td>
                    <td className="space-x-1">
                      <Badge tone={c.enabled ? "ok" : "neutral"}>{c.enabled ? "Enabled" : "Disabled"}</Badge>
                      {c.controller && <Badge tone="info">Domain controller</Badge>}
                    </td>
                    <td className="space-x-2 text-right">
                      <Button size="sm" onClick={() => setOpen(c)} aria-label={`Details of ${c.name}`}>
                        Details
                      </Button>
                      {canManage && c.enabled && !c.controller && (
                        <Button size="sm" onClick={() => setDisabling(c)}>
                          Disable
                        </Button>
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </TableWrap>
      )}
      {next && (
        <Button className="mt-3" size="sm" onClick={() => void load(next)} loading={busy}>
          Show more
        </Button>
      )}
      {open && (
        <ComputerDialog
          deviceId={deviceId}
          computer={open}
          canManage={canManage}
          onClose={(changed) => {
            setOpen(null);
            if (changed) void load();
          }}
        />
      )}
      {disabling && (
        <ActionDialog
          open
          title={`Disable ${disabling.name}`}
          description="The computer can no longer sign in to the domain."
          verb="Disable"
          danger
          confirmWord={disabling.sam}
          submit={() => run("computer_disable", { id: disabling.id }, confirmFor("computer_disable", disabling.id))}
          done={() => <Done>The computer account was disabled.</Done>}
          onClose={(c) => {
            setDisabling(null);
            if (c) void load();
          }}
        />
      )}
    </Card>
  );
}
