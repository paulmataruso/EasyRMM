import { useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { Lock, X } from "lucide-react";
import { Alert, Badge, Button, Card, InlineError, KeyValueList, TableWrap } from "../../../../../components/ui";
import { SkeletonGrid } from "../../skeletons";
import { useWinmodRead } from "../../winmod";
import { ApplyPolicyDialog, DefaultPolicyDialog, DeletePolicyDialog, GroupPolicyWarning, PolicyDialog, UnapplyPolicyDialog } from "./PolicyDialogs";
import { SETTINGS, settingText, summary } from "./settings";
import type { FinePolicy, Policies, PolicySubject } from "./types";

type Open =
  | { what: "default" }
  | { what: "create" }
  | { what: "edit" | "delete" | "apply"; policy: FinePolicy }
  | { what: "unapply"; policy: FinePolicy; subject: PolicySubject }
  | null;

/** The domain's password and lockout policy, and the policies for certain users and groups (ADR-0130). */
export function PasswordPolicySection({ deviceId, canManage }: { deviceId: string; canManage: boolean }) {
  const read = useWinmodRead<Policies>(deviceId, "active_directory.lockout_policy_read", {});
  const client = useQueryClient();
  const [open, setOpen] = useState<Open>(null);
  const data = read.data?.data ?? null;
  const problem = read.data?.failure?.message ?? (read.data && !data ? read.data.lost : null);
  const close = (changed: boolean) => {
    setOpen(null);
    if (changed) void client.invalidateQueries({ queryKey: ["winmod", deviceId] });
  };

  return (
    <Card title="Password policies" id="password-policies">
      <InlineError error={read.error} />
      {problem && <Alert tone="warn">{problem}</Alert>}
      {read.data === undefined && !read.error && <SkeletonGrid columns={4} rows={3} />}
      {data && (
        <div className="flex flex-col gap-5">
          <section aria-label="Domain policy" className="flex flex-col gap-3">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <h3 className="text-sm font-semibold">Domain policy</h3>
              {canManage && (
                <Button size="sm" onClick={() => setOpen({ what: "default" })}>
                  Edit
                </Button>
              )}
            </div>
            <GroupPolicyWarning note={data.groupPolicy} />
            <KeyValueList items={SETTINGS.map(({ key, label }) => [label, settingText(key, data.default)])} />
          </section>

          <section aria-label="Policies for certain users and groups" className="flex flex-col gap-3">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <h3 className="text-sm font-semibold">Policies for certain users and groups</h3>
              {canManage && (
                <Button size="sm" onClick={() => setOpen({ what: "create" })}>
                  Create policy
                </Button>
              )}
            </div>
            {data.items.length === 0 ? (
              <p className="text-sm text-muted">None. Everyone has the domain policy.</p>
            ) : (
              <TableWrap>
                <table className="table-base">
                  <thead>
                    <tr>
                      <th scope="col">Precedence</th>
                      <th scope="col">Name</th>
                      <th scope="col">Rules</th>
                      <th scope="col">Applies to</th>
                      <th scope="col">
                        <span className="sr-only">Actions</span>
                      </th>
                    </tr>
                  </thead>
                  <tbody>
                    {data.items.map((p) => {
                      const locked = p.appliesTo.some((s) => s.protection === "protected");
                      return (
                        <tr key={p.id}>
                          <td>{p.precedence}</td>
                          <td>
                            {p.name}{" "}
                            {locked && (
                              <Badge tone="info" icon={<Lock className="size-3" aria-hidden />} title="It applies to a protected account or group. EasyRMM never changes it.">
                                Protected
                              </Badge>
                            )}
                          </td>
                          <td className="text-muted">{summary(p)}</td>
                          <td>
                            {p.appliesTo.length === 0 && <span className="text-muted">No one</span>}
                            <span className="flex flex-wrap gap-1">
                              {p.appliesTo.map((s) => (
                                <span key={s.id || s.name} className="inline-flex items-center gap-1">
                                  <Badge tone="neutral" title={s.kind}>
                                    {s.name}
                                  </Badge>
                                  {canManage && s.protection !== "protected" && (
                                    <Button size="sm" variant="ghost" aria-label={`Stop applying to ${s.name}`} onClick={() => setOpen({ what: "unapply", policy: p, subject: s })}>
                                      <X className="size-3.5" aria-hidden />
                                    </Button>
                                  )}
                                </span>
                              ))}
                              {p.appliesToTotal > p.appliesTo.length && <span className="text-xs text-muted">and {p.appliesToTotal - p.appliesTo.length} more</span>}
                            </span>
                          </td>
                          <td className="text-right">
                            {canManage && (
                              <span className="inline-flex flex-wrap justify-end gap-1">
                                <Button size="sm" onClick={() => setOpen({ what: "apply", policy: p })}>
                                  Add
                                </Button>
                                {!locked && (
                                  <Button size="sm" onClick={() => setOpen({ what: "edit", policy: p })}>
                                    Edit
                                  </Button>
                                )}
                                {!locked && (
                                  <Button size="sm" variant="danger-ghost" onClick={() => setOpen({ what: "delete", policy: p })}>
                                    Delete
                                  </Button>
                                )}
                              </span>
                            )}
                          </td>
                        </tr>
                      );
                    })}
                  </tbody>
                </table>
              </TableWrap>
            )}
            {data.total > data.items.length && <p className="text-sm text-muted">{data.total - data.items.length} more policies are not listed.</p>}
          </section>
        </div>
      )}
      {open?.what === "default" && data && <DefaultPolicyDialog deviceId={deviceId} policies={data} onClose={close} />}
      {open?.what === "create" && <PolicyDialog deviceId={deviceId} policy={null} onClose={close} />}
      {open?.what === "edit" && <PolicyDialog deviceId={deviceId} policy={open.policy} onClose={close} />}
      {open?.what === "delete" && <DeletePolicyDialog deviceId={deviceId} policy={open.policy} onClose={close} />}
      {open?.what === "apply" && <ApplyPolicyDialog deviceId={deviceId} policy={open.policy} onClose={close} />}
      {open?.what === "unapply" && <UnapplyPolicyDialog deviceId={deviceId} policy={open.policy} subject={open.subject} onClose={close} />}
    </Card>
  );
}
