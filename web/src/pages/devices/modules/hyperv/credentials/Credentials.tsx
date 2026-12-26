import type { Device } from "../../../../../api/types";
import { Card, InlineError, Spinner } from "../../../../../components/ui";
import { accountText, LEVEL_TITLE, PURPOSE_TITLE, useDeviceSource, useLevelSource, useResolved, type Purpose } from "./accounts";
import { LevelEditor } from "./LevelEditor";

/** What a session uses when no account applies, said where the person looks for the account. */
const NONE_TEXT: Record<Purpose, string> = {
  host: "None. The console makes a temporary account on the host for each session.",
  guest: "None. Remote desktop asks for a user name and password.",
};

/** The account a session would use for one purpose: the first the server resolves, and where it is kept. */
function InUse({ device, purpose }: { device: Device; purpose: Purpose }) {
  const q = useResolved(device.id, purpose);
  const first = q.data?.candidates[0];
  return (
    <div className="flex flex-col gap-0.5 text-sm">
      <span className="font-medium text-fg">{PURPOSE_TITLE[purpose]}</span>
      {q.isPending ? (
        <Spinner />
      ) : q.isError ? (
        <InlineError error={q.error} />
      ) : first ? (
        <span>
          <span className="font-mono text-xs">{accountText(first)}</span>
          <span className="text-muted">
            {" "}
            · {first.label} · {first.level === "device" ? "kept on this computer" : `inherited from ${LEVEL_TITLE[first.level].toLowerCase()} ${first.levelName}`}
          </span>
        </span>
      ) : (
        <span className="text-muted">{NONE_TEXT[purpose]}</span>
      )}
    </div>
  );
}

/**
 * The Hyper-V tab's Credentials section: which account a console and a remote desktop session would sign in with now, and the
 * accounts kept at each level that decides it (this host, its group, its site, its organization). The lowest level wins, and a
 * person's own account wins over the shared one at the same level. Nothing here shows a password.
 */
export function Credentials({ device }: { device: Device }) {
  return (
    <div className="flex flex-col gap-4">
      <Card title="In use for this host">
        <div className="flex flex-col gap-3">
          <InUse device={device} purpose="host" />
          <InUse device={device} purpose="guest" />
          <p className="text-xs text-muted">The lowest level that has an account wins: this computer, then its group, its site and its organization. Your own account wins over the shared one at the same level.</p>
        </div>
      </Card>
      <HostLevel device={device} />
      {device.deviceGroupId && <GroupLevel groupId={device.deviceGroupId} name={device.deviceGroupName ?? "group"} />}
      <SiteLevel siteId={device.siteId} name={device.siteName} />
      <OrganizationLevel orgId={device.organizationId} name={device.organizationName} />
    </div>
  );
}

function HostLevel({ device }: { device: Device }) {
  return <LevelEditor source={useDeviceSource(device)} />;
}
function GroupLevel({ groupId, name }: { groupId: string; name: string }) {
  return <LevelEditor source={useLevelSource("group", groupId, name)} />;
}
function SiteLevel({ siteId, name }: { siteId: string; name: string }) {
  return <LevelEditor source={useLevelSource("site", siteId, name)} />;
}
function OrganizationLevel({ orgId, name }: { orgId: string; name: string }) {
  return <LevelEditor source={useLevelSource("organization", orgId, name)} />;
}

/** The accounts of one organization, site or group for one purpose, as a card of its own. */
function PurposeCard({ level, id, name, purpose }: { level: "organization" | "site" | "group"; id: string; name: string; purpose: Purpose }) {
  return <LevelEditor source={useLevelSource(level, id, name)} purpose={purpose} />;
}

/**
 * The saved accounts of one organization, site or group: remote desktop accounts, and the Hyper-V host accounts in a second
 * card. The Credentials tab of an organization and a site, and the Remote access tab of a group (which has no Credentials
 * tab), show these.
 */
export function AccountCards(props: { level: "organization" | "site" | "group"; id: string; name: string }) {
  return (
    <>
      <PurposeCard {...props} purpose="guest" />
      <PurposeCard {...props} purpose="host" />
    </>
  );
}
