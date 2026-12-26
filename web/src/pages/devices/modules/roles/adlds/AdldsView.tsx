import type { ReactNode } from "react";
import type { Device } from "../../../../../api/types";
import { Badge, Card, EmptyState, InlineError, KeyValueList } from "../../../../../components/ui";
import { formatDate, formatSize } from "../../../../../lib/format";
import { ModuleTab } from "../../ModuleTab";
import { SkeletonKeyValue } from "../../skeletons";
import { failureText, useWinmodRead } from "../../winmod";
import type { AdldsInstance, AdldsInstances } from "./types";

/** A certificate with fewer days left than this is flagged. */
const WARN_DAYS = 30;
const DAY = 24 * 60 * 60 * 1000;

/** The AD LDS instances on a computer (ADR-0139). Nothing here changes anything. */
export function AdldsView({ device }: { device: Device }) {
  const read = useWinmodRead<AdldsInstances>(device.id, "adlds.instance_list", {});
  const list = read.data?.data ?? null;
  const failure = read.data?.failure;
  const lost = read.data?.lost;

  return (
    <ModuleTab
      name="AD LDS"
      asOf={list ? (read.data?.finishedAt ?? null) : null}
      refreshing={read.isFetching}
      loading={!list && !failure && !lost && !read.error}
      skeleton={<SkeletonKeyValue title="Instance" rows={6} />}
      offline={read.data?.offline}
      unavailable={failure ? failureText(failure) : (lost ?? undefined)}
    >
      <InlineError error={read.error} />
      {list && list.instances.length === 0 && (
        <Card>
          <EmptyState compact title="No instances">The AD LDS role is installed, but no instance has been set up.</EmptyState>
        </Card>
      )}
      {list?.instances.map((i) => <InstanceCard key={i.name} instance={i} />)}
      {list?.truncated && <p className="text-xs text-muted">Only the first 20 instances are shown.</p>}
    </ModuleTab>
  );
}

function InstanceCard({ instance: i }: { instance: AdldsInstance }) {
  const running = i.serviceState === "running";
  return (
    <Card title={i.name} actions={<Badge tone={running ? "ok" : "danger"}>{i.serviceState}</Badge>}>
      {!running && <p className="mb-2 text-sm text-muted">The service is not running, so partitions, replicas and the certificate were not read.</p>}
      <KeyValueList
        items={[
          ["LDAP port", String(i.ldapPort)],
          ["SSL port", String(i.sslPort)],
          ["Service account", i.serviceAccount || "—"],
          ["Data folder", <Folder key="d" path={i.dataPath} bytes={i.dataBytes} />],
          ["Log folder", <Folder key="l" path={i.logPath} bytes={i.logBytes} />],
          ...(running
            ? ([
                ["Partitions", <Partitions key="p" instance={i} />],
                ["Replicas", <Replicas key="r" instance={i} />],
                ["SSL certificate", <Certificate key="c" instance={i} />],
              ] as [string, ReactNode][])
            : []),
        ]}
      />
    </Card>
  );
}

function Folder({ path, bytes }: { path: string; bytes: number | null }) {
  return (
    <span className="break-all">
      {path || "—"}
      {bytes !== null && <span className="text-muted"> ({formatSize(bytes)})</span>}
    </span>
  );
}

function Lines({ values }: { values: string[] }) {
  return (
    <ul>
      {values.map((v) => (
        <li key={v} className="break-all">{v}</li>
      ))}
    </ul>
  );
}

function Partitions({ instance: i }: { instance: AdldsInstance }) {
  if (i.directoryRead !== "ok") return <>The instance did not answer.</>;
  return i.partitions.length ? <Lines values={i.partitions} /> : <>None</>;
}

function Replicas({ instance: i }: { instance: AdldsInstance }) {
  if (i.replicaRead === "unreadable") return <>Not known: this computer&apos;s account may not read the instance&apos;s settings.</>;
  if (i.replicaRead !== "ok") return <>Not known</>;
  return i.replicas.length ? <Lines values={i.replicas} /> : <>None (does not replicate)</>;
}

function Certificate({ instance: i }: { instance: AdldsInstance }) {
  const c = i.certificate;
  if (c.state === "none") return <Badge tone="warn">No usable certificate</Badge>;
  if (c.state !== "present" || !c.expires) return <>Not known</>;
  const days = Math.floor((new Date(c.expires).getTime() - Date.now()) / DAY);
  return (
    <span className="flex flex-wrap items-center gap-2">
      <span>
        Expires {formatDate(c.expires)} <span className="break-all text-muted">({c.subject})</span>
      </span>
      {days < 0 ? <Badge tone="danger">Expired</Badge> : days < WARN_DAYS && <Badge tone="warn">{days} days left</Badge>}
    </span>
  );
}
