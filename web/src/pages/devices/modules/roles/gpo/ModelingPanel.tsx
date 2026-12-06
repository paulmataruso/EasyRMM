import { useState, type FormEvent } from "react";
import { useMutation } from "@tanstack/react-query";
import type { Device } from "../../../../../api/types";
import { Alert, Badge, Button, Card, EmptyState, InlineError, TableWrap, TextField } from "../../../../../components/ui";
import { failureText, runWinmod } from "../../winmod";
import { MODULE } from "./gpoText";
import type { Modeling } from "./admx";

const DN = /^((CN|OU|DC)=[^,]+)(,(CN|OU|DC)=[^,]+)*$/i;
const dnError = (v: string) => (v !== "" && !DN.test(v) ? "That is not a distinguished name, such as OU=Staff,DC=corp,DC=example." : undefined);

/**
 * Group Policy Modeling (ADR-0083 section 3, slice 2): which GPOs would apply to a computer and a user placed in given containers,
 * before anyone is moved. It uses the GPMC object model and only reads. (Resultant Set of Policy for a real computer asks a
 * computer the controller must reach by name; a name taken from a request is what ADR-0076 forbids a script to do, so it is not built.)
 */
export function ModelingPanel({ device }: { device: Device }) {
  const [computerSom, setComputerSom] = useState("");
  const [userSom, setUserSom] = useState("");
  const run = useMutation<Modeling, Error, Record<string, unknown>>({
    mutationFn: async (params) => {
      const out = await runWinmod<Modeling>(device.id, `${MODULE}.modeling`, params);
      if (out.failure) throw new Error(failureText(out.failure));
      if (out.lost || !out.data) throw new Error(out.lost ?? "The computer did not answer.");
      return out.data;
    },
  });
  const valid = (computerSom !== "" || userSom !== "") && !dnError(computerSom) && !dnError(userSom);

  function submit(e: FormEvent) {
    e.preventDefault();
    run.mutate({ ...(computerSom ? { computerSom } : {}), ...(userSom ? { userSom } : {}) });
  }
  const r = run.data ?? null;
  return (
    <Card title="Group Policy Modeling" id="gpo.modeling" collapsible>
      <form onSubmit={submit} className="flex flex-col gap-3">
        <p className="text-xs text-muted">Pick the containers a computer and a user would be in. Nothing is moved and nothing is changed.</p>
        <div className="grid grid-cols-1 gap-3 md:grid-cols-2">
          <TextField label="Computer's container" value={computerSom} onChange={(e) => setComputerSom(e.target.value)} placeholder="OU=Workstations,DC=corp,DC=example" error={dnError(computerSom)} />
          <TextField label="User's container" value={userSom} onChange={(e) => setUserSom(e.target.value)} placeholder="OU=Staff,DC=corp,DC=example" error={dnError(userSom)} />
        </div>
        <div><Button type="submit" variant="primary" loading={run.isPending} disabled={!valid}>Find out what would apply</Button></div>
        <InlineError error={run.error} />
      </form>
      {r && (r.gpos.length === 0 ? (
        <EmptyState compact title="No GPOs">No GPO would apply.</EmptyState>
      ) : (
        <div className="mt-3">
          <TableWrap>
            <table className="table-base">
              <thead><tr><th scope="col">GPO</th><th scope="col">For</th><th scope="col">Linked at</th><th scope="col">Result</th></tr></thead>
              <tbody>
                {r.gpos.map((g, i) => (
                  <tr key={`${g.scope}-${g.name}-${i}`}>
                    <td className="font-medium">{g.name}</td>
                    <td>{g.scope === "computer" ? "Computer" : "User"}</td>
                    <td className="break-all text-xs">{g.link || "—"}</td>
                    <td>
                      {g.denied ? <Badge tone="warn">Denied: no access</Badge> : !g.allowed ? <Badge tone="warn">Filtered out</Badge> : !g.enabled ? <Badge tone="warn">Disabled</Badge> : !g.valid ? <Badge tone="warn">Not valid</Badge> : <Badge tone="ok">Would apply</Badge>}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
          <Alert tone="info" className="mt-2">This lists which GPOs would apply. A setting several GPOs set is won by the one applied last; use the Group Policy Management Console&apos;s Group Policy Modeling wizard for the setting-level result.</Alert>
        </div>
      ))}
    </Card>
  );
}
