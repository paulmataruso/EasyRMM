import { describe, expect, it, vi } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DeviceRole, DeviceRoles } from "../../../../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../../../../test/fakeApi";
import { device, history, inventory, metrics } from "../../../../../test/fixtures";
import { renderApp } from "../../../../../test/render";
import { dnToPath, versionText } from "./gpoText";
import { elementError, initialValues, scopeFor, wireValues, type AdmxStatus, type Policy } from "./admx";
import { boxValue, multiItems, registryKeyError, registryNameError, registryValueError, wireValue } from "./registry";
import type { Gpo, GpoBackup, GpoDetail, GpoPage, GpoReport, GpoRequest, GpoStatus, LinkTree, WmiFilters } from "./types";

// The Group Policy view of the Roles tab (ADR-0083, slice 1).

const AGENT = {
  version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-26T10:00:00Z",
  enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null,
};
const DC = device("d1", "DC1", { platform: "windows", osDescription: "Windows Server 2025", agent: AGENT });
const role: DeviceRole = { name: "gpmc", state: "present", module: "group_policy", label: "Group Policy", enabled: true };
const roles: DeviceRoles = { known: true, reportedAt: "2026-11-26T10:00:00Z", roles: [role] };
const base = ["org.view", "site.view", "device.view"] as const;
const ALL = [...base, "gpo.view", "gpo.edit", "gpo.link", "gpo.manage"] as const;

const ver = (n: number) => ({ directory: n, sysvol: n });
const gpo = (id: string, name: string, extra: Partial<Gpo> = {}): Gpo => ({
  id, name, status: "AllSettingsEnabled", description: "", owner: "CORP\\Domain Admins", created: null, modified: "2026-03-02T14:01:09Z",
  computer: ver(3), user: ver(0), wmiFilter: "", default: false, linkCount: 1, links: [], ...extra,
});
const BASELINE = gpo("11111111-1111-1111-1111-111111111111", "Workstation baseline");
const DEFAULT = gpo("31b2f340-016d-11d2-945f-00c04fb984f9", "Default Domain Policy", { default: true });
const ORPHAN = gpo("22222222-2222-2222-2222-222222222222", "Old experiment", { linkCount: 0 });
const STATUS: GpoStatus = { domain: "corp.test", domainDn: "DC=corp,DC=test", controller: "dc1.corp.test", gpoCount: 3, empty: 1, unlinked: 1, targets: 4 };
const PAGE: GpoPage = { total: 3, offset: 0, next: null, walked: true, items: [BASELINE, DEFAULT, ORPHAN] };
const DETAIL: GpoDetail = {
  ...BASELINE,
  reportLinks: [{ name: "Workstations", path: "corp.test/Computers/Workstations", enabled: true, enforced: false, sensitive: false }],
  trustees: [
    { name: "Authenticated Users", sid: "S-1-5-11", type: "well_known", permission: "GpoApply", inherited: false, denied: false, apply: true },
    { name: "Domain Admins", sid: "S-1-5-21-1-2-3-512", type: "group", permission: "GpoEditDeleteModifySecurity", inherited: false, denied: false, apply: false },
  ],
};
const TREE: LinkTree = {
  domain: "corp.test", total: 2, offset: 0, next: null,
  targets: [
    { dn: "DC=corp,DC=test", name: "corp.test", kind: "domain", sensitive: true, inheritanceBlocked: false, links: [{ gpoId: DEFAULT.id, gpoName: DEFAULT.name, target: "DC=corp,DC=test", targetName: "corp.test", kind: "domain", enabled: true, enforced: false, order: 1 }] },
    { dn: "OU=Workstations,DC=corp,DC=test", name: "Workstations", kind: "ou", sensitive: false, inheritanceBlocked: true,
      links: [{ gpoId: BASELINE.id, gpoName: BASELINE.name, target: "OU=Workstations,DC=corp,DC=test", targetName: "Workstations", kind: "ou", enabled: true, enforced: false, order: 1 }] },
  ],
};
const REPORT: GpoReport = {
  id: BASELINE.id, name: BASELINE.name, created: "", modified: "2026-03-02T14:01:09", links: [], truncated: false, settings: 4, total: 4,
  findings: ["A Group Policy Preferences item holds a stored password (cpassword)."],
  computer: {
    enabled: true, version: ver(3),
    extensions: [
      { name: "Registry", kind: "RegistrySettings", noApi: false, note: "", settings: [{ label: "Turn off Windows Defender Antivirus", state: "Disabled", children: [{ label: "Category", value: "Windows Components/Microsoft Defender Antivirus" }] }] },
      { name: "Software Installation", kind: "SoftwareInstallationSettings", noApi: true, note: "Read-only here: no supported API changes this. Use the Group Policy Management Console.", settings: [{ label: "Contoso Viewer 2.1", children: [{ label: "Deployment Type", value: "Assigned" }] }] },
    ],
  },
  user: { enabled: false, version: ver(0), extensions: [] },
};
const WMI: WmiFilters = { filters: [{ id: "f1", name: "Laptops", description: "", queries: ["root\\CIMv2;SELECT * FROM Win32_Battery"] }] };
const BACKUP: GpoBackup = {
  id: "b1", backupId: "33333333-3333-3333-3333-333333333333", gpoId: BASELINE.id, gpoName: BASELINE.name, kind: "automatic", action: "group_policy.gpo_rename",
  actorLabel: "admin@example.com", reason: "Tidy up the name", size: 9000, sha256: "a".repeat(64), computerVersion: 3, userVersion: 0, createdAt: "2026-11-26T09:00:00Z", parts: 1,
};
const REQUEST: GpoRequest = {
  id: "r1", deviceId: "d1", action: "group_policy.link_add", label: "Link a GPO", params: { id: BASELINE.id, target: "DC=corp,DC=test", reason: "Baseline everywhere" },
  sensitivity: "sensitive_link", summary: "Link a GPO: Workstation baseline", reason: "Baseline everywhere", status: "pending", requestedBy: "u2", requestedLabel: "ann@example.com",
  createdAt: "2026-11-26T09:30:00Z", expiresAt: "2026-11-27T09:30:00Z", decidedLabel: "", decidedReason: "", decidedAt: null, runId: null, canDecide: true,
};

const NOT_LOADED: AdmxStatus = { source: "", lang: "", languages: [], langFound: true, total: 0, listed: 0, stored: 0, listNext: null, next: null, ready: false, hash: "" };
const LOADED: AdmxStatus = { ...NOT_LOADED, source: "controller", lang: "en-US", languages: ["en-US"], total: 6, listed: 6, stored: 6, ready: true, hash: "h".repeat(64) };
const NTP: Policy = {
  id: "Microsoft.Policies.WindowsTimeService:W32TIME_POLICY_CONFIGURE_NTPCLIENT", name: "W32TIME_POLICY_CONFIGURE_NTPCLIENT", class: "Machine", display: "Configure Windows NTP Client",
  explain: "This policy setting specifies a set of parameters.", category: "x:W32TIME_TIMEPROVIDERS", supportedOn: "At least Windows XP", key: "Software\\Policies\\Microsoft\\W32time\\Parameters",
  elements: [
    { id: "W32TIME_NtpServer", type: "text", label: "NtpServer", maxLength: 1023 },
    { id: "W32TIME_Type", type: "enum", label: "Type", items: [{ display: "NoSync", value: { type: "String", str: "NoSync" } }, { display: "NTP", value: { type: "String", str: "NTP" } }] },
    { id: "W32TIME_Poll", type: "decimal", label: "SpecialPollInterval", min: 1, max: 4294967295, default: 3600 },
  ],
};

type Results = Record<string, unknown>;
function routes(session: ReturnType<typeof sessionView>, results: Results, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(session),
    "GET /devices/:id": ok(DC),
    "GET /devices/:id/roles": ok(roles),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [] }),
    "GET /devices/:id/defender": fail(404, "not_found", "none"),
    "GET /devices/:id/gpo/backups": ok([BACKUP]),
    "GET /devices/:id/gpo/admx/status": ok(NOT_LOADED),
    "GET /organizations/:id/gpo/requests": ok([REQUEST]),
    "GET /organizations/:id/gpo/settings": ok({ approvalSensitive: true, approvalAll: false }),
    // A stored result is shown at once, and no run is started.
    "POST /devices/:id/winmod-read/:action": (req: { params: Record<string, string> }) =>
      ok({ action: req.params.action, takenAt: "2026-11-26T10:00:00Z", stale: false, data: results[req.params.action!] ?? null, refreshing: false, offline: false }),
    "POST /devices/:id/winmod/:action": (req: { params: Record<string, string> }) =>
      ok({ jobId: "j", runId: req.params.action, action: req.params.action, status: "queued", expiresAt: "2026-11-26T11:00:00Z" }),
    "GET /winmod/runs/:id": (req: { params: Record<string, string> }) =>
      ok({ runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ok: true, data: { summary: "done" } }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}
const RESULTS: Results = {
  "group_policy.status": STATUS, "group_policy.gpo_list": PAGE, "group_policy.gpo_get": DETAIL, "group_policy.link_tree": TREE,
  "group_policy.wmi_filters": WMI, "group_policy.gpo_report": REPORT,
};
const admin = sessionView({ isSuperAdmin: false, permissions: [...ALL] });
const winmod = (api: ReturnType<typeof installFakeApi>, action: string) => api.callsTo("POST /devices/:id/winmod/:action").find((c) => c.params.action === action);

/** Opens a place of the editor's tree by its name: the filter opens every branch above a match, so no branch needs clicking open. */
async function goto(label: string, nth = 0) {
  const box = await screen.findByLabelText("Filter group policy tree");
  await userEvent.clear(box);
  await userEvent.type(box, label);
  const tree = screen.getByRole("tree", { name: "Group Policy tree" });
  const item = within(tree).getAllByRole("treeitem").filter((i) => i.querySelector("span.truncate")?.textContent === label)[nth];
  if (!item) throw new Error(`no place named ${label} in the tree`);
  await userEvent.click(item);
  await userEvent.clear(box);
}

/** Opens the editor of the Workstation baseline from its row. */
async function edit(row: HTMLElement) {
  await userEvent.click(within(row).getByRole("button", { name: "Edit" }));
  await screen.findByRole("tree", { name: "Group Policy tree" });
}

async function open() {
  renderApp("/devices/d1?tab=roles");
  await screen.findByRole("tab", { name: "Roles" });
  return (await screen.findByText("Workstation baseline", { selector: "td" })).closest("tr")!;
}

describe("the Group Policy helpers", () => {
  it("writes a version pair, and a readable path for a distinguished name", () => {
    expect(versionText(ver(3))).toBe("3");
    expect(versionText({ directory: 4, sysvol: 3 })).toBe("4 / 3");
    expect(dnToPath("OU=East,OU=Sales,DC=corp,DC=test")).toBe("corp.test/Sales/East");
  });
});

describe("the registry editor's checks", () => {
  it("accepts a key under the hive that goes with the scope and refuses the rest", () => {
    expect(registryKeyError("computer", "HKLM\\Software\\Policies\\Contoso")).toBe("");
    expect(registryKeyError("user", "HKCU\\Software\\X")).toBe("");
    expect(registryKeyError("computer", "HKCU\\Software\\X")).toMatch(/HKLM/);
    expect(registryKeyError("computer", "HKLM\\Software\\\\X")).toMatch(/empty/);
    expect(registryKeyError("computer", "HKLM\\Soft|ware")).toMatch(/cannot hold/);
    expect(registryKeyError("computer", `HKLM${"\\a".repeat(17)}`)).toMatch(/16 levels/);
    expect(registryNameError("")).toMatch(/name/);
    expect(registryNameError("a\\b")).toMatch(/cannot hold/);
    expect(registryNameError("Do not run")).toBe("");
  });
  it("checks a value against its type, as the server does", () => {
    expect(registryValueError("DWord", "4294967295")).toBe("");
    expect(registryValueError("DWord", "4294967296")).toMatch(/DWord/);
    expect(registryValueError("DWord", "-1")).toMatch(/DWord/);
    expect(registryValueError("QWord", "18446744073709551616")).toMatch(/QWord/);
    expect(registryValueError("Binary", "0A1b")).toBe("");
    expect(registryValueError("Binary", "0A1")).toMatch(/hexadecimal/);
    expect(registryValueError("MultiString", "a\nb|c")).toMatch(/cannot hold/);
    expect(registryValueError("String", "x".repeat(2001))).toMatch(/2000/);
  });
  it("sends a multi-string as its items joined by a bar, and shows it as lines", () => {
    expect(multiItems("a\n\nb\r\nc")).toEqual(["a", "b", "c"]);
    expect(wireValue("MultiString", "a\nb")).toBe("a|b");
    expect(wireValue("String", "a\nb")).toBe("a\nb");
    expect(boxValue("MultiString", "a|b")).toBe("a\nb");
  });
});

describe("the Group Policy view", () => {
  it("shows the GPOs from the stored result with no read button, and the card of counts", async () => {
    installFakeApi(routes(admin, RESULTS));
    const row = await open();
    expect(screen.queryByRole("button", { name: /Read now/ })).toBeNull();
    expect(within(row).getByText("Enabled")).toBeInTheDocument();
    const def = screen.getByText("Default Domain Policy", { selector: "td" }).closest("tr")!;
    expect(within(def).getByText("Default")).toBeInTheDocument();
    expect(within(screen.getByText("Old experiment", { selector: "td" }).closest("tr")!).getByText("None")).toBeInTheDocument();
    expect(screen.getByText("Not linked anywhere")).toBeInTheDocument();
  });

  it("shows a skeleton until the first result", async () => {
    installFakeApi(routes(admin, {}));
    renderApp("/devices/d1?tab=roles");
    await screen.findByRole("tab", { name: "Roles" });
    expect((await screen.findAllByRole("status")).length).toBeGreaterThan(0);
  });

  it("renames a GPO with a typed reason, the versions it was read at, and a step-up handled by the client", async () => {
    const api = installFakeApi(routes(admin, RESULTS));
    const row = await open();
    await userEvent.click(within(row).getByRole("button", { name: "Details" }));
    const detail = await screen.findByRole("dialog", { name: "Workstation baseline" });
    await userEvent.click(await within(detail).findByRole("button", { name: "Rename" }));
    const dialog = await screen.findByRole("dialog", { name: /Rename Workstation baseline/ });
    const go = within(dialog).getByRole("button", { name: "Rename" });
    await userEvent.clear(within(dialog).getByLabelText(/New name/));
    await userEvent.type(within(dialog).getByLabelText(/New name/), "Workstation baseline 2");
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/Why/), "Align the name with the policy");
    await userEvent.click(go);
    await waitFor(() => expect(winmod(api, "group_policy.gpo_rename")).toBeTruthy());
    expect(winmod(api, "group_policy.gpo_rename")!.body).toEqual({
      params: { id: BASELINE.id, newName: "Workstation baseline 2", expectComputerVersion: 3, expectUserVersion: 0, reason: "Align the name with the policy" },
    });
  });

  it("deletes only with the GPO's name typed, and never offers delete or rename on a Default policy", async () => {
    const api = installFakeApi(routes(admin, { ...RESULTS, "group_policy.gpo_get": { ...DETAIL, ...DEFAULT, reportLinks: [], trustees: [] } }));
    await open();
    const def = screen.getByText("Default Domain Policy", { selector: "td" }).closest("tr")!;
    await userEvent.click(within(def).getByRole("button", { name: "Details" }));
    const detail = await screen.findByRole("dialog", { name: "Default Domain Policy" });
    expect(await within(detail).findByRole("button", { name: "Status" })).toBeInTheDocument();
    expect(within(detail).queryByRole("button", { name: "Delete" })).toBeNull();
    expect(within(detail).queryByRole("button", { name: "Rename" })).toBeNull();
    expect(winmod(api, "group_policy.gpo_delete")).toBeUndefined();
  });

  it("confirms a delete by the typed name", async () => {
    const api = installFakeApi(routes(admin, RESULTS));
    const row = await open();
    await userEvent.click(within(row).getByRole("button", { name: "Details" }));
    const detail = await screen.findByRole("dialog", { name: "Workstation baseline" });
    await userEvent.click(await within(detail).findByRole("button", { name: "Delete" }));
    const dialog = await screen.findByRole("dialog", { name: /Delete Workstation baseline/ });
    const go = within(dialog).getByRole("button", { name: "Delete GPO" });
    await userEvent.type(within(dialog).getByLabelText(/Why/), "It is replaced by the new baseline");
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/Type/), "Workstation baseline");
    await userEvent.click(go);
    await waitFor(() => expect(winmod(api, "group_policy.gpo_delete")).toBeTruthy());
    expect(winmod(api, "group_policy.gpo_delete")!.body).toMatchObject({ confirm: "group_policy.gpo_delete:Workstation baseline", params: { id: BASELINE.id, name: "Workstation baseline" } });
  });

  it("offers a request for approval when the server says a second person must approve", async () => {
    const api = installFakeApi(
      routes(admin, RESULTS, {
        "POST /devices/:id/winmod/:action": fail(409, "approval_required", "A change at the domain root, the Domain Controllers OU or a site, or to a GPO linked there, needs a second person to approve it."),
        "POST /devices/:id/gpo/requests": ok(REQUEST),
      }),
    );
    const row = await open();
    await userEvent.click(within(row).getByRole("button", { name: "Details" }));
    const detail = await screen.findByRole("dialog", { name: "Workstation baseline" });
    await userEvent.click(await within(detail).findByRole("button", { name: "Link…" }));
    const dialog = await screen.findByRole("dialog", { name: /Link Workstation baseline/ });
    await userEvent.type(within(dialog).getByLabelText(/Link to/), "DC=corp,DC=test");
    await userEvent.type(within(dialog).getByLabelText(/Why/), "Baseline for every computer");
    await userEvent.click(within(dialog).getByRole("button", { name: "Link" }));
    await userEvent.click(await within(dialog).findByRole("button", { name: "Ask for approval" }));
    expect(await screen.findByText(/A second administrator who may edit Group Policy must approve/)).toBeInTheDocument();
    expect(api.callsTo("POST /devices/:id/gpo/requests")[0]!.body).toMatchObject({ action: "group_policy.link_add", params: { target: "DC=corp,DC=test", reason: "Baseline for every computer" } });
  });

  it("opens the editor from the row, shows the findings, and says once why an area is read-only", async () => {
    installFakeApi(routes(admin, RESULTS));
    await edit(await open());
    expect(await screen.findByText(/stored password \(cpassword\)/)).toBeInTheDocument();
    await goto("Software Settings");
    expect(await screen.findByText("Contoso Viewer 2.1")).toBeInTheDocument();
    expect(screen.getAllByText(/Read-only here: no supported API changes this/)).toHaveLength(1);
    expect(screen.queryByText("This list is read-only")).toBeNull();
    expect(screen.queryByRole("button", { name: /^New/ })).toBeNull();
  });

  it("lists the registry policies under a key and changes one, with the versions it was read at", async () => {
    const list = {
      scope: "computer", key: "HKLM\\Software\\Policies\\Contoso", truncated: false,
      entries: [{ key: "HKLM\\Software\\Policies\\Contoso", name: "Mode", type: "DWord", value: "1", state: "Set" }],
    };
    const api = installFakeApi(routes(admin, { ...RESULTS, "group_policy.reg_list": list }));
    await edit(await open());
    await goto("Registry policies and preferences");
    const key = await screen.findByLabelText("Show the values under this key");
    await userEvent.clear(key);
    await userEvent.type(key, "HKLM\\Software\\Policies\\Contoso");
    await userEvent.click(screen.getByRole("button", { name: "Show" }));
    const entry = (await screen.findByText("Mode", { selector: "td" })).closest("tr")!;
    await userEvent.click(within(entry).getByRole("button", { name: "Change" }));
    const dialog = await screen.findByRole("dialog", { name: /Change the registry policy Mode/ });
    const go = within(dialog).getByRole("button", { name: "Save" });
    await userEvent.clear(within(dialog).getByLabelText("Value"));
    await userEvent.type(within(dialog).getByLabelText("Value"), "7");
    await userEvent.type(within(dialog).getByLabelText(/Why/), "Switch the pilot to mode seven");
    await userEvent.click(go);
    await waitFor(() => expect(winmod(api, "group_policy.reg_set")).toBeTruthy());
    expect(winmod(api, "group_policy.reg_set")!.body).toEqual({
      params: {
        id: BASELINE.id, scope: "computer", key: "HKLM\\Software\\Policies\\Contoso", valueName: "Mode", type: "DWord", value: "7",
        expectComputerVersion: 3, expectUserVersion: 0, reason: "Switch the pilot to mode seven",
      },
    });
  });

  it("refuses a value that does not suit its type before it asks, and sends a preference with its action", async () => {
    const api = installFakeApi(routes(admin, RESULTS));
    await edit(await open());
    await goto("Registry policies and preferences");
    await userEvent.click(await screen.findByRole("button", { name: "New registry preference" }));
    const dialog = await screen.findByRole("dialog", { name: /Add a registry preference/ });
    const keyBox = within(dialog).getByLabelText(/^Key/);
    await userEvent.clear(keyBox);
    await userEvent.type(keyBox, "HKLM\\Software\\Policies\\Contoso");
    await userEvent.type(within(dialog).getByLabelText(/^Value name/), "Level");
    await userEvent.selectOptions(within(dialog).getByLabelText("Type"), "DWord");
    await userEvent.type(within(dialog).getByLabelText("Value"), "banana");
    await userEvent.type(within(dialog).getByLabelText(/Why/), "Set the default level once");
    const go = within(dialog).getByRole("button", { name: "Save" });
    expect(go).toBeDisabled();
    expect(within(dialog).getByText(/A DWord is a whole number/)).toBeInTheDocument();
    await userEvent.clear(within(dialog).getByLabelText("Value"));
    await userEvent.type(within(dialog).getByLabelText("Value"), "3");
    await userEvent.click(go);
    await waitFor(() => expect(winmod(api, "group_policy.pref_set")).toBeTruthy());
    expect(winmod(api, "group_policy.pref_set")!.body).toMatchObject({
      params: { scope: "computer", key: "HKLM\\Software\\Policies\\Contoso", valueName: "Level", type: "DWord", value: "3", action: "Update" },
    });
  });

  it("offers no registry change to someone with gpo.view only", async () => {
    installFakeApi(routes(sessionView({ isSuperAdmin: false, permissions: [...base, "gpo.view"] }), RESULTS));
    await edit(await open());
    await goto("Registry policies and preferences");
    await screen.findByLabelText("Show the values under this key");
    expect(screen.queryByRole("button", { name: /^New/ })).toBeNull();
  });

  it("lists the link tree and the WMI filters, and blocks inheritance through a dialog", async () => {
    const api = installFakeApi(routes(admin, RESULTS));
    await open();
    await userEvent.click(screen.getByRole("radio", { name: "Links" }));
    const ou = (await screen.findByText("Workstations", { selector: "span" })).closest("tr")!;
    expect(within(ou).getByText("blocks inheritance")).toBeInTheDocument();
    const root = screen.getByText("corp.test", { selector: "span.font-medium" }).closest("tr")!;
    expect(within(root).getByText("reaches many")).toBeInTheDocument();
    await userEvent.click(within(ou).getByRole("button", { name: "Allow inheritance" }));
    const dialog = await screen.findByRole("dialog", { name: "Allow inheritance" });
    await userEvent.type(within(dialog).getByLabelText(/Why/), "Workstations should get the baseline");
    await userEvent.click(within(dialog).getByRole("button", { name: "Allow inheritance" }));
    await waitFor(() => expect(winmod(api, "group_policy.inheritance_block")).toBeTruthy());
    expect(winmod(api, "group_policy.inheritance_block")!.body).toMatchObject({ params: { target: "OU=Workstations,DC=corp,DC=test", blocked: false } });
    await userEvent.click(screen.getByRole("radio", { name: "WMI filters" }));
    expect(await screen.findByText("Laptops")).toBeInTheDocument();
  });

  it("lists the backups and sends one in pieces before it asks for the restore", async () => {
    const api = installFakeApi(
      routes(admin, RESULTS, { "GET /devices/:id/gpo/backups/:backupId/chunks/:index": ok({ index: 0, count: 1, chunk: "UEs=" }) }),
    );
    await open();
    await userEvent.click(screen.getByRole("radio", { name: "Backups" }));
    const row = (await screen.findByText("Workstation baseline", { selector: "td" })).closest("tr")!;
    expect(within(row).getByText("Tidy up the name")).toBeInTheDocument();
    await userEvent.click(within(row).getByRole("button", { name: "Restore" }));
    const dialog = await screen.findByRole("dialog", { name: /Restore Workstation baseline/ });
    await userEvent.type(within(dialog).getByLabelText(/Why/), "The rename broke a script");
    await userEvent.type(within(dialog).getByLabelText(/Type/), "Workstation baseline");
    await userEvent.click(within(dialog).getByRole("button", { name: "Restore" }));
    await waitFor(() => expect(winmod(api, "group_policy.gpo_restore")).toBeTruthy());
    expect(winmod(api, "group_policy.gpo_restore_stage")!.body).toEqual({ params: { backupId: BACKUP.backupId, index: 0, count: 1, chunk: "UEs=" } });
    expect(winmod(api, "group_policy.gpo_restore")!.body).toMatchObject({
      confirm: "group_policy.gpo_restore:Workstation baseline", params: { zipSha256: BACKUP.sha256, parts: 1, backupId: BACKUP.backupId },
    });
  });

  it("lets a second administrator review and approve, and says who is waiting for whom", async () => {
    const api = installFakeApi(routes(admin, RESULTS, { "POST /gpo/requests/:id/approve": ok({ jobId: "j", runId: "r", action: "group_policy.link_add", status: "queued", expiresAt: "" }) }));
    await open();
    await userEvent.click(screen.getByRole("radio", { name: "Approvals" }));
    await userEvent.click(await screen.findByRole("button", { name: "Review" }));
    const dialog = await screen.findByRole("dialog", { name: "Review a change" });
    expect(within(dialog).getByText("DC=corp,DC=test")).toBeInTheDocument();
    const approve = within(dialog).getByRole("button", { name: "Approve and run" });
    expect(approve).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/Your reason/), "Reviewed the target and the GPO");
    await userEvent.click(approve);
    await waitFor(() => expect(api.callsTo("POST /gpo/requests/:id/approve")).toHaveLength(1));
    expect(api.callsTo("POST /gpo/requests/:id/approve")[0]!.body).toEqual({ reason: "Reviewed the target and the GPO" });
  });

  it("offers no change to someone with gpo.view only, and none on a controller the domain's changes do not go through", async () => {
    installFakeApi(routes(sessionView({ isSuperAdmin: false, permissions: [...base, "gpo.view"] }), RESULTS));
    await open();
    expect(screen.queryByRole("button", { name: "Create a GPO" })).toBeNull();
    expect(screen.queryByRole("radio", { name: "WMI filters" })).toBeNull();
  });

  it("is not in the Roles tab for someone without gpo.view", async () => {
    installFakeApi(routes(sessionView({ isSuperAdmin: false, permissions: [...base] }), RESULTS));
    renderApp("/devices/d1?tab=overview");
    await screen.findByRole("heading", { name: "DC1" });
    expect(screen.queryByRole("tab", { name: "Roles" })).toBeNull();
  });
});

describe("the local policy editor", () => {
  const LOCAL_SEC = {
    domainJoined: false, wellKnown: [{ sid: "S-1-5-32-544", name: "Administrators" }],
    settings: [
      { id: "MinimumPasswordLength", group: "Account policy", label: "Minimum password length", kind: "int", unit: "characters", min: 0, max: 128, value: 0, present: true },
      { id: "SeBackupPrivilege", group: "User rights", label: "Back up files and directories", kind: "principals", value: ["*S-1-5-32-544"], present: true },
    ],
  };
  const localRoutes = (status: object, extra: Record<string, unknown> = {}) =>
    ({
      ...routes(admin, { "group_policy.local_status": status, "group_policy.local_secedit_read": { domainJoined: false } }, {
        "GET /devices/:id/roles": ok({ known: true, reportedAt: "2026-11-26T10:00:00Z", roles: [] }),
        "GET /devices/:id/gpo/local/security": ok(LOCAL_SEC),
        ...extra,
      }),
    }) as Parameters<typeof installFakeApi>[0];
  const STATUS = { computer: "PC1", domainJoined: false, domain: "WORKGROUP", domainRole: 0, productType: 1, machinePolicyFile: true, userPolicyFile: false, secedit: true };

  it("shows a computer's own security settings and changes one through a plan and secedit", async () => {
    const api = installFakeApi(localRoutes(STATUS, {
      "POST /devices/:id/gpo/local/security/plan": ok({ inf: "H4sIAAAA", infSha256: "b".repeat(64), diff: [{ file: "System Access", op: "-", text: "MinimumPasswordLength = 0" }, { file: "System Access", op: "+", text: "MinimumPasswordLength = 12" }] }),
    }));
    renderApp("/devices/d1?tab=localpolicy");
    const row = (await screen.findByText("Minimum password length")).closest("tr")!;
    expect(screen.getByText("PC1")).toBeInTheDocument();
    expect(within(row).getByText("0 characters")).toBeInTheDocument();
    await userEvent.click(within(row).getByRole("button", { name: "Change" }));
    const editor = await screen.findByRole("dialog", { name: "Minimum password length" });
    await userEvent.clear(within(editor).getByLabelText(/^Value/));
    await userEvent.type(within(editor).getByLabelText(/^Value/), "12");
    await userEvent.click(within(editor).getByRole("button", { name: "Review and apply…" }));
    expect(api.callsTo("POST /devices/:id/gpo/local/security/plan")[0]!.body).toEqual({ settings: [{ id: "MinimumPasswordLength", value: 12 }] });
    const dialog = await screen.findByRole("dialog", { name: "Minimum password length" });
    expect(within(dialog).getByText("+ MinimumPasswordLength = 12")).toBeInTheDocument();
    await userEvent.type(within(dialog).getByLabelText(/Why/), "Raise the minimum length");
    await userEvent.click(within(dialog).getByRole("button", { name: "Apply" }));
    await waitFor(() => expect(winmod(api, "group_policy.local_secedit_apply")).toBeTruthy());
    expect(winmod(api, "group_policy.local_secedit_apply")!.body).toEqual({ params: { inf: "H4sIAAAA", infSha256: "b".repeat(64), reason: "Raise the minimum length" } });
  });

  it("is a read-only view on a computer joined to a domain, and says why", async () => {
    installFakeApi(localRoutes({ ...STATUS, domainJoined: true, domain: "corp.test" }, {}));
    renderApp("/devices/d1?tab=localpolicy");
    const row = (await screen.findByText("Minimum password length")).closest("tr")!;
    expect(within(row).queryByRole("button", { name: "Change" })).toBeNull();
    expect(screen.getByText(/whose Group Policy overrides its local policy/)).toBeInTheDocument();
  });
});

describe("the administrative template helpers", () => {
  it("starts a form from what the GPO has, else the template's default, else an empty value", () => {
    expect(initialValues(NTP)).toEqual({ W32TIME_NtpServer: "", W32TIME_Type: 0, W32TIME_Poll: 3600 });
    expect(initialValues(NTP, { W32TIME_NtpServer: "time.example.org" })).toMatchObject({ W32TIME_NtpServer: "time.example.org", W32TIME_Poll: 3600 });
    expect(initialValues({ ...NTP, elements: [{ id: "l", type: "list" }, { id: "b", type: "boolean" }] })).toEqual({ l: [], b: false });
  });
  it("checks an element's value the way the server does", () => {
    const num = NTP.elements![2]!;
    expect(elementError(num, "3600")).toBe("");
    expect(elementError(num, "0")).toMatch(/At least 1/);
    expect(elementError(num, "-2")).toMatch(/whole number/);
    expect(elementError(num, "4294967296")).toMatch(/At most/);
    expect(elementError({ id: "t", type: "text", required: true }, "")).toMatch(/required/);
    expect(elementError({ id: "t", type: "text", maxLength: 3 }, "abcd")).toMatch(/At most 3/);
    expect(elementError({ id: "m", type: "multiText" }, ["a|b"])).toMatch(/cannot hold/);
    expect(elementError({ id: "l", type: "list", explicitValue: true }, ["novalue"])).toMatch(/name/);
    expect(elementError({ id: "l", type: "list", required: true }, [])).toMatch(/at least one/);
  });
  it("sends numbers as text, and picks the scope a setting is edited in", () => {
    expect(wireValues(NTP, { W32TIME_NtpServer: "a", W32TIME_Type: 1, W32TIME_Poll: " 12 " })).toEqual({ W32TIME_NtpServer: "a", W32TIME_Type: 1, W32TIME_Poll: "12" });
    expect(scopeFor({ class: "Machine" }, "user")).toBe("computer");
    expect(scopeFor({ class: "User" }, "computer")).toBe("user");
    expect(scopeFor({ class: "Both" }, "user")).toBe("user");
  });
});

describe("the administrative templates", () => {
  /** Opens the editor on the Workstation baseline, then the place the test wants. */
  async function toEditor(place = "Administrative Templates") {
    await edit(await open());
    await goto(place);
    await screen.findByRole("heading", { name: place });
  }
  const runData = (data: (action: string) => unknown) => (req: { params: Record<string, string> }) =>
    ok({ runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ok: true, data: data(req.params.id!) });
  const MANIFEST = { source: "controller", lang: "en-US", langFound: true, languages: ["en-US"], total: 6, offset: 0, next: null, files: [] };

  it("copies the controller's template files in pieces, driven from the console, until the server has them all", async () => {
    let asked = 0;
    const api = installFakeApi(
      routes(admin, RESULTS, {
        "GET /devices/:id/gpo/admx/status": () => {
          asked++;
          if (asked === 1) return ok(NOT_LOADED);
          if (asked === 2) return ok({ ...NOT_LOADED, total: 6, listed: 6, stored: 2, next: { paths: "a.admx|b.admx", offset: 0 } });
          if (asked === 3) return ok({ ...NOT_LOADED, total: 6, listed: 6, stored: 4, next: { paths: "c.admx", offset: 44000 } });
          return ok(LOADED);
        },
        "GET /devices/:id/gpo/admx/tree": ok([]),
        "GET /devices/:id/gpo/admx/policies": ok({ total: 0, items: [] }),
        "GET /winmod/runs/:id": runData((a) => (a === "group_policy.admx_manifest" ? MANIFEST : { source: "controller", done: 2, files: [] })),
      }),
    );
    await toEditor();
    expect(screen.getByText("The templates are not loaded yet")).toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "Load the templates" }));
    const fetches = () => api.callsTo("POST /devices/:id/winmod/:action").filter((c) => c.params.action === "group_policy.admx_fetch");
    await waitFor(() => expect(fetches()).toHaveLength(2), { timeout: 8000 });
    expect(winmod(api, "group_policy.admx_manifest")!.body).toEqual({ params: { lang: "en-US", offset: 0, pageSize: 150 } });
    expect(fetches()[0]!.body).toEqual({ params: { paths: "a.admx|b.admx", offset: 0 } });
    expect(fetches()[1]!.body).toEqual({ params: { paths: "c.admx", offset: 44000 } });
  });

  it("says why a copy stopped", async () => {
    installFakeApi(routes(admin, RESULTS, { "GET /winmod/runs/:id": runData(() => ({ ...MANIFEST, lang: "de-DE", langFound: false, total: 0 })) }));
    await toEditor();
    await userEvent.click(screen.getByRole("button", { name: "Load the templates" }));
    expect(await screen.findByText(/no templates in the language en-US/)).toBeInTheDocument();
  });

  it("searches the settings, opens one, and sends the registry operations of the choice as one change", async () => {
    const api = installFakeApi(
      routes(admin, { ...RESULTS, "group_policy.pol_read": { gpoId: BASELINE.id } }, {
        "GET /devices/:id/gpo/admx/status": ok(LOADED),
        "GET /devices/:id/gpo/admx/tree": ok([{ id: "x:ROOT", display: "System", parent: "", direct: 0, total: 1 }, { id: "x:W32TIME_TIMEPROVIDERS", display: "Windows Time Service", parent: "x:ROOT", direct: 1, total: 1 }]),
        "GET /devices/:id/gpo/admx/policies": ok({ total: 1, items: [{ id: NTP.id, display: NTP.display, class: "Machine", category: "System > Windows Time Service", state: "notConfigured" }] }),
        "GET /devices/:id/gpo/admx/policy": ok({ policy: NTP, path: "System > Windows Time Service", computer: { state: "notConfigured" } }),
        "POST /devices/:id/gpo/admx/plan": ok({
          ops: [{ op: "set", key: "HKLM\\Software\\Policies\\Microsoft\\W32time\\Parameters", valueName: "NtpServer", type: "String", value: "time.example.org" }],
          opsText: '[{"op":"set"}]', setting: NTP.display,
        }),
      }),
    );
    await toEditor();
    await userEvent.type(await screen.findByLabelText("Find a setting"), "ntp");
    await waitFor(() => expect(api.callsTo("GET /devices/:id/gpo/admx/policies").some((c) => c.query.get("q") === "ntp" && c.query.get("class") === "Machine")).toBe(true));
    await userEvent.click(await screen.findByRole("button", { name: NTP.display }));
    const editor = await screen.findByRole("dialog", { name: NTP.display });
    expect(within(editor).getByText(/This policy setting specifies/)).toBeInTheDocument();
    const review = within(editor).getByRole("button", { name: "Review and save…" });
    expect(review).toBeDisabled();
    await userEvent.click(within(editor).getByRole("radio", { name: "Enabled" }));
    await userEvent.type(within(editor).getByLabelText("NtpServer"), "time.example.org");
    await userEvent.click(review);
    const dialog = await screen.findByRole("dialog", { name: /Enabled: Configure Windows NTP Client/ });
    expect(within(dialog).getByText(/NtpServer/)).toBeInTheDocument();
    await userEvent.type(within(dialog).getByLabelText(/Why/), "Use our own time source");
    await userEvent.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(winmod(api, "group_policy.policy_apply")).toBeTruthy());
    expect(winmod(api, "group_policy.policy_apply")!.body).toEqual({
      params: { id: BASELINE.id, scope: "computer", ops: '[{"op":"set"}]', setting: NTP.display, expectComputerVersion: 3, expectUserVersion: 0, reason: "Use our own time source" },
    });
    expect(api.callsTo("POST /devices/:id/gpo/admx/plan")[0]!.body).toMatchObject({ policyId: NTP.id, scope: "computer", choice: { state: "enabled", values: { W32TIME_NtpServer: "time.example.org", W32TIME_Poll: "3600" } } });
  });

  it("shows an empty category when the server answers a list with no items at all (null), and keeps working", async () => {
    // The real controller's answer for a category that holds only user settings while Computer is chosen: {"total":0,"items":null}.
    const api = installFakeApi(
      routes(admin, { ...RESULTS, "group_policy.pol_read": { gpoId: BASELINE.id } }, {
        "GET /devices/:id/gpo/admx/status": ok(LOADED),
        "GET /devices/:id/gpo/admx/tree": ok([
          { id: "x:ROOT", display: "System", parent: "", direct: 0, total: 1 },
          { id: "x:USERONLY", display: "Display", parent: "", direct: 0, total: 1 },
        ]),
        "GET /devices/:id/gpo/admx/policies": (req: { query: URLSearchParams }) =>
          ok(req.query.get("category") === "x:USERONLY" ? { total: 0, items: null } : { total: 1, items: [{ id: NTP.id, display: NTP.display, class: "Machine", category: "System", state: "notConfigured" }] }),
      }),
    );
    await toEditor();
    await screen.findByRole("button", { name: NTP.display });
    await goto("Display");
    expect(await screen.findByText("No settings match")).toBeInTheDocument();
    expect(api.callsTo("GET /devices/:id/gpo/admx/policies").some((c) => c.query.get("category") === "x:USERONLY")).toBe(true);
  });

  it("models which GPOs would apply to containers, and says how many computers and users a GPO reaches", async () => {
    const api = installFakeApi(
      routes(admin, {
        ...RESULTS,
        "group_policy.gpo_affected": {
          gpoId: BASELINE.id, computers: 42, users: 17, siteLinks: 0, everyone: true, applyTo: [], wmiFilter: "Laptops", cut: false,
          links: [{ target: "OU=Workstations,DC=corp,DC=test", name: "Workstations", kind: "ou", enabled: true, enforced: false, computers: 42, users: 17 }],
        },
      }, {
        "GET /winmod/runs/:id": (req: { params: Record<string, string> }) =>
          ok({ runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "x", ok: true, data: { gpos: [{ scope: "computer", name: "Workstation baseline", link: "corp.test/Workstations", allowed: true, denied: false, enabled: true, valid: true }] } }),
      }),
    );
    const row = await open();
    await userEvent.click(within(row).getByRole("button", { name: "Details" }));
    const detail = await screen.findByRole("dialog", { name: "Workstation baseline" });
    expect(await within(detail).findByText(/Up to/)).toHaveTextContent("42 computers and 17 users");
    expect(within(detail).getByText(/only where the WMI filter Laptops is true/)).toBeInTheDocument();
    await userEvent.click(within(detail).getByRole("button", { name: "Close" }));
    await userEvent.click(screen.getByRole("radio", { name: "Modeling" }));
    const go = await screen.findByRole("button", { name: "Find out what would apply" });
    expect(go).toBeDisabled();
    await userEvent.type(screen.getByLabelText("Computer's container"), "OU=Workstations,DC=corp,DC=test");
    await userEvent.click(go);
    expect(await screen.findByText("Would apply")).toBeInTheDocument();
    expect(winmod(api, "group_policy.modeling")!.body).toEqual({ params: { computerSom: "OU=Workstations,DC=corp,DC=test" } });
  });

  it("changes a security setting through a plan: the server plans it, the pieces go to the controller, then the edit runs", async () => {
    const SEC = {
      versions: { computer: ver(3), user: ver(0) }, hasFile: true, groups: [], services: [], permissions: [], wellKnown: [{ sid: "S-1-5-32-544", name: "Administrators" }],
      settings: [
        { id: "MinimumPasswordLength", group: "Account policy", label: "Minimum password length", kind: "int", unit: "characters", min: 0, max: 128, value: 7, present: true },
        { id: "SeBackupPrivilege", group: "User rights", label: "Back up files and directories", kind: "principals", value: ["*S-1-5-32-544"], present: true },
        { id: "EnableLUA", group: "Security options", label: "User Account Control: run all administrators in Admin Approval Mode", kind: "enum", min: 0, max: 1, options: [{ value: 0, label: "Disabled" }, { value: 1, label: "Enabled" }], value: null, present: false },
      ],
    };
    const TID = "99999999-9999-9999-9999-999999999999";
    const api = installFakeApi(
      routes(admin, { ...RESULTS, "group_policy.backup_read": { gpoId: BASELINE.id } }, {
        "GET /devices/:id/gpo/edit/model": ok(SEC),
        "POST /devices/:id/gpo/edit/plan": ok({ transferId: TID, parts: 1, zipSha256: "a".repeat(64), summary: "1 file(s) change", versions: { computer: ver(3), user: ver(0) }, area: "security", diff: [{ file: "Machine/Microsoft/Windows NT/SecEdit/GptTmpl.inf", op: "-", text: "MinimumPasswordLength = 7" }, { file: "Machine/Microsoft/Windows NT/SecEdit/GptTmpl.inf", op: "+", text: "MinimumPasswordLength = 14" }] }),
        "GET /devices/:id/gpo/edit/plans/:planId/chunks/:index": ok({ index: 0, count: 1, chunk: "UEs=" }),
      }),
    );
    await toEditor("Password Policy");
    const row = (await screen.findByText("Minimum password length")).closest("tr")!;
    expect(within(row).getByText("7 characters")).toBeInTheDocument();
    expect(screen.queryByText("Back up files and directories")).toBeNull();
    await goto("User Rights Assignment");
    expect(within((await screen.findByText("Back up files and directories")).closest("tr")!).getByText("Administrators")).toBeInTheDocument();
    await goto("Security Options");
    expect(within((await screen.findByText(/Admin Approval Mode/)).closest("tr")!).getByText("Not configured")).toBeInTheDocument();
    await goto("Password Policy");
    await userEvent.click(within((await screen.findByText("Minimum password length")).closest("tr")!).getByRole("button", { name: "Change" }));
    const editor = await screen.findByRole("dialog", { name: "Minimum password length" });
    const go = within(editor).getByRole("button", { name: "Review and save…" });
    await userEvent.clear(within(editor).getByLabelText(/^Value/));
    await userEvent.type(within(editor).getByLabelText(/^Value/), "999");
    expect(go).toBeDisabled();
    await userEvent.clear(within(editor).getByLabelText(/^Value/));
    await userEvent.type(within(editor).getByLabelText(/^Value/), "14");
    await userEvent.click(go);
    const dialog = await screen.findByRole("dialog", { name: "Minimum password length" });
    expect(await within(dialog).findByText("MinimumPasswordLength = 14")).toBeInTheDocument();
    expect(api.callsTo("POST /devices/:id/gpo/edit/plan")[0]!.body).toEqual({ gpoId: BASELINE.id, area: "security", security: { settings: [{ id: "MinimumPasswordLength", value: 14 }] } });
    await userEvent.type(within(dialog).getByLabelText(/Why/), "Raise the minimum length");
    await userEvent.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(winmod(api, "group_policy.backup_edit")).toBeTruthy());
    expect(winmod(api, "group_policy.edit_stage")!.body).toEqual({ params: { transferId: TID, index: 0, count: 1, chunk: "UEs=" } });
    expect(winmod(api, "group_policy.backup_edit")!.body).toEqual({
      params: { id: BASELINE.id, area: "security", transferId: TID, parts: 1, zipSha256: "a".repeat(64), expectComputerVersion: 3, expectUserVersion: 0, reason: "Raise the minimum length" },
    });
  });

  it("lists a GPO's firewall rules and adds one through the firewall session", async () => {
    const FW = {
      gpoId: BASELINE.id, truncated: false,
      profiles: [{ name: "Domain", enabled: "True", defaultInbound: "Block", defaultOutbound: "Allow", logAllowed: "False", logBlocked: "True", logFile: "", logSizeKb: 4096 }],
      rules: [{ name: "{1}", displayName: "Allow RDP", description: "", group: "", enabled: true, direction: "Inbound", action: "Allow", profile: "Domain", protocol: "TCP", localPort: "3389", remotePort: "", localAddress: "", remoteAddress: "", program: "" }],
    };
    const api = installFakeApi(routes(admin, { ...RESULTS, "group_policy.fw_list": FW }));
    await toEditor("Windows Defender Firewall with Advanced Security");
    const row = (await screen.findByText("Allow RDP")).closest("tr")!;
    expect(within(row).getByText("Allow")).toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "New firewall rule" }));
    const dialog = await screen.findByRole("dialog", { name: "Add a firewall rule" });
    const save = within(dialog).getByRole("button", { name: "Save" });
    expect(save).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/^Name/), "Allow WinRM from the office");
    await userEvent.selectOptions(within(dialog).getByLabelText("Protocol"), "TCP");
    await userEvent.type(within(dialog).getByLabelText("Local ports"), "5985;5986");
    expect(within(dialog).getByText(/Local ports are numbers/)).toBeInTheDocument();
    await userEvent.clear(within(dialog).getByLabelText("Local ports"));
    await userEvent.type(within(dialog).getByLabelText("Local ports"), "5985-5986");
    await userEvent.type(within(dialog).getByLabelText("Remote addresses"), "10.0.0.0/8,LocalSubnet");
    await userEvent.type(within(dialog).getByLabelText(/Why/), "Let the office manage servers");
    await userEvent.click(save);
    await waitFor(() => expect(winmod(api, "group_policy.fw_rule_set")).toBeTruthy());
    expect(winmod(api, "group_policy.fw_rule_set")!.body).toMatchObject({
      params: { id: BASELINE.id, displayName: "Allow WinRM from the office", direction: "Inbound", action: "Allow", enabled: true, profile: "Any", protocol: "TCP", localPort: "5985-5986", remoteAddress: "10.0.0.0/8,LocalSubnet", expectComputerVersion: 3 },
    });
    await userEvent.click(within(row).getByRole("button", { name: "Remove" }));
    const rm = await screen.findByRole("dialog", { name: "Remove the rule Allow RDP" });
    await userEvent.type(within(rm).getByLabelText(/Why/), "No longer needed here");
    await userEvent.click(within(rm).getByRole("button", { name: "Remove" }));
    await waitFor(() => expect(winmod(api, "group_policy.fw_rule_remove")).toBeTruthy());
    expect(winmod(api, "group_policy.fw_rule_remove")!.body).toMatchObject({ params: { ruleName: "{1}" } });
  });

  it("changes name resolution and connection security rules, and refuses an unscoped Require", async () => {
    const NRPT = { gpoId: BASELINE.id, truncated: false, rules: [{ name: "{1A2B3C4D-0000-4000-8000-000000000001}", displayName: "", comment: "", namespace: ".corp.test", nameServers: "10.0.0.2", dnssec: false, dnssecValidation: false, directAccess: false }] };
    const IPSEC = { gpoId: BASELINE.id, truncated: false, rules: [] };
    const api = installFakeApi(routes(admin, { ...RESULTS, "group_policy.nrpt_list": NRPT, "group_policy.ipsec_list": IPSEC }));
    await toEditor("Name Resolution Policy");
    const nrow = (await screen.findByText(".corp.test", { selector: "td" })).closest("tr")!;
    await userEvent.click(within(nrow).getByRole("button", { name: "Remove" }));
    const rm = await screen.findByRole("dialog", { name: "Remove a name resolution rule" });
    await userEvent.type(within(rm).getByLabelText(/Why/), "The old zone is gone");
    await userEvent.click(within(rm).getByRole("button", { name: "Remove" }));
    await waitFor(() => expect(winmod(api, "group_policy.nrpt_remove")).toBeTruthy());
    expect(winmod(api, "group_policy.nrpt_remove")!.body).toMatchObject({ params: { ruleName: "{1A2B3C4D-0000-4000-8000-000000000001}" } });

    await goto("Connection Security Rules");
    await userEvent.click(await screen.findByRole("button", { name: "New connection security rule" }));
    const ip = await screen.findByRole("dialog", { name: "Add a connection security rule" });
    await userEvent.type(within(ip).getByLabelText(/^Name/), "Servers authenticate");
    await userEvent.selectOptions(within(ip).getByLabelText("Inbound traffic"), "Require");
    expect(within(ip).getByText(/Requiring authentication for all traffic can cut computers off/)).toBeInTheDocument();
    expect(within(ip).getByRole("button", { name: "Save" })).toBeDisabled();
    await userEvent.type(within(ip).getByLabelText("Remote addresses"), "10.0.0.0/24");
    await userEvent.type(within(ip).getByLabelText(/Why/), "Authenticate server traffic");
    await userEvent.click(within(ip).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(winmod(api, "group_policy.ipsec_set")).toBeTruthy());
    expect(winmod(api, "group_policy.ipsec_set")!.body).toMatchObject({ params: { displayName: "Servers authenticate", inbound: "Require", remoteAddress: "10.0.0.0/24", auth: "KerberosComputer", mode: "Transport" } });
  });

  it("changes and removes a permission in the delegation list", async () => {
    const api = installFakeApi(routes(admin, RESULTS));
    const row = await open();
    await userEvent.click(within(row).getByRole("button", { name: "Details" }));
    const dlg = await screen.findByRole("dialog");
    const da = (await within(dlg).findByText("Domain Admins", { selector: "td" })).closest("tr")!;
    await userEvent.click(within(da).getByRole("button", { name: "Change" }));
    const set = await screen.findByRole("dialog", { name: "Change the permission of Domain Admins" });
    await userEvent.selectOptions(within(set).getByLabelText("Permission"), "GpoEdit");
    await userEvent.type(within(set).getByLabelText(/Why/), "Test the safeguard");
    await userEvent.click(within(set).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(winmod(api, "group_policy.perm_set")).toBeTruthy());
    expect(winmod(api, "group_policy.perm_set")!.body).toMatchObject({ params: { id: BASELINE.id, trustee: "S-1-5-21-1-2-3-512", level: "GpoEdit" } });
  });

  it("changes a firewall rule by the import route when the session route is not wanted", async () => {
    const FW = { gpoId: BASELINE.id, truncated: false, profiles: [], rules: [] };
    const MODEL = {
      versions: { computer: ver(3), user: ver(0) }, hasFile: true, unreadable: 0,
      rules: [{ name: "{R1}", displayName: "Web", description: "", group: "", enabled: true, direction: "Inbound", action: "Allow", profile: "Any", protocol: "TCP", localPort: "80", remotePort: "Any", localAddress: "Any", remoteAddress: "Any", program: "" }],
    };
    const api = installFakeApi(
      routes(admin, { ...RESULTS, "group_policy.fw_list": FW, "group_policy.backup_read": { gpoId: BASELINE.id } }, {
        "GET /devices/:id/gpo/edit/model": ok(MODEL),
        "POST /devices/:id/gpo/edit/plan": ok({ transferId: "99999999-9999-9999-9999-999999999999", parts: 1, zipSha256: "a".repeat(64), summary: "1 file(s) change", versions: { computer: ver(3), user: ver(0) }, area: "firewall", diff: [{ file: "Machine/registry.pol", op: "+", text: "rule Web" }] }),
      }),
    );
    await toEditor("Windows Defender Firewall with Advanced Security");
    await userEvent.click(await screen.findByRole("button", { name: "Rules by import…" }));
    const row = (await screen.findByText("Web")).closest("tr")!;
    await userEvent.click(within(row).getByRole("button", { name: "Change" }));
    const editor = await screen.findByRole("dialog", { name: "Change the rule Web" });
    await userEvent.selectOptions(within(editor).getByLabelText("Action"), "Block");
    await userEvent.click(within(editor).getByRole("button", { name: "Review and save…" }));
    await screen.findByRole("dialog", { name: "Change the rule Web" });
    await waitFor(() => expect(api.callsTo("POST /devices/:id/gpo/edit/plan")).toHaveLength(1));
    expect(api.callsTo("POST /devices/:id/gpo/edit/plan")[0]!.body).toMatchObject({
      gpoId: BASELINE.id, area: "firewall", firewall: [{ name: "{R1}", fields: { displayName: "Web", action: "Block", direction: "Inbound", protocol: "TCP", localPort: "80" } }],
    });
  });

  it("lists the items of a preference file with their targeting, and changes one through a plan", async () => {
    const UID = "{AAAAAAAA-0000-4000-8000-000000000001}";
    const FILE = "User/Preferences/Drives/Drives.xml";
    const MODEL = {
      versions: { computer: ver(3), user: ver(0) },
      files: [{ file: FILE, side: "User", group: "Drives", items: [
        { uid: UID, name: "H:", kind: "Drive", action: "U", disabled: false, secret: false, collection: "", props: [{ name: "path", value: "\\\\srv\\home" }, { name: "letter", value: "H" }],
          filters: [{ kind: "FilterGroup", bool: "AND", not: false, attrs: [{ name: "name", value: "CORP\\Staff" }] }] },
        { uid: "{AAAAAAAA-0000-4000-8000-000000000003}", name: "F:", kind: "Drive", action: "R", disabled: false, secret: true, collection: "Finance", props: [{ name: "cpassword", value: "abc" }, { name: "letter", value: "F" }], filters: [] },
      ] }],
    };
    const api = installFakeApi(
      routes(admin, { ...RESULTS, "group_policy.backup_read": { gpoId: BASELINE.id } }, {
        "GET /devices/:id/gpo/edit/model": ok(MODEL),
        "POST /devices/:id/gpo/edit/plan": ok({ transferId: "99999999-9999-9999-9999-999999999999", parts: 1, zipSha256: "a".repeat(64), summary: "1 file(s) change", versions: { computer: ver(3), user: ver(0) }, area: "preferences", diff: [{ file: FILE, op: "+", text: "<Drive/>" }] }),
        "GET /devices/:id/gpo/edit/plans/:planId/chunks/:index": ok({ index: 0, count: 1, chunk: "UEs=" }),
      }),
    );
    await toEditor("Preferences");
    await goto("Preferences", 1);
    const row = (await screen.findByText("H:")).closest("tr")!;
    expect(within(row).getByText("1 filter")).toBeInTheDocument();
    expect(within(row).getByText("Update")).toBeInTheDocument();
    const secret = screen.getByText("F:").closest("tr")!;
    expect(within(secret).getByText("stored password")).toBeInTheDocument();
    expect(within(secret).queryByRole("button", { name: "Change" })).toBeNull();
    expect(within(secret).queryByText(/cpassword/)).toBeNull();
    await userEvent.click(within(row).getByRole("button", { name: "Disable" }));
    const dialog = await screen.findByRole("dialog", { name: "Disable H:" });
    expect(api.callsTo("POST /devices/:id/gpo/edit/plan")[0]!.body).toEqual({ gpoId: BASELINE.id, area: "preferences", preferences: [{ file: FILE, ops: [{ op: "update", uid: UID, disabled: true }] }] });
    await userEvent.type(within(dialog).getByLabelText(/Why/), "Stop mapping the home drive");
    await userEvent.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(winmod(api, "group_policy.backup_edit")).toBeTruthy());
    expect(winmod(api, "group_policy.backup_edit")!.body).toMatchObject({ params: { area: "preferences", parts: 1 } });
  });

  it("adds a preference item to a file the GPO has, and offers no new file", async () => {
    const MODEL = {
      versions: { computer: ver(3), user: ver(0) },
      files: [{ file: "User/Preferences/Drives/Drives.xml", side: "User", group: "Drives", items: [] }],
      kinds: [
        { key: "Drives", label: "Drive maps", dir: "Drives", file: "Drives.xml", items: [{ name: "Drive", clsid: "{935D1B74-9CB8-4e3c-9914-7DD559B7A417}" }] },
        { key: "Files", label: "Files", dir: "Files", file: "Files.xml", items: [{ name: "File", clsid: "{50BE44C8-567A-4ed1-B1D0-9234FE1F38AF}" }] },
      ],
    };
    const api = installFakeApi(
      routes(admin, { ...RESULTS, "group_policy.backup_read": { gpoId: BASELINE.id } }, {
        "GET /devices/:id/gpo/edit/model": ok(MODEL),
        "POST /devices/:id/gpo/edit/plan": ok({ transferId: "99999999-9999-9999-9999-999999999999", parts: 1, zipSha256: "a".repeat(64), summary: "1 file(s) change", versions: { computer: ver(3), user: ver(0) }, area: "preferences", diff: [{ file: "User/Preferences/Drives/Drives.xml", op: "+", text: "<Drive/>" }] }),
      }),
    );
    await toEditor("Preferences");
    await goto("Preferences", 1);
    await userEvent.click(await screen.findByRole("button", { name: "New preference item" }));
    const dialog = await screen.findByRole("dialog", { name: "Add a preference item" });
    const go = within(dialog).getByRole("button", { name: "Review and save…" });
    expect(go).toBeDisabled();
    expect(within(dialog).queryByText("Files")).toBeNull();
    await userEvent.type(within(dialog).getByLabelText("Name"), "S:");
    await userEvent.click(go);
    await waitFor(() => expect(api.callsTo("POST /devices/:id/gpo/edit/plan")).toHaveLength(1));
    expect(api.callsTo("POST /devices/:id/gpo/edit/plan")[0]!.body).toMatchObject({
      gpoId: BASELINE.id, area: "preferences",
      preferences: [{ file: "User/Preferences/Drives/Drives.xml", ops: [{ op: "add", kind: "Drive", name: "S:", set: [{ name: "action", value: "U" }] }] }],
    });
  });

  it("says the first preference item of a GPO is made in the console", async () => {
    installFakeApi(
      routes(admin, { ...RESULTS, "group_policy.backup_read": { gpoId: BASELINE.id } }, {
        "GET /devices/:id/gpo/edit/model": ok({ versions: { computer: ver(3), user: ver(0) }, files: [], kinds: [] }),
      }),
    );
    await toEditor("Preferences");
    await goto("Preferences", 1);
    expect(await screen.findByText(/Make the first item of a type in the Group Policy Management Console/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "New preference item" })).toBeNull();
  });

  it("redirects a folder and previews the change through the edit plan", async () => {
    const DOCS = "{FDD39AD0-238F-46AF-ADB4-6C85480369C7}";
    const MODEL = {
      versions: { computer: ver(3), user: ver(0) }, hasFile: true,
      folders: [{ guid: DOCS, name: "Documents" }, { guid: "{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}", name: "Desktop" }],
      entries: [{ folder: DOCS, folderName: "Documents", sid: "S-1-1-0", mode: "path", fullPath: "\\\\fs\\home\\%USERNAME%", parentFolder: "", relativePath: "", excludeFolders: [], moveContents: true, exclusive: false, relocateOnMove: false, flags: "1001" }],
    };
    const api = installFakeApi(
      routes(admin, { ...RESULTS, "group_policy.backup_read": { gpoId: BASELINE.id } }, {
        "GET /devices/:id/gpo/edit/model": ok(MODEL),
        "POST /devices/:id/gpo/edit/plan": ok({ transferId: "99999999-9999-9999-9999-999999999999", parts: 1, zipSha256: "a".repeat(64), summary: "1 file(s) change", versions: { computer: ver(3), user: ver(0) }, area: "redirection", diff: [] }),
      }),
    );
    await toEditor("Folder Redirection");
    expect(await screen.findByText("Documents", { selector: "td" })).toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "New folder redirection" }));
    const dialog = await screen.findByRole("dialog", { name: "Redirect a folder" });
    const go = within(dialog).getByRole("button", { name: "Review and save…" });
    expect(go).toBeDisabled();
    await userEvent.selectOptions(within(dialog).getByLabelText("Folder"), "Desktop");
    await userEvent.type(within(dialog).getByLabelText("Path"), "C:\\local");
    expect(within(dialog).getByText(/The destination is a UNC path/)).toBeInTheDocument();
    await userEvent.clear(within(dialog).getByLabelText("Path"));
    await userEvent.type(within(dialog).getByLabelText("Path"), "\\\\fs\\desk\\%USERNAME%");
    await userEvent.click(go);
    await waitFor(() => expect(api.callsTo("POST /devices/:id/gpo/edit/plan")).toHaveLength(1));
    expect(api.callsTo("POST /devices/:id/gpo/edit/plan")[0]!.body).toMatchObject({
      gpoId: BASELINE.id, area: "redirection",
      redirection: [{ op: "set", folder: "{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}", sid: "S-1-1-0", mode: "path", fullPath: "\\\\fs\\desk\\%USERNAME%", moveContents: true, exclusive: true }],
    });
  });

  it("adds an AppLocker rule and an enforcement mode against the policy it read", async () => {
    const SHA = "b".repeat(64);
    const LIST = {
      gpoId: BASELINE.id, found: true, sha256: SHA, truncated: false,
      collections: [{ collection: "Exe", mode: "AuditOnly", rules: 1 }, { collection: "Msi", mode: "NotConfigured", rules: 0 }, { collection: "Script", mode: "NotConfigured", rules: 0 }, { collection: "Dll", mode: "NotConfigured", rules: 0 }, { collection: "Appx", mode: "NotConfigured", rules: 0 }],
      rules: [{ collection: "Exe", id: "11111111-1111-4111-8111-111111111111", name: "Allow Program Files", description: "", sid: "S-1-1-0", action: "Allow", kind: "path", condition: "%PROGRAMFILES%\\*" }],
    };
    const api = installFakeApi(routes(admin, { ...RESULTS, "group_policy.applocker_list": LIST }));
    await toEditor("Application Control Policies (AppLocker)");
    expect(await screen.findByText("Allow Program Files")).toBeInTheDocument();
    const execRow = screen.getByText("Executable files", { selector: "td" }).closest("tr")!;
    await userEvent.click(within(execRow).getByRole("button", { name: "New Executable files rule" }));
    const dlg = await screen.findByRole("dialog", { name: "Add an AppLocker rule" });
    const save = within(dlg).getByRole("button", { name: "Save" });
    expect(save).toBeDisabled();
    await userEvent.type(within(dlg).getByLabelText(/^Name/), "Allow Contoso");
    await userEvent.type(within(dlg).getByLabelText("Path"), "%PROGRAMFILES%\\Contoso\\*");
    await userEvent.type(within(dlg).getByLabelText(/Why/), "Allow the line of business program");
    await userEvent.click(save);
    await waitFor(() => expect(winmod(api, "group_policy.applocker_rule_set")).toBeTruthy());
    expect(winmod(api, "group_policy.applocker_rule_set")!.body).toMatchObject({
      params: { id: BASELINE.id, collection: "Exe", baseSha256: SHA, name: "Allow Contoso", sid: "S-1-1-0", action: "Allow", kind: "path", path: "%PROGRAMFILES%\\Contoso\\*" },
    });

    await userEvent.click(within(execRow).getByRole("button", { name: "Change mode…" }));
    const md = await screen.findByRole("dialog", { name: "Executable files: enforcement" });
    await userEvent.selectOptions(within(md).getByLabelText("Mode"), "Enabled");
    expect(within(md).getByText(/blocks whatever no Allow rule covers/)).toBeInTheDocument();
    await userEvent.type(within(md).getByLabelText(/Why/), "Enforce after the audit period");
    await userEvent.click(within(md).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(winmod(api, "group_policy.applocker_mode_set")).toBeTruthy());
    expect(winmod(api, "group_policy.applocker_mode_set")!.body).toMatchObject({ params: { collection: "Exe", mode: "Enabled", baseSha256: SHA } });
  });

  it("offers no security change to someone with gpo.view only", async () => {
    installFakeApi(
      routes(sessionView({ isSuperAdmin: false, permissions: [...base, "gpo.view"] }), { ...RESULTS, "group_policy.backup_read": { gpoId: BASELINE.id } }, {
        "GET /devices/:id/gpo/edit/model": ok({ versions: { computer: ver(3), user: ver(0) }, hasFile: false, groups: [], services: [], permissions: [], wellKnown: [], settings: [{ id: "NewGuestName", group: "Account policy", label: "Rename the Guest account", kind: "text", max: 20, value: null, present: false }] }),
      }),
    );
    await toEditor("Password Policy");
    const row = (await screen.findByText("Rename the Guest account")).closest("tr")!;
    expect(within(row).queryByRole("button", { name: "Change" })).toBeNull();
    expect(screen.getByText(/the first change makes one/)).toBeInTheDocument();
  });

  it("offers no save to someone with gpo.view only", async () => {
    installFakeApi(
      routes(sessionView({ isSuperAdmin: false, permissions: [...base, "gpo.view"] }), { ...RESULTS, "group_policy.pol_read": { gpoId: BASELINE.id } }, {
        "GET /devices/:id/gpo/admx/status": ok(LOADED),
        "GET /devices/:id/gpo/admx/tree": ok([]),
        "GET /devices/:id/gpo/admx/policies": ok({ total: 1, items: [{ id: NTP.id, display: NTP.display, class: "Machine", category: "System", state: "enabled" }] }),
        "GET /devices/:id/gpo/admx/policy": ok({ policy: NTP, path: "System", computer: { state: "enabled", values: { W32TIME_NtpServer: "x" } } }),
      }),
    );
    await toEditor();
    await userEvent.click(await screen.findByRole("button", { name: NTP.display }));
    const editor = await screen.findByRole("dialog", { name: NTP.display });
    expect(within(editor).queryByRole("button", { name: "Review and save…" })).toBeNull();
    expect(within(editor).getByText("Now: Enabled")).toBeInTheDocument();
  });
});

describe("the GPO editor", () => {
  const SEC = {
    versions: { computer: ver(3), user: ver(0) }, hasFile: true, groups: [], services: [], permissions: [], wellKnown: [{ sid: "S-1-5-32-544", name: "Administrators" }],
    settings: [{ id: "MinimumPasswordLength", group: "Account policy", label: "Minimum password length", kind: "int", unit: "characters", min: 0, max: 128, value: 7, present: true }],
  };
  const AUDIT = { versions: { computer: ver(3), user: ver(0) }, hasFile: true, items: [{ category: "Logon/Logoff", name: "Audit Logon", guid: "{0CCE9215}", value: null }] };
  const FW = {
    gpoId: BASELINE.id, truncated: false,
    profiles: [{ name: "Domain", enabled: "True", defaultInbound: "Block", defaultOutbound: "Allow", logAllowed: "False", logBlocked: "True", logFile: "", logSizeKb: 4096 }],
    rules: [],
  };
  const editorRoutes = (session = admin) =>
    routes(session, { ...RESULTS, "group_policy.backup_read": { gpoId: BASELINE.id }, "group_policy.fw_list": FW }, {
      "GET /devices/:id/gpo/edit/model": ok(SEC),
    });

  it("walks the tree with the keys: Right opens a branch and goes in, Left closes it, Enter opens a place", async () => {
    installFakeApi(editorRoutes());
    await edit(await open());
    const tree = screen.getByRole("tree", { name: "Group Policy tree" });
    const node = (id: string) => tree.querySelector<HTMLElement>(`[data-nav-id="${id}"]`)!;
    node("c").focus();
    await userEvent.keyboard("{ArrowRight}");
    expect(node("c")).toHaveAttribute("aria-expanded", "true");
    await userEvent.keyboard("{ArrowRight}");
    await waitFor(() => expect(node("c.pol")).toHaveFocus());
    await userEvent.keyboard("{Enter}");
    expect(screen.getByRole("heading", { name: "Policies" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /^Software Settings/ })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /^Administrative Templates/ })).toBeInTheDocument();
    await userEvent.keyboard("{ArrowLeft}");
    await waitFor(() => expect(node("c")).toHaveFocus());
    await userEvent.keyboard("{ArrowLeft}");
    expect(node("c")).toHaveAttribute("aria-expanded", "false");
  });

  it("opens a setting with a double click", async () => {
    installFakeApi(editorRoutes());
    await edit(await open());
    await goto("Password Policy");
    const row = (await screen.findByText("Minimum password length")).closest("tr")!;
    await userEvent.dblClick(row);
    expect(await screen.findByRole("dialog", { name: "Minimum password length" })).toBeInTheDocument();
  });

  it("opens a template setting with Enter, with the filter between all settings and the configured ones in the pane", async () => {
    installFakeApi(
      routes(admin, { ...RESULTS, "group_policy.pol_read": { gpoId: BASELINE.id } }, {
        "GET /devices/:id/gpo/admx/status": ok(LOADED),
        "GET /devices/:id/gpo/admx/tree": ok([]),
        "GET /devices/:id/gpo/admx/policies": ok({ total: 1, items: [{ id: NTP.id, display: NTP.display, class: "Machine", category: "System", state: "enabled" }] }),
        "GET /devices/:id/gpo/admx/policy": ok({ policy: NTP, path: "System", computer: { state: "enabled", values: { W32TIME_NtpServer: "x" } } }),
      }),
    );
    await edit(await open());
    await goto("Administrative Templates");
    (await screen.findByRole("button", { name: NTP.display })).focus();
    await userEvent.keyboard("{Enter}");
    expect(await screen.findByRole("dialog", { name: NTP.display })).toBeInTheDocument();
    expect(screen.getByRole("radio", { name: "Configured only" })).toBeInTheDocument();
    expect(screen.getByRole("radio", { name: "All" })).toBeInTheDocument();
  });

  it("has the Event Log place under Security Settings, and opens its editor", async () => {
    installFakeApi(editorRoutes());
    await edit(await open());
    await goto("Event Log");
    expect(await screen.findByRole("heading", { name: "Event Log" })).toBeInTheDocument();
    expect((await screen.findAllByText(/System|Application/)).length).toBeGreaterThan(0);
  });

  it("offers New… only where Group Policy Management allows adding", async () => {
    installFakeApi(editorRoutes());
    await edit(await open());
    await goto("Windows Defender Firewall with Advanced Security");
    expect(await screen.findByRole("button", { name: "New firewall rule" })).toBeInTheDocument();
    for (const place of ["Password Policy", "Software Settings", "Policy-based QoS", "Policies"]) {
      await goto(place);
      expect(screen.queryByRole("button", { name: /^New/ })).toBeNull();
    }
  });

  it("offers no New… to someone with gpo.view only", async () => {
    installFakeApi(editorRoutes(sessionView({ isSuperAdmin: false, permissions: [...base, "gpo.view"] })));
    await edit(await open());
    await goto("Windows Defender Firewall with Advanced Security");
    await screen.findByText("Profiles");
    expect(screen.queryByRole("button", { name: /^New/ })).toBeNull();
    expect(screen.getByText(/Changes need the Group Policy manage permission/)).toBeInTheDocument();
  });

  it("says once why an area cannot be changed, and what the GPO holds there", async () => {
    installFakeApi(editorRoutes());
    await edit(await open());
    await goto("Policy-based QoS");
    expect(await screen.findAllByText(/Read-only here: no supported API changes this/)).toHaveLength(1);
    expect(screen.getByText("This GPO holds no settings here.")).toBeInTheDocument();
  });

  it("collects audit changes in the Pending changes bar, keeps them while another place is open, and drops them on Discard", async () => {
    installFakeApi(
      routes(admin, { ...RESULTS, "group_policy.backup_read": { gpoId: BASELINE.id } }, { "GET /devices/:id/gpo/edit/model": ok(AUDIT) }),
    );
    await edit(await open());
    expect(screen.queryByRole("region", { name: "Pending changes" })).toBeNull();
    await goto("Advanced Audit Policy Configuration");
    await userEvent.selectOptions(await screen.findByLabelText("Audit Logon audits"), "3");
    const bar = screen.getByRole("region", { name: "Pending changes" });
    expect(within(bar).getByText("Pending changes (1)")).toBeInTheDocument();
    await goto("Software Settings");
    expect(within(screen.getByRole("region", { name: "Pending changes" })).getByText("Pending changes (1)")).toBeInTheDocument();
    await goto("Advanced Audit Policy Configuration");
    expect(screen.getByLabelText("Audit Logon audits")).toHaveValue("3");
    await userEvent.click(within(screen.getByRole("region", { name: "Pending changes" })).getByRole("button", { name: "Discard" }));
    expect(screen.queryByRole("region", { name: "Pending changes" })).toBeNull();
    expect(screen.getByLabelText("Audit Logon audits")).toHaveValue("n");
  });

  it("still asks for a Default policy's name in full, and for a reason, before it saves", async () => {
    const TID = "99999999-9999-9999-9999-999999999999";
    installFakeApi(
      routes(admin, { ...RESULTS, "group_policy.gpo_get": { ...DETAIL, ...DEFAULT, reportLinks: [], trustees: [] }, "group_policy.backup_read": { gpoId: DEFAULT.id } }, {
        "GET /devices/:id/gpo/edit/model": ok(SEC),
        "POST /devices/:id/gpo/edit/plan": ok({ transferId: TID, parts: 1, zipSha256: "a".repeat(64), summary: "1 file(s) change", versions: { computer: ver(3), user: ver(0) }, area: "security", diff: [{ file: "x", op: "+", text: "MinimumPasswordLength = 9" }] }),
      }),
    );
    await open();
    const def = screen.getByText("Default Domain Policy", { selector: "td" }).closest("tr")!;
    await edit(def);
    await goto("Password Policy");
    await userEvent.click(within((await screen.findByText("Minimum password length")).closest("tr")!).getByRole("button", { name: "Change" }));
    const editor = await screen.findByRole("dialog", { name: "Minimum password length" });
    await userEvent.clear(within(editor).getByLabelText(/^Value/));
    await userEvent.type(within(editor).getByLabelText(/^Value/), "9");
    await userEvent.click(within(editor).getByRole("button", { name: "Review and save…" }));
    const dialog = await screen.findByRole("dialog", { name: "Minimum password length" });
    await userEvent.type(await within(dialog).findByLabelText(/Why/), "Raise the minimum length");
    const save = within(dialog).getByRole("button", { name: "Save" });
    expect(save).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/Type its name/), "Default Domain");
    expect(save).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/Type its name/), " Policy");
    expect(save).toBeEnabled();
  });

  it("opens from the detail dialog's Edit, and a created GPO opens in the editor", async () => {
    const api = installFakeApi(routes(admin, RESULTS, {
      "GET /winmod/runs/:id": (req: { params: Record<string, string> }) =>
        ok({
          runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ok: true,
          data: req.params.id === "group_policy.gpo_create" ? { gpoId: ORPHAN.id, gpoName: "Fresh", id: ORPHAN.id } : { summary: "done" },
        }),
    }));
    const row = await open();
    await userEvent.click(within(row).getByRole("button", { name: "Details" }));
    const dlg = await screen.findByRole("dialog", { name: "Workstation baseline" });
    await userEvent.click(await within(dlg).findByRole("button", { name: "Edit" }));
    expect(await screen.findByRole("tree", { name: "Group Policy tree" })).toBeInTheDocument();
    expect(screen.queryByRole("dialog", { name: "Workstation baseline" })).toBeNull();
    await userEvent.click(screen.getByRole("button", { name: "All GPOs" }));
    await userEvent.click(screen.getByRole("radio", { name: "GPOs" }));
    await userEvent.click(await screen.findByRole("button", { name: "Create a GPO" }));
    const create = await screen.findByRole("dialog", { name: "Create a GPO" });
    await userEvent.type(within(create).getByLabelText(/^Name/), "Fresh");
    await userEvent.type(within(create).getByLabelText(/Why/), "A new baseline for the pilot");
    await userEvent.click(within(create).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(winmod(api, "group_policy.gpo_create")).toBeTruthy());
    expect(await screen.findByRole("tree", { name: "Group Policy tree" })).toBeInTheDocument();
  });
});

describe("the GPO editor in a window of its own", () => {
  it("fills the window with no console around it", async () => {
    installFakeApi(routes(admin, RESULTS));
    renderApp(`/devices/d1/gpo/${BASELINE.id}/edit`);
    expect(await screen.findByRole("tree", { name: "Group Policy tree" })).toBeInTheDocument();
    expect(screen.queryByRole("navigation", { name: "Main" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Pop out" })).toBeNull();
    expect(screen.queryByRole("button", { name: "All GPOs" })).toBeNull();
  });

  it("is opened from the page by Pop out, one window for each device and GPO", async () => {
    installFakeApi(routes(admin, RESULTS));
    const win = { closed: false, focus: vi.fn() } as unknown as Window;
    const open = vi.spyOn(window, "open").mockReturnValue(win);
    renderApp("/devices/d1?tab=roles");
    const row = (await screen.findByText("Workstation baseline", { selector: "td" })).closest("tr")!;
    await userEvent.click(within(row).getByRole("button", { name: "Edit" }));
    await userEvent.click(await screen.findByRole("button", { name: "Pop out" }));
    expect(open).toHaveBeenCalledWith(`/devices/d1/gpo/${BASELINE.id}/edit`, `easyrmm-gpo-d1-${BASELINE.id}`, expect.any(String));
    await userEvent.click(screen.getByRole("button", { name: "Pop out" }));
    expect(open).toHaveBeenCalledTimes(1);
    expect(win.focus).toHaveBeenCalledTimes(2);
    (win as { closed: boolean }).closed = true;
    open.mockRestore();
  });

  it("says so when the browser blocks the window", async () => {
    installFakeApi(routes(admin, RESULTS));
    const open = vi.spyOn(window, "open").mockReturnValue(null);
    renderApp("/devices/d1?tab=roles");
    const row = (await screen.findByText("Workstation baseline", { selector: "td" })).closest("tr")!;
    await userEvent.click(within(row).getByRole("button", { name: "Edit" }));
    await userEvent.click(await screen.findByRole("button", { name: "Pop out" }));
    expect(await screen.findByText(/The browser blocked the new window/)).toBeInTheDocument();
    open.mockRestore();
  });
});
