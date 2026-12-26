import { adAccountName, SEALED_AD_TEXT, useAdAccountFor } from "../../../../api/adAccount";
import { useApi } from "../../../../api/hooks";
import type { Device } from "../../../../api/types";
import { useAuth } from "../../../../auth/AuthContext";
import { Alert, Badge, Card, InlineError, KeyValueList, Select, VerticalTabs, type Tone } from "../../../../components/ui";
import { formatDateTime } from "../../../../lib/format";
import { useUrlState } from "../../../../lib/urlState";
import { Link } from "react-router";
import { ModuleTab } from "../ModuleTab";
import { ComputersSection } from "./computers/ComputersSection";
import { FsmoSection } from "./fsmo/FsmoSection";
import { DfsrSection } from "./dfsr/DfsrSection";
import { GmsaSection } from "./gmsa/GmsaSection";
import { PrivilegedCard } from "./PrivilegedCard";
import { RecycleBinSection } from "./recyclebin/RecycleBinSection";
import { OrgUnitsSection } from "./ou/OrgUnitsSection";
import { ReportsSection } from "./reports/ReportsSection";
import { SitesSection } from "./sites/SitesSection";
import { GroupsCard } from "./GroupsCard";
import { PasswordPolicySection } from "./passwordpolicy/PasswordPolicySection";
import { UsersCard } from "./UsersCard";
import { TrustsSection } from "./trusts/TrustsSection";
import type { AdDomains, CheckState, DirectoryHealth, DirectoryStatus } from "./types";
import { SkeletonKeyValue } from "../skeletons";
import { useWinmodRead } from "../winmod";

const CHECK_LABEL: Record<string, string> = {
  replication: "Replication",
  fsmo: "Operations masters",
  services: "Directory services",
  sysvol: "SYSVOL and NETLOGON",
};
const STATE: Record<CheckState, { label: string; tone: Tone }> = {
  ok: { label: "OK", tone: "ok" },
  warning: { label: "Warning", tone: "warn" },
  critical: { label: "Critical", tone: "danger" },
  unknown: { label: "Unknown", tone: "neutral" },
  not_applicable: { label: "Not applicable", tone: "neutral" },
  could_not_run: { label: "Could not run", tone: "neutral" },
};

const FAILURES: Record<string, string> = {
  module_missing: "The ActiveDirectory PowerShell module is not installed on this controller. Install the RSAT-AD-PowerShell feature there; EasyRMM does not change the controller's features.",
  adws_unavailable: "Active Directory Web Services is not running on this controller.",
};

/** The view's sections, in the order of the list on the left. The URL names the chosen one (`section=`). */
const SECTIONS = [
  { id: "overview", label: "Overview" },
  { id: "users", label: "Users" },
  { id: "groups", label: "Groups" },
  { id: "computers", label: "Computers" },
  { id: "service-accounts", label: "Service accounts" },
  { id: "units", label: "Organizational units" },
  { id: "password-policies", label: "Password policies" },
  { id: "privileged", label: "Privileged accounts", permission: "ad.view_sensitive" },
  { id: "reports", label: "Reports" },
  { id: "recycle-bin", label: "Recycle Bin" },
  { id: "sites", label: "Sites" },
  { id: "trusts", label: "Trusts" },
  { id: "sysvol", label: "SYSVOL replication" },
  { id: "dc-roles", label: "Domain controller roles" },
] as const;

/**
 * The device page's "Directory" tab: Active Directory on a domain controller (ADR-0075). Everything is read from the
 * controller this page is for, by itself when the tab opens; the last result shows at once. Nothing is copied into EasyRMM. The help-desk actions (unlock, enable, disable,
 * reset a password) are on the users; what the person may do follows their permissions, and the server asks again.
 */
export function DirectoryTab({ device }: { device: Device }) {
  const { can } = useAuth();
  const url = useUrlState();
  const sections = SECTIONS.filter((s) => !("permission" in s) || can(s.permission));
  const section = (sections.find((s) => s.id === url.get("section")) ?? SECTIONS[0]).id;
  // Choosing a section is going somewhere: Back returns to the one before.
  const showSection = (id: string) => url.go({ section: id === "overview" ? null : id });
  const domains = useApi<AdDomains>(`/organizations/${device.organizationId}/ad/domains`, undefined, { staleTime: 30_000 });
  // Which identity a change will be made as (ADR-0125).
  const account = useAdAccountFor(device.id);
  // Both reads start together when the tab opens; each shows its stored result at once and is kept fresh while the tab is open.
  const statusRead = useWinmodRead<DirectoryStatus>(device.id, "active_directory.status", {});
  const healthRead = useWinmodRead<DirectoryHealth>(device.id, "active_directory.health_read", {});
  const status = statusRead.data?.data ?? null;
  const health = healthRead.data?.data ?? null;
  const failureCode = statusRead.data?.failure;
  const failure = failureCode ? (FAILURES[failureCode.code] ?? failureCode.message ?? "The controller did not answer.") : (statusRead.data && !status ? statusRead.data.lost : null);
  const error = statusRead.error;
  const loading = !status && !failure && !error;

  // The domain's writes go through one controller; when it is another computer, this view only reads.
  const mine = domains.data?.domains.find((x) => x.controllers.some((c) => c.deviceId === device.id));
  const chosen = mine?.controllers.find((c) => c.deviceId === mine.chosen);
  const other = chosen && chosen.deviceId !== device.id ? chosen : null;
  const writable = !other;
  const manage = can("ad.manage") && !status?.readOnly && writable;

  return (
    <ModuleTab
      name="Active Directory"
      asOf={status ? (statusRead.data?.finishedAt ?? null) : null}
      refreshing={statusRead.isFetching || healthRead.isFetching}
      loading={loading}
      skeleton={
        <div className="grid grid-cols-1 items-start gap-4 lg:grid-cols-2">
          <SkeletonKeyValue title="Domain" rows={8} />
          <SkeletonKeyValue title="Directory health" rows={4} />
        </div>
      }
      offline={statusRead.data?.offline}
      unavailable={failure ?? undefined}
    >
      <InlineError error={error} />
      {status && (
        <>
          <Alert tone="info">
            Changes are made through this controller, {status.controller}, and reach the others by directory replication, which can
            take a few moments.{" "}
            {account.data?.applies ? (
              <>
                They are made as <strong>{adAccountName(account.data)}</strong>, the stored Active Directory account, and the directory&apos;s own audit log names it; EasyRMM&apos;s audit log records who asked.
              </>
            ) : (
              <>The directory&apos;s own audit log names this computer, not you; EasyRMM&apos;s audit log records who asked.</>
            )}
          </Alert>
          {account.data?.applies && !account.data.ready && (
            <Alert tone="warn" title="Changes are refused for now">
              {SEALED_AD_TEXT}
            </Alert>
          )}
          {status.readOnly && (
            <Alert tone="warn" title="Read-only domain controller">
              Nothing is changed through a read-only controller. Open the tab on a writable one.
            </Alert>
          )}
          {other && (
            <Alert tone="warn" title="Changes go to another controller">
              This domain&apos;s changes are made through {other.name}. Open the Directory view there to change anything; this one only reads.{" "}
              <Link to={`/devices/${other.deviceId}?tab=roles`} className="text-accent underline">
                Go to {other.name}
              </Link>
            </Alert>
          )}
          <div className="lg:grid lg:grid-cols-[12rem_minmax(0,1fr)] lg:items-start lg:gap-5">
            {/* The tab ids carry "ad-", so they are not the ids of the device page's own sections. */}
            <VerticalTabs
              className="hidden lg:flex"
              label="Directory sections"
              tabs={sections.map((s) => ({ id: `ad-${s.id}`, label: s.label }))}
              active={`ad-${section}`}
              onChange={(id) => showSection(id.slice(3))}
            />
            <div className="mb-4 lg:hidden">
              <Select aria-label="Directory section" value={section} onChange={(e) => showSection(e.target.value)}>
                {sections.map((s) => (
                  <option key={s.id} value={s.id}>
                    {s.label}
                  </option>
                ))}
              </Select>
            </div>
            <div role="tabpanel" aria-labelledby={`tab-ad-${section}`} className="flex min-w-0 flex-col gap-4">
              {section === "overview" && (
                <div className="grid grid-cols-1 items-start gap-4 lg:grid-cols-2">
                  <Card title="Domain">
                    <KeyValueList
                      items={[
                        ["Domain", status.domain],
                        ["Forest", status.forest],
                        ["Domain level", status.domainMode],
                        ["Forest level", status.forestMode],
                        ["This controller", status.controller],
                        ["Operations master (PDC emulator)", status.pdcEmulator],
                        [
                          "Recycle Bin",
                          <Badge key="rb" tone={status.recycleBinEnabled ? "ok" : "warn"}>
                            {status.recycleBinEnabled ? "Enabled" : "Off: a deleted object is gone for good"}
                          </Badge>,
                        ],
                        [
                          "Password policy",
                          `At least ${status.passwordPolicy.minLength} characters${status.passwordPolicy.complexity ? ", complexity on" : ""}; ` +
                            (status.passwordPolicy.lockoutThreshold > 0
                              ? `locks out after ${status.passwordPolicy.lockoutThreshold} failed sign-ins`
                              : "no lockout"),
                        ],
                      ]}
                    />
                  </Card>
                  <Card title="Directory health">
                    {health ? (
                      <KeyValueList
                        items={[
                          ...health.checks.map((c): [string, React.ReactNode] => [
                            CHECK_LABEL[c.name] ?? c.name,
                            <span key={c.name} className="flex flex-wrap items-center gap-2">
                              <Badge tone={STATE[c.state].tone}>{STATE[c.state].label}</Badge>
                              <span className="text-xs text-muted">{c.detail}</span>
                            </span>,
                          ]),
                          ...(health.replication.failureCount > 0
                            ? ([
                                [
                                  "Failing since",
                                  health.replication.oldestFailureAt ? formatDateTime(health.replication.oldestFailureAt) : "Not reported",
                                ],
                              ] as [string, React.ReactNode][])
                            : []),
                        ]}
                      />
                    ) : (
                      <p className="text-sm text-muted">{healthRead.data === undefined ? "Reading the health checks…" : "The health checks have not answered."}</p>
                    )}
                  </Card>
                </div>
              )}
              {section === "users" && <UsersCard deviceId={device.id} status={status} writable={writable} />}
              {section === "groups" && <GroupsCard deviceId={device.id} canManage={manage} recycleBin={status.recycleBinEnabled} />}
              {section === "computers" && <ComputersSection deviceId={device.id} organizationId={device.organizationId} canManage={manage} />}
              {section === "units" && <OrgUnitsSection deviceId={device.id} canManage={manage} recycleBin={status.recycleBinEnabled} />}
              {section === "password-policies" && <PasswordPolicySection deviceId={device.id} canManage={manage} />}
              {section === "privileged" && <PrivilegedCard deviceId={device.id} />}
              {section === "reports" && <ReportsSection deviceId={device.id} status={status} writable={writable} />}
              {section === "recycle-bin" && <RecycleBinSection deviceId={device.id} canManage={manage} />}
              {section === "sites" && <SitesSection deviceId={device.id} canManage={manage} />}
              {section === "trusts" && <TrustsSection deviceId={device.id} />}
              {section === "service-accounts" && <GmsaSection deviceId={device.id} domain={status.domain} forest={status.forest} canManage={manage} />}
              {section === "sysvol" && <DfsrSection device={device} />}
              {section === "dc-roles" && <FsmoSection deviceId={device.id} canManage={manage} />}
            </div>
          </div>
        </>
      )}
    </ModuleTab>
  );
}
