import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { useOrganizations } from "../../../../../api/hooks";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Button, Card, InlineError, KeyValueList } from "../../../../../components/ui";
import { formatDateTime } from "../../../../../lib/format";
import { OFFLINE_REASON } from "../core/parts";
import { enumText } from "../core/vmText";
import { refusalText } from "../refusals";
import type { HvStatus } from "../types";
import { ConfigureMigrationDialog, DisableMigrationDialog, performanceName, RevokeTrustDialog, TrustHostDialog } from "./dialogs";
import type { TrustGrant } from "./types";
import { useTrustStatus } from "./useTrust";

const onOff = (v: boolean | null | undefined) => (v === undefined || v === null ? "Unknown" : v ? "On" : "Off");

/**
 * The Migration card of a Hyper-V host (ADR-0115 sections 2.3 to 2.5): its live migration settings, what a move to it needs, and the other hosts
 * it trusts for a time. Settings need hyperv.manage; trust needs hyperv.trust, which organization administrators hold.
 */
export function MigrationCard({ device, status, offline }: { device: Device; status: HvStatus; offline: boolean }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const manage = canAt("hyperv.manage", at);
  const mayTrust = canAt("hyperv.trust", at);
  const orgs = useOrganizations();
  const org = orgs.items.find((o) => o.id === device.organizationId);
  const read = useTrustStatus(device.id);
  const [dialog, setDialog] = useState<"configure" | "disable" | "trust" | null>(null);
  const [revoking, setRevoking] = useState<TrustGrant | null>(null);
  const migration = status.host?.migration;
  if (!migration) return null;
  const t = read.data?.data ?? null;
  const failure = read.data?.failure ?? null;
  const off = offline || read.data?.offline === true;
  const offTitle = off ? OFFLINE_REASON : undefined;
  const encrypted = migration.performance === "smb" && t?.smbEncryption === true;
  const granted = new Set(t?.grants.map((g) => g.peerSid));
  const others = t?.members.filter((m) => !granted.has(m.sid)) ?? [];
  return (
    <Card
      title="Migration"
      actions={
        manage ? (
          <div className="flex gap-2">
            <Button size="sm" disabled={off} title={offTitle} onClick={() => setDialog("configure")}>
              {migration.enabled ? "Change migration..." : "Set up migration..."}
            </Button>
            {migration.enabled && (
              <Button size="sm" variant="ghost" disabled={off} title={offTitle} onClick={() => setDialog("disable")}>
                Turn off...
              </Button>
            )}
          </div>
        ) : undefined
      }
    >
      <div className="flex flex-col gap-4">
        {migration.enabled && !encrypted && (
          <Alert tone="warn" title="Live migration traffic is not encrypted">
            A virtual machine&apos;s memory crosses the network in the clear while it moves to this computer.
            {org && !org.hypervAllowUnencryptedReplica
              ? " The organization does not allow unencrypted migration, so a move needs the SMB option with SMB encryption required on the destination."
              : " Move over a network you trust."}
          </Alert>
        )}
        <KeyValueList
          items={[
            ["Live migration", migration.enabled ? "On" : "Off"],
            ["Authentication", migration.authentication === "cred_ssp" ? "CredSSP" : enumText(migration.authentication)],
            ["Memory sent with", performanceName(migration.performance)],
            ["Moves at the same time", String(migration.maxMigrations)],
            ["Networks", migration.networks.length > 0 ? migration.networks.join(", ") : "Any"],
            ["Inbound file sharing (SMB)", onOff(t?.smbInbound)],
            ["Migration listener rule", onOff(t?.listenerRule)],
            ["SMB encryption required", onOff(t?.smbEncryption)],
          ]}
        />
        <section aria-label="Trusted hosts" className="flex flex-col gap-2">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <h3 className="text-sm font-medium">Hosts that may move virtual machines here</h3>
            {mayTrust ? (
              <Button size="sm" disabled={off || t === null || !t.domainMember || t.domainController} title={offTitle} onClick={() => setDialog("trust")}>
                Trust a host...
              </Button>
            ) : (
              <span className="text-xs text-muted">An organization administrator can trust a host.</span>
            )}
          </div>
          {failure && <InlineError error={new Error(refusalText(failure))} />}
          {!t && !failure && <p className="text-sm text-muted">{read.data?.lost ?? "Reading the trust from the computer..."}</p>}
          {t && !t.domainMember && <p className="text-sm text-muted">This computer is not a member of an Active Directory domain, so hosts cannot be trusted here.</p>}
          {t?.domainController && <p className="text-sm text-muted">This computer is a domain controller, so EasyRMM does not grant trust on it.</p>}
          {t && t.domainMember && t.grants.length === 0 && <p className="text-sm text-muted">No host is trusted by EasyRMM now.</p>}
          {t && t.grants.length > 0 && (
            <ul className="flex flex-col divide-y divide-line">
              {t.grants.map((g) => (
                <li key={g.grantId} className="flex flex-wrap items-center justify-between gap-2 py-1.5 text-sm">
                  <span>
                    <span className="font-medium">{g.peerName}</span> until {formatDateTime(g.expiresAt)}
                    {g.lastError && <span className="block text-xs text-danger">It could not be removed: {g.lastError}</span>}
                  </span>
                  <span className="flex items-center gap-2">
                    {g.deferred ? (
                      <Badge tone="info">Waiting for an operation to end</Badge>
                    ) : !g.armed ? (
                      <Badge tone="danger">Will not end by itself</Badge>
                    ) : g.overdue ? (
                      <Badge tone="warn">Time is up</Badge>
                    ) : null}
                    {mayTrust && (
                      <Button size="sm" variant="ghost" disabled={off} title={offTitle} aria-label={`End the trust in ${g.peerName}`} onClick={() => setRevoking(g)}>
                        End trust...
                      </Button>
                    )}
                  </span>
                </li>
              ))}
            </ul>
          )}
          {others.length > 0 && (
            <p className="text-xs text-muted">Also in Hyper-V Administrators, not added for a time by EasyRMM: {others.map((m) => m.name || m.sid).join(", ")}.</p>
          )}
          {t && t.ended.length > 0 && (
            <p className="text-xs text-muted">
              Ended recently: {t.ended.slice(0, 5).map((e) => `${e.peerName} (${e.how === "expired" ? "time was up" : "ended by a person"}, ${formatDateTime(e.endedAt)})`).join("; ")}.
            </p>
          )}
        </section>
      </div>
      {dialog === "configure" && <ConfigureMigrationDialog device={device} migration={migration} smbEncryption={t?.smbEncryption ?? null} onClose={() => setDialog(null)} />}
      {dialog === "disable" && <DisableMigrationDialog device={device} onClose={() => setDialog(null)} />}
      {dialog === "trust" && <TrustHostDialog device={device} onClose={() => setDialog(null)} />}
      {revoking && <RevokeTrustDialog device={device} grant={revoking} onClose={() => setRevoking(null)} />}
    </Card>
  );
}
