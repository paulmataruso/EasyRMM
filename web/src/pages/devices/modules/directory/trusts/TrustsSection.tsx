import { useState } from "react";
import { ShieldCheck } from "lucide-react";
import { Alert, Badge, Button, Card, EmptyState, InlineError, TableWrap, type Tone } from "../../../../../components/ui";
import { formatDate } from "../../../../../lib/format";
import { SkeletonGrid } from "../../skeletons";
import { useFirstPage } from "../useFirstPage";
import { useWinmod } from "../useWinmod";

export interface Trust {
  partner: string;
  direction: "inbound" | "outbound" | "both" | "disabled";
  kind: "forest" | "external" | "realm" | "parent_child" | "tree_root" | "shortcut";
  transitive: boolean;
  selectiveAuthentication: boolean;
  quarantined: boolean;
  treatAsExternal: boolean;
  createdAt: string | null;
  changedAt: string | null;
}
export interface TrustList {
  domain: string;
  items: Trust[];
}
export interface TrustCheck {
  partner: string;
  partnerController: string;
  checks: { name: "find_controller" | "secure_channel"; state: "ok" | "critical" | "not_applicable" | "could_not_run"; detail: string }[];
}

const KIND: Record<Trust["kind"], string> = {
  forest: "Forest",
  external: "External",
  realm: "Kerberos realm",
  parent_child: "Parent and child",
  tree_root: "Tree root",
  shortcut: "Shortcut",
};
const DIRECTION: Record<Trust["direction"], string> = {
  outbound: "Their users can sign in here",
  inbound: "Our users can sign in there",
  both: "Both ways",
  disabled: "Turned off",
};
const CHECK: Record<TrustCheck["checks"][number]["name"], string> = {
  find_controller: "Partner controller",
  secure_channel: "Secure channel",
};
const STATE: Record<TrustCheck["checks"][number]["state"], { label: string; tone: Tone }> = {
  ok: { label: "OK", tone: "ok" },
  critical: { label: "Failed", tone: "danger" },
  not_applicable: { label: "Not applicable", tone: "neutral" },
  could_not_run: { label: "Could not run", tone: "neutral" },
};

/** What SID filtering does for this trust: it drops identifiers a partner adds that are not its own. */
function sidFiltering(t: Trust): string {
  if (t.quarantined) return "Strict: only the partner domain's own identifiers";
  if (t.kind === "forest") return t.treatAsExternal ? "Relaxed: SID history is let through" : "On for the partner forest";
  if (t.kind === "external") return "Off";
  if (t.kind === "realm") return "Does not apply";
  return "Off inside the forest";
}

type Answer = { busy: boolean; result?: TrustCheck; problem?: string; error?: unknown };

/** The domain's trusts, each of which can be checked (ADR-0133). Nothing here creates, changes or removes a trust. */
export function TrustsSection({ deviceId }: { deviceId: string }) {
  const run = useWinmod(deviceId);
  const first = useFirstPage<TrustList>(deviceId, "trust_list", {});
  const [answers, setAnswers] = useState<Record<string, Answer>>({});
  const verify = async (partner: string) => {
    const set = (a: Answer) => setAnswers((old) => ({ ...old, [partner]: a }));
    set({ busy: true });
    try {
      const r = await run<TrustCheck>("trust_verify", { partner });
      set(r.ok && r.data ? { busy: false, result: r.data } : { busy: false, problem: r.failure?.message ?? "The controller did not answer." });
    } catch (e) {
      set({ busy: false, error: e });
    }
  };
  const trusts = first.page?.items;
  return (
    <Card title="Trusts">
      <InlineError error={first.error} />
      {first.problem && <Alert tone="warn">{first.problem}</Alert>}
      {!trusts && first.loading && <SkeletonGrid columns={5} rows={2} />}
      {trusts && trusts.length === 0 && (
        <EmptyState compact title="This domain has no trusts" icon={<ShieldCheck className="size-8" aria-hidden />}>
          A trust lets people of another domain or forest sign in here, or the other way round. Most networks have none.
        </EmptyState>
      )}
      {trusts && trusts.length > 0 && (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Partner</th>
                <th scope="col">Type</th>
                <th scope="col">Direction</th>
                <th scope="col">Protection</th>
                <th scope="col">Created and changed</th>
                <th scope="col">
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {trusts.map((t) => {
                const a = answers[t.partner];
                return (
                  <tr key={t.partner}>
                    <td className="align-top">
                      {t.partner}
                      {a && !a.busy && (
                        <div className="mt-2 flex flex-col gap-1 text-xs" role="status">
                          <InlineError error={a.error} />
                          {a.problem && <Alert tone="warn">{a.problem}</Alert>}
                          {a.result?.checks.map((c) => (
                            <div key={c.name} className="flex flex-wrap items-center gap-2">
                              <span>{CHECK[c.name]}</span>
                              <Badge tone={STATE[c.state].tone}>{STATE[c.state].label}</Badge>
                              <span className="text-muted">{c.detail}</span>
                            </div>
                          ))}
                          {a.result?.partnerController && <span className="text-muted">Answered by {a.result.partnerController}</span>}
                        </div>
                      )}
                    </td>
                    <td className="align-top">
                      {KIND[t.kind]}
                      <div className="text-xs text-muted">{t.transitive ? "Transitive" : "Not transitive"}</div>
                    </td>
                    <td className="align-top">{t.direction === "disabled" ? <Badge tone="warn">Turned off</Badge> : DIRECTION[t.direction]}</td>
                    <td className="align-top text-muted">
                      <div>SID filtering: {sidFiltering(t)}</div>
                      <div>Selective authentication: {t.selectiveAuthentication ? "On" : "Off"}</div>
                    </td>
                    <td className="align-top text-muted">
                      <div>{t.createdAt ? formatDate(t.createdAt) : "Not reported"}</div>
                      <div>{t.changedAt ? formatDate(t.changedAt) : "Not reported"}</div>
                    </td>
                    <td className="text-right align-top">
                      <Button size="sm" onClick={() => void verify(t.partner)} loading={a?.busy} aria-label={`Verify ${t.partner}`}>
                        Verify
                      </Button>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </TableWrap>
      )}
      <p className="mt-3 text-xs text-muted">
        Verify looks for a domain controller of the partner and then tests the secure channel. If the channel is broken, Windows tries to
        set it up again; the trust itself is not changed. Trusts are created and removed in Active Directory Domains and Trusts, because
        that needs an administrator of the other side.
      </p>
    </Card>
  );
}
