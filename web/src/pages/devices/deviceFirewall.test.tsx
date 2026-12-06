import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { FirewallDrift, FirewallRule, FirewallRules, FirewallStatus, FirewallTemplate } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device } from "../../test/fixtures";
import { renderWithProviders } from "../../test/render";
import { DeviceFirewall } from "./DeviceFirewall";

// The Firewall tab (ADR-0089): profile cards, the rules table with filters, the rule and profile dialogs and the drift card.

const AGENT = {
  version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z",
  enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null,
};
const WIN = device("d1", "FRONT-DESK", { platform: "windows", agent: AGENT });

const profile = (name: string, enabled: boolean, inbound: string) => ({
  name, enabled, defaultInboundAction: inbound, defaultOutboundAction: "Allow", logAllowed: false, logBlocked: name === "Public", logFileName: "", logMaxSizeKb: 4096,
});
const STATUS: FirewallStatus = {
  profiles: [profile("Domain", true, "Block"), profile("Private", true, "Block"), profile("Public", false, "Allow")],
  rules: { total: 312, enabled: 118, inbound: 200, outbound: 112 },
};
const rule = (name: string, over: Partial<FirewallRule> = {}): FirewallRule => ({
  name: `{${name}}`, displayName: name, description: "", group: "", direction: "Inbound", action: "Allow", enabled: true, profile: "Any",
  protocol: "TCP", localPort: "443", remotePort: "Any", program: "Any", remoteAddress: "Any", ...over,
});
const RULES: FirewallRules = {
  total: 2, returned: 2, truncated: false,
  rules: [rule("Allow web", { localPort: "80,443", profile: "Domain,Private" }), rule("Block telnet", { action: "Block", localPort: "23", enabled: false })],
};
const TEMPLATE: FirewallTemplate = {
  id: "t1", organizationId: "o1", name: "Baseline", description: "", preset: "", profiles: {}, rules: [], createdAt: "2026-11-01T10:00:00Z", updatedAt: "2026-11-01T10:00:00Z",
};
const UNCHECKED: FirewallDrift = { deviceId: "d1", templateId: null, templateName: "", status: "unchecked", incomplete: false, findings: [], checkedAt: null };

const MANAGER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "device.configure"] });
const VIEWER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] });

function routes(
  session: ReturnType<typeof sessionView>,
  over: { rules?: FirewallRules; templates?: FirewallTemplate[]; drift?: FirewallDrift; choices?: unknown; library?: unknown[]; ports?: { ssh: string[]; rdp: string[] } } = {},
) {
  const results: Record<string, unknown> = { "windows_firewall.status": STATUS, "windows_firewall.rules": over.rules ?? RULES };
  if (over.choices) results["windows_firewall.choices"] = over.choices;
  return {
    ...baseRoutes(session),
    "GET /devices/:id/firewall/policy/ports": ok(over.ports ?? { ssh: ["22"], rdp: ["3389"] }),
    "POST /devices/:id/winmod-read/:action": (req: { params: Record<string, string> }) =>
      ok({ action: req.params.action, takenAt: null, stale: true, data: null, refreshing: true, offline: false, runId: req.params.action }),
    "POST /devices/:id/winmod/:action": (req: { params: Record<string, string> }) =>
      ok({ jobId: "j", runId: `change-${req.params.action}`, action: req.params.action, status: "queued", expiresAt: "2026-11-26T11:00:00Z" }),
    "GET /winmod/runs/:id": (req: { params: Record<string, string> }) =>
      ok({
        runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ok: true,
        data: results[req.params.id!] ?? { summary: "done", name: "x" },
      }),
    "GET /firewall/templates": ok({ items: over.templates ?? [] }),
    "GET /devices/:id/changes": ok({ changes: [] }),
    "GET /firewall/library": ok({ items: over.library ?? [] }),
    "GET /devices/:id/firewall/drift": ok(over.drift ?? UNCHECKED),
  } as Parameters<typeof installFakeApi>[0];
}

const change = (api: ReturnType<typeof installFakeApi>, action: string) =>
  api.callsTo("POST /devices/:id/winmod/:action").find((c) => c.params.action === action);

describe("Firewall tab", () => {
  it("shows the three profiles, the rules and an unchecked drift state", async () => {
    installFakeApi(routes(MANAGER));
    renderWithProviders(<DeviceFirewall device={WIN} />);

    const publicCard = (await screen.findByText("Public profile")).closest("section")!;
    expect(screen.getByText("Domain profile")).toBeInTheDocument();
    expect(screen.getByText("Private profile")).toBeInTheDocument();
    expect(within(publicCard).getByText("Off")).toBeInTheDocument();
    expect(within(publicCard).getByText("blocked")).toBeInTheDocument();

    expect(await screen.findByText("Allow web")).toBeInTheDocument();
    expect(screen.getByText("Block telnet")).toBeInTheDocument();
    expect(screen.getByText("Not checked")).toBeInTheDocument();
    expect(screen.getByText(/2 rules\. The computer has 312 in all, 118 enabled/)).toBeInTheDocument();
  });

  it("reads again with the filters and the search text", async () => {
    const api = installFakeApi(routes(MANAGER));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    await screen.findByText("Allow web");

    await userEvent.selectOptions(screen.getByLabelText("Direction"), "Outbound");
    await userEvent.selectOptions(screen.getByLabelText("Action"), "Block");
    await userEvent.selectOptions(screen.getByLabelText("State"), "false");
    await userEvent.type(screen.getByLabelText("Search"), "telnet");
    await userEvent.click(screen.getByRole("button", { name: "Search" }));

    await waitFor(() => {
      const last = api.callsTo("POST /devices/:id/winmod-read/:action").filter((c) => c.params.action === "windows_firewall.rules").at(-1)!;
      expect(last.body).toEqual({ params: { direction: "Outbound", action: "Block", enabled: false, search: "telnet" } });
    });
    await userEvent.click(screen.getByRole("button", { name: "Clear filters" }));
    expect(screen.getByLabelText("Direction")).toHaveValue("");
  });

  it("says when the list was cut off", async () => {
    installFakeApi(routes(MANAGER, { rules: { ...RULES, total: 400, returned: 2, truncated: true } }));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    expect(await screen.findByText(/Showing 2 of 400 rules; narrow the list/)).toBeInTheDocument();
  });

  it("creates a rule with only the fields that were set", async () => {
    const api = installFakeApi(routes(MANAGER));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    await userEvent.click(await screen.findByRole("button", { name: "Create rule" }));

    const dlg = await screen.findByRole("dialog");
    const create = within(dlg).getByRole("button", { name: "Create rule" });
    expect(create).toBeDisabled();
    await userEvent.type(within(dlg).getByLabelText("Name"), "Allow SSH");
    await userEvent.type(within(dlg).getByLabelText("Local ports"), "22");
    // Ports need TCP or UDP.
    expect(within(dlg).getByRole("alert")).toHaveTextContent("Ports need the TCP or UDP protocol.");
    expect(create).toBeDisabled();
    await userEvent.selectOptions(within(dlg).getByLabelText("Protocol"), "TCP");
    await userEvent.type(within(dlg).getByLabelText("Remote addresses"), "LocalSubnet");
    await userEvent.click(within(dlg).getByLabelText("Domain"));
    await userEvent.click(create);

    await waitFor(() => expect(change(api, "windows_firewall.rule_create")).toBeTruthy());
    expect(change(api, "windows_firewall.rule_create")!.body).toEqual({
      params: { displayName: "Allow SSH", direction: "Inbound", action: "Allow", protocol: "TCP", localPort: "22", remoteAddress: "LocalSubnet", profile: "Domain" },
      confirm: "windows_firewall.rule_create:Allow SSH",
    });
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
  });

  it("offers Remote Desktop on the port the computer reported, and never on 3389 as a guess", async () => {
    const rdp = { id: "rdp", label: "Remote Desktop", description: "RDP.", platforms: ["windows"], rules: [{ protocol: "tcp", port: "3389" }], scope: "any", resolve: "rdp_port" };
    // The computer has not said: the entry is shown but cannot be chosen.
    installFakeApi(routes(MANAGER, { library: [rdp], ports: { ssh: [], rdp: [] } }));
    const first = renderWithProviders(<DeviceFirewall device={WIN} />);
    await userEvent.click(await screen.findByRole("button", { name: "Create rule" }));
    expect(await screen.findByRole("option", { name: "Remote Desktop (port not reported yet)" })).toBeDisabled();
    first.unmount();
    // It says 3390: the rule is for 3390.
    installFakeApi(routes(MANAGER, { library: [rdp], choices: { services: [], adapters: [], rdpPorts: ["3390"], sshPorts: [], truncated: false } }));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    await userEvent.click(await screen.findByRole("button", { name: "Create rule" }));
    const dlg = await screen.findByRole("dialog");
    await waitFor(() => expect(within(dlg).getByRole("option", { name: "Remote Desktop" })).toBeEnabled());
    await userEvent.selectOptions(within(dlg).getByLabelText("Add from the library"), "rdp");
    expect(within(dlg).getByLabelText("Local ports")).toHaveValue("3390");
  });

  it("edits a rule and sends only what changed", async () => {
    const api = installFakeApi(routes(MANAGER));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    await userEvent.click(await screen.findByRole("button", { name: "Actions for Allow web" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Edit…" }));

    const dlg = await screen.findByRole("dialog");
    expect(within(dlg).getByLabelText("Name")).toHaveValue("Allow web");
    expect(within(dlg).getByLabelText("Local ports")).toHaveValue("80,443");
    await userEvent.click(within(dlg).getByLabelText("Rule is enabled"));
    const ports = within(dlg).getByLabelText("Local ports");
    await userEvent.clear(ports);
    await userEvent.type(ports, "8080");
    await userEvent.click(within(dlg).getByRole("button", { name: "Save changes" }));

    await waitFor(() => expect(change(api, "windows_firewall.rule_update")).toBeTruthy());
    expect(change(api, "windows_firewall.rule_update")!.body).toEqual({
      params: { ruleId: "{Allow web}", displayName: "Allow web", enabled: false, localPort: "8080" },
      confirm: "windows_firewall.rule_update:Allow web",
    });
  });

  it("deletes a rule after the dialog names it", async () => {
    const api = installFakeApi(routes(MANAGER));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    await userEvent.click(await screen.findByRole("button", { name: "Actions for Block telnet" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Delete…" }));
    const dlg = await screen.findByRole("dialog");
    expect(dlg).toHaveTextContent("Block telnet");
    await userEvent.click(within(dlg).getByRole("button", { name: "Delete rule" }));
    await waitFor(() => expect(change(api, "windows_firewall.rule_delete")).toBeTruthy());
    expect(change(api, "windows_firewall.rule_delete")!.body).toEqual({
      params: { displayName: "Block telnet", ruleId: "{Block telnet}" },
      confirm: "windows_firewall.rule_delete:Block telnet",
    });
  });

  it("changes the right rule when two share a display name, by its own Name", async () => {
    const twins: FirewallRules = { total: 2, returned: 2, truncated: false, rules: [rule("Twin", { name: "{AAA}", localPort: "80" }), rule("Twin", { name: "{BBB}", localPort: "8080" })] };
    const api = installFakeApi(routes(MANAGER, { rules: twins }));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    const rows = await screen.findAllByText("Twin");
    const second = rows[1]!.closest("tr") as HTMLElement;
    await userEvent.click(within(second).getByRole("button", { name: /^Actions for / }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Edit…" }));
    const dlg = await screen.findByRole("dialog");
    const ports = within(dlg).getByLabelText("Local ports");
    expect(ports).toHaveValue("8080");
    await userEvent.clear(ports);
    await userEvent.type(ports, "9090");
    await userEvent.click(within(dlg).getByRole("button", { name: "Save changes" }));
    await waitFor(() => expect(change(api, "windows_firewall.rule_update")).toBeTruthy());
    expect((change(api, "windows_firewall.rule_update")!.body as { params: unknown }).params).toEqual({ ruleId: "{BBB}", displayName: "Twin", localPort: "9090" });
  });

  it("changes a rule EasyRMM did not add behind the revert window: the foreign actions, each with a new operation ID", async () => {
    const foreign: FirewallRules = { total: 1, returned: 1, truncated: false, rules: [rule("Vendor rule", { viaChange: true, localPort: "5000" })] };
    const api = installFakeApi(routes(MANAGER, { rules: foreign }));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    // edit
    await userEvent.click(await screen.findByRole("button", { name: "Actions for Vendor rule" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Edit…" }));
    let dlg = await screen.findByRole("dialog");
    const ports = within(dlg).getByLabelText("Local ports");
    await userEvent.clear(ports);
    await userEvent.type(ports, "5001");
    await userEvent.click(within(dlg).getByRole("button", { name: "Save changes" }));
    await waitFor(() => expect(change(api, "windows_firewall.foreign_update")).toBeTruthy());
    const update = (change(api, "windows_firewall.foreign_update")!.body as { params: Record<string, unknown> }).params;
    expect(update).toMatchObject({ ruleId: "{Vendor rule}", displayName: "Vendor rule", localPort: "5001" });
    expect(update.opId).toMatch(/^[0-9a-f-]{36}$/);
    expect(change(api, "windows_firewall.rule_update")).toBeFalsy();
    // delete
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
    await userEvent.click(await screen.findByRole("button", { name: "Actions for Vendor rule" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Delete…" }));
    dlg = await screen.findByRole("dialog");
    await userEvent.click(within(dlg).getByRole("button", { name: "Delete rule" }));
    await waitFor(() => expect(change(api, "windows_firewall.foreign_delete")).toBeTruthy());
    const del = (change(api, "windows_firewall.foreign_delete")!.body as { params: Record<string, unknown> }).params;
    expect(del).toMatchObject({ displayName: "Vendor rule", ruleId: "{Vendor rule}" });
    expect(del.opId).not.toBe(update.opId);
    expect(change(api, "windows_firewall.rule_delete")).toBeFalsy();
  });

  it("says why a Group Policy rule cannot be changed, and offers a copy", async () => {
    const gp: FirewallRules = {
      total: 1, returned: 1, truncated: false,
      rules: [rule("Policy rule", { store: "GroupPolicy", gpo: "Baseline", editable: false, why: "Set by Group Policy (Baseline)." })],
    };
    installFakeApi(routes(MANAGER, { rules: gp }));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    const row = (await screen.findByText("Policy rule")).closest("tr") as HTMLElement;
    await userEvent.click(within(row).getByRole("button", { name: /^Actions for / }));
    expect(await screen.findByRole("menuitem", { name: "Set by Group Policy (Baseline)." })).toBeInTheDocument();
    expect(screen.queryByRole("menuitem", { name: "Edit…" })).not.toBeInTheDocument();
    expect(screen.queryByRole("menuitem", { name: "Delete…" })).not.toBeInTheDocument();
    expect(screen.getByRole("menuitem", { name: "Copy as a new rule…" })).toBeInTheDocument();
  });

  it("turns a rule off from the menu", async () => {
    const api = installFakeApi(routes(MANAGER));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    const row = (await screen.findByText("Allow web")).closest("tr") as HTMLElement;
    await userEvent.click(within(row).getByRole("button", { name: /^Actions for / }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Disable" }));
    await waitFor(() => expect(change(api, "windows_firewall.rule_enable")).toBeTruthy());
    expect(change(api, "windows_firewall.rule_enable")!.body).toEqual({
      params: { displayName: "Allow web", ruleId: "{Allow web}", enabled: false },
      confirm: "windows_firewall.rule_enable:Allow web",
    });
  });

  it("lists the computer's installed programs in the Program drop-down", async () => {
    const r = routes(MANAGER) as Record<string, unknown>;
    const base = r["GET /winmod/runs/:id"] as (req: { params: Record<string, string> }) => unknown;
    r["GET /winmod/runs/:id"] = (req: { params: Record<string, string> }) =>
      req.params.id === "windows_firewall.programs"
        ? ok({ runId: req.params.id, deviceId: "d1", action: "x", version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ok: true, data: { total: 1, returned: 1, truncated: false, offset: 0, programs: [{ name: "Contoso Agent", publisher: "", version: "3.1", installLocation: "", executable: "C:\\Contoso\\agent.exe" }] } })
        : base(req);
    installFakeApi(r as Parameters<typeof installFakeApi>[0]);
    renderWithProviders(<DeviceFirewall device={WIN} />);
    await userEvent.click(await screen.findByRole("button", { name: "Create rule" }));
    const dlg = await screen.findByRole("dialog");
    expect(await within(dlg).findByRole("option", { name: "Contoso Agent 3.1" })).toBeInTheDocument();
  });

  it("shows the failure of a change inside the dialog", async () => {
    const r = routes(MANAGER) as Record<string, unknown>;
    r["GET /winmod/runs/:id"] = (req: { params: Record<string, string> }) =>
      req.params.id!.startsWith("change-")
        ? ok({ runId: req.params.id, deviceId: "d1", action: "x", version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ok: false, failure: { code: "already_exists", message: "A firewall rule with that name already exists." } })
        : ok({ runId: req.params.id, deviceId: "d1", action: "x", version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ok: true, data: req.params.id === "windows_firewall.status" ? STATUS : RULES });
    installFakeApi(r as Parameters<typeof installFakeApi>[0]);
    renderWithProviders(<DeviceFirewall device={WIN} />);
    await userEvent.click(await screen.findByRole("button", { name: "Create rule" }));
    const dlg = await screen.findByRole("dialog");
    await userEvent.type(within(dlg).getByLabelText("Name"), "Allow web");
    await userEvent.click(within(dlg).getByRole("button", { name: "Create rule" }));
    expect(await within(dlg).findByText(/already exists/)).toBeInTheDocument();
    expect(screen.getByRole("dialog")).toBeInTheDocument();
  });

  it("changes a profile and warns when it weakens the firewall", async () => {
    const api = installFakeApi(routes(MANAGER));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    await userEvent.click(await screen.findByRole("button", { name: "Change the Domain profile" }));
    const dlg = await screen.findByRole("dialog");
    const apply = within(dlg).getByRole("button", { name: "Apply" });
    expect(apply).toBeDisabled();
    await userEvent.click(within(dlg).getByLabelText("Firewall is on"));
    expect(within(dlg).getByRole("alert")).toHaveTextContent(/more exposed/);
    await userEvent.click(apply);
    await waitFor(() => expect(change(api, "windows_firewall.profile_set")).toBeTruthy());
    expect(change(api, "windows_firewall.profile_set")!.body).toEqual({
      params: { profile: "Domain", enabled: false },
      confirm: "windows_firewall.profile_set:Domain",
    });
  });

  it("offers no changes to someone who may only view", async () => {
    installFakeApi(routes(VIEWER));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    await screen.findByText("Allow web");
    expect(screen.queryByRole("button", { name: "Create rule" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /^Actions for / })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /^Change the/ })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Check now" })).not.toBeInTheDocument();
  });

  it("checks drift against a template and lists the findings", async () => {
    const drifted: FirewallDrift = {
      deviceId: "d1", templateId: "t1", templateName: "Baseline", status: "drifted", incomplete: false, checkedAt: "2026-11-26T10:00:00Z",
      findings: [
        { kind: "missing", subject: "Allow RDP", detail: "No enabled rule with this name exists." },
        { kind: "profile", subject: "Public", detail: "enabled: expected true, found false" },
      ],
    };
    const r = routes(MANAGER, { templates: [TEMPLATE] }) as Record<string, unknown>;
    r["POST /devices/:id/firewall/drift"] = ok(drifted);
    const api = installFakeApi(r as Parameters<typeof installFakeApi>[0]);
    renderWithProviders(<DeviceFirewall device={WIN} />);

    await userEvent.click(await screen.findByRole("button", { name: "Check now" }));
    expect(await screen.findByText("Drifted from the template")).toBeInTheDocument();
    expect(screen.getByText("Allow RDP")).toBeInTheDocument();
    expect(screen.getByText(/enabled: expected true, found false/)).toBeInTheDocument();
    expect(api.call("POST /devices/:id/firewall/drift").body).toEqual({ templateId: "t1" });
    // The check read the profiles and the enabled rules just before comparing.
    const reads = api.callsTo("POST /devices/:id/winmod-read/:action");
    expect(reads.some((c) => c.params.action === "windows_firewall.rules" && JSON.stringify((c.body as { params: unknown }).params) === '{"enabled":true}')).toBe(true);
  });

  it("shows why a drift check could not run", async () => {
    const r = routes(MANAGER, { templates: [TEMPLATE] }) as Record<string, unknown>;
    r["POST /devices/:id/firewall/drift"] = fail(409, "firewall_not_read", "Read the computer's firewall first.");
    installFakeApi(r as Parameters<typeof installFakeApi>[0]);
    renderWithProviders(<DeviceFirewall device={WIN} />);
    await userEvent.click(await screen.findByRole("button", { name: "Check now" }));
    expect(await screen.findByRole("alert")).toHaveTextContent("Read the computer's firewall first.");
  });

  it("says there are no templates to compare with", async () => {
    installFakeApi(routes(MANAGER));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    expect(await screen.findByText(/no firewall templates yet/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Check now" })).not.toBeInTheDocument();
  });

  it("shows a compliant result", async () => {
    installFakeApi(routes(MANAGER, {
      templates: [TEMPLATE],
      drift: { deviceId: "d1", templateId: "t1", templateName: "Baseline", status: "compliant", incomplete: true, findings: [], checkedAt: "2026-11-26T10:00:00Z" },
    }));
    renderWithProviders(<DeviceFirewall device={WIN} />);
    expect(await screen.findByText("Matches the template")).toBeInTheDocument();
    expect(screen.getByText(/rule list was cut off/)).toBeInTheDocument();
  });
});
