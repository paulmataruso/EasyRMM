import { useState } from "react";
import { RotateCw } from "lucide-react";
import { ConfirmDialog } from "../../../components/Dialog";
import { useToast } from "../../../components/Toast";
import { Badge, Button, Card, EmptyState, KeyValueList, Mono, TableWrap } from "../../../components/ui";
import type { SshPanelProps } from "./SshTab";
import { useSshRead, useSshRun } from "./sshApi";
import { whyNot } from "./parts";
import type { SshSessions } from "./sshTypes";

/** sshd on the computer: its state, where it listens, what governs it, and who is signed in over SSH now. */
export function OverviewPanel({ device, status: s, canChange }: SshPanelProps) {
  const sessions = useSshRead<SshSessions>(device.id, "sessions");
  const [restart, setRestart] = useState(false);
  const run = useSshRun(device.id);
  const toast = useToast();
  const list = sessions.data?.data?.sessions ?? [];
  const blocked = whyNot({ canChange });
  const unit = s.socketActivated ? `${s.unit}.socket` : s.unit;
  return (
    <div className="grid grid-cols-1 items-start gap-5 xl:grid-cols-3">
      <div className="flex min-w-0 flex-col gap-5 xl:col-span-2">
        <Card
          title="sshd"
          actions={
            <Button size="sm" icon={<RotateCw className="size-4" aria-hidden />} onClick={() => setRestart(true)} disabled={blocked !== null} title={blocked ?? undefined}>
              Restart
            </Button>
          }
        >
          <KeyValueList
            items={[
              ["Version", s.version || "—"],
              ["Service", <span key="u" className="flex flex-wrap items-center gap-2"><Mono>{unit}</Mono><Badge tone={s.active ? "ok" : "danger"}>{s.active ? "Running" : "Stopped"}</Badge>{s.socketActivated && <Badge tone="info">Socket activated</Badge>}</span>],
              ["Ports", s.ports.length > 0 ? s.ports.join(", ") : "—"],
              ["Listens on", s.listenAddresses.length > 0 ? s.listenAddresses.join(", ") : "Every address"],
              ["Crypto policy", s.cryptoPolicy || "—"],
              ["SELinux", s.selinux || "—"],
              ["Changes can be put back", s.canRevert ? "Yes" : "No"],
              ["Set by hardening", s.hardeningKeys.length > 0 ? s.hardeningKeys.join(", ") : "Nothing"],
            ]}
          />
        </Card>
      </div>
      <Card title="Signed in over SSH now">
        {list.length === 0 ? (
          <EmptyState compact title="No sessions">Nobody is signed in over SSH.</EmptyState>
        ) : (
          <TableWrap>
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Account</th>
                  <th scope="col">From</th>
                  <th scope="col">Port</th>
                </tr>
              </thead>
              <tbody>
                {list.map((x, i) => (
                  <tr key={`${x.user}-${x.remote}-${i}`}>
                    <td>{x.user}</td>
                    <td>{x.remote}</td>
                    <td>{x.port}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      <ConfirmDialog
        open={restart}
        onClose={() => setRestart(false)}
        title={`Restart ${unit}`}
        confirmLabel="Restart"
        confirmText={device.name}
        loading={run.isPending}
        error={run.error}
        onConfirm={() =>
          run.mutate(
            { action: "service_restart", params: { computer: device.name }, confirm: device.name },
            {
              onSuccess: () => {
                setRestart(false);
                toast.success("sshd was restarted.");
              },
            },
          )
        }
      >
        Open connections stay up; new ones wait for sshd to come back. sshd's configuration is checked first, and nothing is restarted when it does not pass.
      </ConfirmDialog>
    </div>
  );
}
