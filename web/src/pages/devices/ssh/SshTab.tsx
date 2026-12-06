import type { Device } from "../../../api/types";
import { KeystoreNotice } from "../../../components/keystore/KeystoreNotice";
import { RevertBanner } from "../../../components/RevertBanner";
import { Alert, Card, ErrorState, Segmented, Spinner } from "../../../components/ui";
import { useUrlState } from "../../../lib/urlState";
import { OFFLINE_TEXT } from "../modules/winmod";
import { AuthKeysPanel } from "./AuthKeysPanel";
import { HostKeysPanel } from "./HostKeysPanel";
import { KeyPairsPanel } from "./KeyPairsPanel";
import { OverviewPanel } from "./OverviewPanel";
import { SettingsPanel } from "./SettingsPanel";
import { sshFailureText, useSshKeystore, useSshRead } from "./sshApi";
import type { SshStatus } from "./sshTypes";

const SECTIONS = [
  { value: "overview", label: "Overview" },
  { value: "settings", label: "Settings" },
  { value: "keys", label: "Authorized keys" },
  { value: "host", label: "Host keys" },
  { value: "pairs", label: "Key pairs" },
] as const;
type Section = (typeof SECTIONS)[number]["value"];

/** What every panel of the tab is given. */
export interface SshPanelProps {
  device: Device;
  status: SshStatus;
  /** The caller may change sshd and keys here (device.harden). */
  canChange: boolean;
  /** The keystore can seal a new key now; undefined while it is read. */
  canSeal: boolean;
  /** The keystore can read a stored key back now. */
  canOpen: boolean;
}

/**
 * A Linux computer's SSH (ADR-0102): sshd's settings with the file each comes from, the accounts' authorized keys, the
 * host keys and the accounts' key pairs, with their backup in the keystore. Every sshd change is previewed first, then
 * armed on the computer, and the banner above keeps or puts it back. Reading needs device.view, changing device.harden.
 */
export function SshTab({ device }: { device: Device }) {
  const url = useUrlState();
  const requested = url.get("ssh");
  const section: Section = SECTIONS.some((s) => s.value === requested) ? (requested as Section) : "overview";
  const status = useSshRead<SshStatus>(device.id, "status");
  const keystore = useSshKeystore(device.organizationId);

  if (status.isPending) return <Spinner />;
  if (status.isError) return <ErrorState error={status.error} onRetry={() => void status.refetch()} />;
  const read = status.data;
  const s = read.data;

  return (
    <div className="flex flex-col gap-4" data-testid="ssh-tab">
      <KeystoreNotice organizationId={device.organizationId} />
      <RevertBanner deviceId={device.id} />
      {read.offline && <Alert tone="warn">{OFFLINE_TEXT} What shows is the last answer.</Alert>}
      {read.failure && <Alert tone="danger" title="sshd could not be read">{sshFailureText(read.failure)}</Alert>}
      {read.lost && !s && <Alert tone="warn">{read.lost}</Alert>}
      {!s ? (
        !read.failure && !read.lost && <Card><p className="text-sm text-muted">Reading sshd on this computer…</p></Card>
      ) : (
        <>
          {!s.canRevert && (
            <Alert tone="warn" title="Changes to sshd are not offered here">
              This computer cannot put a change back by itself (it has no systemd, or it is a container), so sshd's settings and host keys are shown but not changed.
            </Alert>
          )}
          <Segmented<Section> label="SSH section" options={[...SECTIONS]} value={section} onChange={(v) => url.set({ ssh: v === "overview" ? null : v })} />
          <Panel
            section={section}
            props={{
              device,
              status: s,
              canChange: device.canHarden,
              canSeal: keystore?.canSeal ?? false,
              canOpen: keystore?.canOpen ?? false,
            }}
          />
        </>
      )}
    </div>
  );
}

function Panel({ section, props }: { section: Section; props: SshPanelProps }) {
  switch (section) {
    case "overview":
      return <OverviewPanel {...props} />;
    case "settings":
      return <SettingsPanel {...props} />;
    case "keys":
      return <AuthKeysPanel {...props} />;
    case "host":
      return <HostKeysPanel {...props} />;
    case "pairs":
      return <KeyPairsPanel {...props} />;
  }
}
