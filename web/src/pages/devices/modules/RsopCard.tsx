import { useState } from "react";
import type { Device } from "../../../api/types";
import { Alert, Badge, Button, Card, EmptyState, InlineError, TableWrap, TextField } from "../../../components/ui";
import { SkeletonTable } from "./skeletons";
import { failureText, useWinmodRead } from "./winmod";
import { MODULE } from "./roles/gpo/gpoText";

export interface RsopGPO {
  name: string; id: string; link: string; applied: number; linkOrder: number; linkEnabled: boolean; enforced: boolean; valid: boolean;
  filterAllowed: boolean; accessDenied: boolean; versionDirectory: number; versionSysvol: number;
}
export interface Rsop {
  scope?: "computer" | "user"; user?: string; computer: string; domain: string; site: string; som: string; readTime: string; slowLink: boolean; domainJoined: boolean;
  gpos: RsopGPO[]; searched: { path: string; type: string; order: number }[];
  extensions: { name: string; id: string; end: string; status: string; error: number }[];
  policies: { gpo: string; precedence: number; name: string; state: string; category: string }[]; policiesCut: boolean;
  registrySettings: number; securityGroups: number;
}

/** A user as gpresult takes it: DOMAIN\name. The server checks the same pattern; this only saves a round trip. */
export const RSOP_USER = /^[A-Za-z0-9][A-Za-z0-9._-]{0,62}\\[A-Za-z0-9][A-Za-z0-9._ $-]{0,63}$/;

/** Why a GPO did or did not apply to the computer, in the words an operator uses. */
export function gpoOutcome(g: RsopGPO): { text: string; tone: "ok" | "warn" | "danger" } {
  if (g.accessDenied) return { text: "Not applied: the computer may not read it", tone: "danger" };
  if (!g.valid) return { text: "Not applied: it could not be read", tone: "danger" };
  if (!g.filterAllowed) return { text: "Not applied: a security or WMI filter left the computer out", tone: "warn" };
  if (!g.linkEnabled) return { text: "Not applied: its link is disabled", tone: "warn" };
  return { text: "Applied", tone: "ok" };
}

/**
 * What applies to this computer, read on the computer itself: the GPOs that reached it and why the others did not, how each
 * client-side extension ran, and the administrative-template settings that took effect. gpresult runs on the computer with a fixed
 * command line; no other computer can be named (ADR-0076). With a user named (DOMAIN\name) it shows what applies to that user on this
 * computer instead; the user must have signed in to it once.
 */
export function RsopCard({ device }: { device: Device }) {
  const [userText, setUserText] = useState("");
  const [user, setUser] = useState("");
  const read = useWinmodRead<Rsop>(device.id, `${MODULE}.rsop_read`, user ? { user } : {});
  const [match, setMatch] = useState("");
  const typed = userText.trim();
  const userBad = typed !== "" && !RSOP_USER.test(typed);
  const d = read.data?.data ?? null;
  const gpos = [...(d?.gpos ?? [])].sort((a, b) => (a.applied === 0 ? 999 : a.applied) - (b.applied === 0 ? 999 : b.applied));
  const policies = (d?.policies ?? []).filter((p) => match.trim() === "" || `${p.name} ${p.category} ${p.gpo}`.toLowerCase().includes(match.trim().toLowerCase()));
  return (
    <Card title={user ? `What applies to ${user} on this computer` : "What applies to this computer"}>
      <form className="mb-3 flex flex-wrap items-end gap-2" onSubmit={(e) => { e.preventDefault(); if (!userBad) setUser(typed); }}>
        <TextField label="Show one user instead (DOMAIN\name)" value={userText} onChange={(e) => setUserText(e.target.value)} error={userBad ? "Write it as DOMAIN\\name." : undefined} />
        <Button size="sm" type="submit" disabled={userBad || typed === user}>{typed === "" ? "Show the computer" : "Show this user"}</Button>
      </form>
      <InlineError error={read.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {read.data?.lost && <Alert tone="warn">{read.data.lost}</Alert>}
      {!d && !read.data?.failure && !read.data?.lost && !read.error && <SkeletonTable columns={4} rows={4} />}
      {d && (
        <div className="flex flex-col gap-4">
          <p className="text-xs text-muted">
            Read from the computer{d.scope === "user" ? ` for ${d.user}` : ""} {d.readTime ? `at ${new Date(d.readTime).toLocaleString()}` : ""}. Site {d.site || "none"}; searched {d.searched.map((s) => s.path).join(", ") || "its own policy only"}.
            {d.slowLink && " It is on a slow link."}
          </p>
          <section aria-label="Group Policy objects">
            <h4 className="mb-1 text-sm font-semibold">Group Policy objects (winning order first)</h4>
            {gpos.length === 0 ? <EmptyState compact title="No Group Policy object">None reached this computer.</EmptyState> : (
              <TableWrap><table className="table-base">
                <thead><tr><th scope="col">Order</th><th scope="col">Policy</th><th scope="col">Linked to</th><th scope="col">Result</th></tr></thead>
                <tbody>
                  {gpos.map((g) => {
                    const o = gpoOutcome(g);
                    return (
                      <tr key={g.id + g.link}>
                        <td>{g.applied > 0 ? g.applied : "—"}</td>
                        <td><span className="font-medium">{g.name}</span>{g.enforced && <> <Badge tone="info">enforced</Badge></>}<div className="text-xs text-muted">version {g.versionDirectory}</div></td>
                        <td className="break-all text-xs">{g.link}</td>
                        <td><Badge tone={o.tone}>{o.text}</Badge></td>
                      </tr>
                    );
                  })}
                </tbody>
              </table></TableWrap>
            )}
          </section>
          <section aria-label="Client-side extensions">
            <h4 className="mb-1 text-sm font-semibold">How each part ran</h4>
            <ul className="text-sm">
              {d.extensions.map((e) => (
                <li key={e.id + e.name}>{e.name}: {e.error === 0 ? <Badge tone="ok">{e.status}</Badge> : <Badge tone="danger">error {e.error}</Badge>}</li>
              ))}
            </ul>
          </section>
          <section aria-label="Administrative template settings">
            <div className="mb-1 flex flex-wrap items-end justify-between gap-2">
              <h4 className="text-sm font-semibold">Settings that took effect ({d.policies.length}{d.policiesCut ? "+" : ""}; {d.registrySettings} registry values in all)</h4>
              <TextField label="Find a setting" value={match} onChange={(e) => setMatch(e.target.value)} />
            </div>
            {policies.length === 0 ? <p className="text-sm text-muted">No administrative template setting applies{match ? " that matches" : ""}.</p> : (
              <TableWrap><table className="table-base">
                <thead><tr><th scope="col">Setting</th><th scope="col">State</th><th scope="col">From</th></tr></thead>
                <tbody>
                  {policies.map((p, i) => (
                    <tr key={`${p.name}-${i}`}><td><span className="font-medium">{p.name}</span><div className="text-xs text-muted">{p.category}</div></td><td>{p.state}</td><td className="break-all text-xs">{p.gpo}</td></tr>
                  ))}
                </tbody>
              </table></TableWrap>
            )}
          </section>
          <div><Button size="sm" variant="ghost" loading={read.isFetching} onClick={() => void read.refetch()}>Read again</Button></div>
        </div>
      )}
    </Card>
  );
}
