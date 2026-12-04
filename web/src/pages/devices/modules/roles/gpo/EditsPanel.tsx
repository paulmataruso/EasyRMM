import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Alert, Card, Segmented } from "../../../../../components/ui";
import { AppLockerPanel } from "./AppLockerPanel";
import { AuditPolicy, Scripts } from "./AuditScriptsPanel";
import { FirewallPanel } from "./FirewallPanel";
import { NetworkPolicyPanel } from "./NetworkPolicyPanel";
import { RedirectionPanel } from "./RedirectionPanel";
import { PreferencesPanel } from "./PreferencesPanel";
import { SecurityAccess, SecuritySettings } from "./SecurityPanel";
import type { Gpo } from "./types";

type Tab = "security" | "access" | "audit" | "scripts" | "firewall" | "network" | "applocker" | "redirection" | "preferences";

/**
 * Security Settings, audit policy, scripts, the firewall, network policy (QoS, name resolution, connection security) and Preferences of a GPO (ADR-0083 section 4). No Group Policy command edits the first three, so a change is made the
 * way Microsoft's own security baselines are applied: the GPO is backed up, the files are changed in the copy, and the copy is imported.
 * EasyRMM never writes SYSVOL itself. Each change shows the lines it changes, keeps a backup, and is read back afterwards.
 */
export function EditsPanel({ device, gpo, writable, canEdit }: { device: Device; gpo: Gpo; writable: boolean; canEdit: boolean }) {
  const [tab, setTab] = useState<Tab>("security");
  const can = canEdit && writable;
  return (
    <Card title="Security settings, audit policy, scripts, firewall and preferences">
      <div className="flex flex-col gap-3">
        <Segmented
          label="Area"
          value={tab}
          onChange={setTab}
          options={[
            { value: "security", label: "Security options" },
            { value: "access", label: "Groups, services, permissions" },
            { value: "audit", label: "Audit policy" },
            { value: "scripts", label: "Scripts" },
            { value: "firewall", label: "Firewall" },
            { value: "network", label: "Network policy" },
            { value: "applocker", label: "AppLocker" },
            { value: "redirection", label: "Folder redirection" },
            { value: "preferences", label: "Preferences" },
          ]}
        />
        {!can && <Alert tone="info">Changes need the Group Policy manage permission, and the controller the domain&apos;s changes go through.</Alert>}
        {tab === "security" && <SecuritySettings device={device} gpo={gpo} canEdit={can} />}
        {tab === "access" && <SecurityAccess device={device} gpo={gpo} canEdit={can} />}
        {tab === "audit" && <AuditPolicy device={device} gpo={gpo} canEdit={can} />}
        {tab === "scripts" && <Scripts device={device} gpo={gpo} canEdit={can} />}
        {tab === "firewall" && <FirewallPanel device={device} gpo={gpo} canEdit={can} />}
        {tab === "network" && <NetworkPolicyPanel device={device} gpo={gpo} canEdit={can} />}
        {tab === "applocker" && <AppLockerPanel device={device} gpo={gpo} canEdit={can} />}
        {tab === "redirection" && <RedirectionPanel device={device} gpo={gpo} canEdit={can} />}
        {tab === "preferences" && <PreferencesPanel device={device} gpo={gpo} canEdit={can} />}
      </div>
    </Card>
  );
}
