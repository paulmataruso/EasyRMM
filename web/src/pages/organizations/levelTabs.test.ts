import { LayoutDashboard } from "lucide-react";
import { describe, expect, it } from "vitest";
import type { Permission } from "../../api/types";
import {
  activeTab,
  LEVEL_TABS,
  visibleTabs,
  type Level,
  type LevelTab,
} from "./levelTabs";

// The tab registry (ADR-0072, S4): order, levels, permission gating at the selection's level, and ?tab= resolution.

const ids = (
  level: Level,
  held: Permission[],
  patchingConfigured = false,
  tabs: readonly LevelTab[] = LEVEL_TABS,
) =>
  visibleTabs(
    { level, can: (p) => held.includes(p), patchingConfigured },
    tabs,
  ).map((t) => t.id);

describe("visibleTabs", () => {
  it("shows Compliance at the organization only, to who may view it (ADR-0078)", () => {
    expect(ids("organization", ["compliance.view"])).toEqual(["overview", "compliance"]);
    expect(ids("site", ["compliance.view"])).toEqual(["overview"]);
    expect(ids("group", ["compliance.view"])).toEqual([]);
    expect(ids("organization", [])).toEqual(["overview"]);
  });

  it("shows Server hardware at a site to whoever may view the site, after Network (ADR-0098)", () => {
    expect(ids("site", ["site.view"])).toEqual(["overview", "server-hardware"]);
    expect(ids("site", ["site.view", "doc.view"], false)).toEqual(["overview", "assets", "documentation", "credentials", "files", "network", "server-hardware"]);
    expect(ids("organization", ["site.view"])).toEqual(["overview"]);
    expect(ids("group", ["site.view"])).toEqual([]);
  });

  it("shows SSH keys at the organization only, to whoever may view devices (the tab itself says no access)", () => {
    expect(ids("organization", ["device.view"])).toContain("ssh-keys");
    expect(ids("organization", [])).not.toContain("ssh-keys");
    expect(ids("site", ["device.view"])).not.toContain("ssh-keys");
    expect(ids("group", ["device.view"])).not.toContain("ssh-keys");
  });

  it("shows only Overview to a viewer with no further permission", () => {
    expect(ids("organization", [])).toEqual(["overview"]);
    expect(ids("site", [])).toEqual(["overview"]);
  });

  it("shows Logs to an organization's manager and to a platform administrator who holds only settings.manage (ADR-0143 M9)", () => {
    expect(ids("organization", ["org.manage"])).toContain("logs");
    expect(ids("organization", ["settings.manage"])).toContain("logs");
    expect(ids("organization", [])).not.toContain("logs");
    expect(ids("site", ["org.manage"])).not.toContain("logs");
    expect(ids("group", ["settings.manage"])).toEqual([]);
  });

  it("orders the organization's tabs and hides what the viewer may not see", () => {
    expect(ids("organization", ["doc.view", "patch.configure"], true)).toEqual([
      "overview",
      "contacts",
      "assets",
      "documentation",
      "credentials",
      "files",
      "network",
      "custom-fields",
      "patching",
    ]);
    expect(ids("organization", ["doc.view"], true)).toEqual([
      "overview",
      "contacts",
      "assets",
      "documentation",
      "credentials",
      "files",
      "network",
      "custom-fields",
    ]);
    expect(ids("organization", ["patch.configure"], true)).toEqual([
      "overview",
      "patching",
    ]);
  });

  it("shows People at the organization only and Install at both, each by its own permission", () => {
    expect(ids("organization", ["user.view", "enrollment.manage", "doc.view"])).toEqual([
      "overview",
      "contacts",
      "assets",
      "documentation",
      "credentials",
      "files",
      "network",
      "custom-fields",
      "people",
      "install",
    ]);
    expect(ids("organization", ["enrollment.manage"])).toEqual(["overview", "install"]);
    expect(ids("site", ["user.view", "enrollment.manage"])).toEqual(["overview", "install"]);
    expect(ids("site", ["user.view"])).toEqual(["overview"]);
  });

  it("puts Alert policies between People and Patching, and Install last", () => {
    expect(
      ids("organization", ["doc.view", "user.view", "monitoring.view", "patch.configure", "enrollment.manage"], true),
    ).toEqual(["overview", "contacts", "assets", "documentation", "credentials", "files", "network", "custom-fields", "people", "alert-policies", "maintenance-windows", "patching", "install"]);
    expect(ids("site", ["monitoring.view", "patch.configure", "enrollment.manage"], true)).toEqual([
      "overview",
      "alert-policies",
      "maintenance-windows",
      "patching",
      "install",
    ]);
  });

  it("shows Contacts at the organization only, and Patching at the site only with the engine set up", () => {
    expect(ids("site", ["doc.view", "patch.configure"], true)).toEqual([
      "overview",
      "assets",
      "documentation",
      "credentials",
      "files",
      "network",
      "patching",
    ]);
    expect(ids("site", ["doc.view", "patch.configure"], false)).toEqual([
      "overview",
      "assets",
      "documentation",
      "credentials",
      "files",
      "network",
    ]);
    expect(ids("organization", ["patch.configure"], false)).toEqual(["overview"]);
  });

  it("shows Windows modules at the organization and the site to whoever may view the organization", () => {
    expect(ids("organization", ["org.view"])).toEqual([
      "overview",
      "windows-modules",
    ]);
    expect(ids("site", ["org.view"])).toEqual(["overview", "windows-modules"]);
  });

  it("puts Windows modules after Patching and before Install (ADR-0072 amendment)", () => {
    const all: Permission[] = ["org.view", "patch.configure", "enrollment.manage", "monitoring.view"];
    expect(ids("organization", all, true).slice(-3)).toEqual(["patching", "windows-modules", "install"]);
    expect(ids("site", all, true).slice(-3)).toEqual(["patching", "windows-modules", "install"]);
  });

  it("checks the permission at the level asked: the same holder differs per level", () => {
    const tabs: LevelTab[] = [
      {
        id: "overview",
        label: "Overview",
        icon: LayoutDashboard,
        permission: null,
        levels: ["organization", "site", "group"],
      },
      {
        id: "x",
        label: "X",
        icon: LayoutDashboard,
        permission: "user.view",
        levels: ["organization", "site"],
      },
    ];
    const at = (level: Level) =>
      visibleTabs(
        {
          level,
          can: (p) => p === "user.view" && level === "organization",
          patchingConfigured: false,
        },
        tabs,
      ).map((t) => t.id);
    expect(at("organization")).toEqual(["overview", "x"]);
    expect(at("site")).toEqual(["overview"]);
    expect(at("group")).toEqual(["overview"]);
  });

  it("keeps ids unique and Overview first", () => {
    expect(new Set(LEVEL_TABS.map((t) => t.id)).size).toBe(LEVEL_TABS.length);
    expect(LEVEL_TABS[0]?.id).toBe("overview");
    expect(LEVEL_TABS.every((t) => t.id === "overview" || t.component)).toBe(
      true,
    );
  });
});

describe("activeTab", () => {
  const visible = visibleTabs({
    level: "organization",
    can: () => true,
    patchingConfigured: true,
  });
  it("honours ?tab= for a shown tab", () => {
    expect(activeTab(visible, "contacts").id).toBe("contacts");
  });
  it("falls back to Overview for no, unknown or hidden tabs", () => {
    expect(activeTab(visible, null).id).toBe("overview");
    expect(activeTab(visible, "nope").id).toBe("overview");
    const site = visibleTabs({
      level: "site",
      can: () => true,
      patchingConfigured: true,
    });
    expect(activeTab(site, "contacts").id).toBe("overview");
  });
});
