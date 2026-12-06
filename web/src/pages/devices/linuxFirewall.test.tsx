import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { LinuxFirewallRules, LinuxFirewallState, LinuxFirewallTemplate } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { device, job, jobRun } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { refusalOf, ruleText } from "./DeviceLinuxFirewall";
import { failureText } from "./modules/winmod";

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const SERVER = device("d1", "DB-01", { platform: "linux", osDescription: "Ubuntu 24.04", agent: AGENT, canRunScripts: true, canCheckHardening: true, canHarden: true });
const READ_ONLY_DEVICE = { ...SERVER, canCheckHardening: false, canHarden: false };

const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "script.run", "device.harden", "job.view"] });
const READ_ONLY = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] });

const CHECKED = "2026-11-01T10:00:00Z";

const TEMPLATE: LinuxFirewallTemplate = {
  id: "t1",
  organizationId: "o1",
  name: "Web server",
  backend: "ufw",
  createdAt: CHECKED,
  rules: [
    { action: "allow", direction: "in", protocol: "tcp", port: "22", address: "10.0.0.0/8" },
    { action: "allow", direction: "in", protocol: "tcp", port: "443" },
  ],
};
const NFT_TEMPLATE: LinuxFirewallTemplate = { ...TEMPLATE, id: "t2", name: "nft base", backend: "nftables", rules: [] };

const STATE: LinuxFirewallState = {
  deviceId: "d1",
  known: true,
  backend: "ufw",
  layer: "",
  active: true,
  version: "ufw 0.36.2",
  persistent: true,
  available: ["ufw", "nftables"],
  checkedAt: CHECKED,
  template: null,
  drift: null,
  canChange: true,
};

const RULES: LinuxFirewallRules = {
  deviceId: "d1",
  backend: "ufw",
  listedAt: CHECKED,
  rules: [
    { id: "22/tcp ALLOW IN 10.0.0.0/8", section: "ufw", raw: "22/tcp ALLOW IN 10.0.0.0/8" },
    { id: "443/tcp ALLOW IN Anywhere", section: "ufw", raw: "443/tcp ALLOW IN Anywhere" },
  ],
  chains: [{ name: "default", table: "ufw", policy: "deny (incoming), allow (outgoing)" }],
  appProfiles: ["OpenSSH", "Nginx Full"],
};

const LIBRARY = [
  { id: "https", label: "HTTPS", description: "Secure web.", platforms: ["linux", "windows"], rules: [{ protocol: "tcp", port: "443" }], scope: "any", ufw: "Nginx HTTPS", firewalld: "https" },
  { id: "ssh", label: "SSH", description: "Remote shell.", platforms: ["linux"], rules: [{ protocol: "tcp", port: "22" }], scope: "any", resolve: "ssh_ports" },
];

const NEVER: LinuxFirewallState = { ...STATE, known: false, backend: "unknown", available: [], checkedAt: null, version: "", persistent: null };
const NEVER_RULES: LinuxFirewallRules = { deviceId: "d1", backend: "unknown", rules: [], chains: [], appProfiles: [], listedAt: null };

function routes(session = ADMIN, dev = SERVER, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(session),
    "GET /devices/:id/firewall/policy/ports": ok({ ssh: ["22"], rdp: ["3389"] }),
    ...unreportedRoutes(),
    "GET /devices/:id": ok(dev),
    "GET /devices/:id/firewall/linux/status": ok(STATE),
    "GET /devices/:id/firewall/linux/rules": ok(RULES),
    "GET /firewall/linux/templates": ok({ items: [TEMPLATE, NFT_TEMPLATE] }),
    "GET /job-runs": ok({ items: [] }),
    "GET /devices/:id/changes": ok({ changes: [] }),
    "GET /firewall/library": ok({ items: LIBRARY }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("ruleText", () => {
  it("says a rule in a few words", () => {
    expect(ruleText({ action: "allow", direction: "in", protocol: "tcp", port: "443" })).toBe("Allow inbound tcp 443");
    expect(ruleText({ action: "deny", direction: "out", protocol: "udp", port: "53", address: "192.0.2.0/24" })).toBe("Deny outbound udp 53 to 192.0.2.0/24");
    expect(ruleText({ action: "reject", direction: "in", protocol: "any", address: "10.1.1.1", zone: "dmz" })).toBe("Reject inbound any traffic from 10.1.1.1 in zone dmz");
  });
});

describe("what the computer refused", () => {
  const run = (error: string, status: "failed" | "succeeded" = "failed") => jobRun("r1", "d1", "DB-01", status, { error });

  it("reads the code and the reason from a refused run", () => {
    const r = refusalOf(run("The script finished, but refused the change (would_cut_agent): That rule would cut this computer off from EasyRMM: it blocks outbound port 443. Nothing was changed."));
    expect(r?.code).toBe("would_cut_agent");
    expect(r?.title).toBe("Not changed: this would cut the computer off from EasyRMM");
    expect(r?.reason).toContain("it blocks outbound port 443");
    expect(refusalOf(run("The script finished, but refused the change (rule_changed): Read the rules again."))?.title).toBe("Not removed: the rule is not the one you saw");
    expect(refusalOf(run("The script finished, but refused the change (something_new): x."))?.title).toBe("Not changed: the computer refused");
  });

  it("ignores runs that did not end in a refusal", () => {
    expect(refusalOf(undefined)).toBeNull();
    expect(refusalOf(run("", "succeeded"))).toBeNull();
    expect(refusalOf(run("The agent was lost."))).toBeNull();
  });

  it("shows the refusal above the firewall", async () => {
    installFakeApi(
      routes(ADMIN, SERVER, {
        "GET /job-runs": ok({ items: [run("The script finished, but refused the change (needed_rule): That rule cannot be removed: It allows established connections. Nothing was changed.")] }),
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    expect(await screen.findByText("Not removed: the computer needs this rule")).toBeInTheDocument();
    expect(screen.getByText(/It allows established connections/)).toBeInTheDocument();
  });

  it("explains the Windows refusals", () => {
    for (const code of ["would_cut_agent", "agent_not_found", "agent_unreachable", "agent_guard_rule"]) {
      expect(failureText({ code, message: "raw" })).not.toBe("raw");
    }
    expect(failureText({ code: "other", message: "raw" })).toBe("raw");
  });
});

describe("a Linux device's firewall", () => {
  it("shows the backend, the rules, the policies and the application profiles", async () => {
    installFakeApi(routes());
    renderApp("/devices/d1?tab=firewall");
    const backend = (await screen.findByRole("heading", { name: "Firewall", level: 2 })).closest("section") as HTMLElement;
    expect(within(backend).getByText("ufw")).toBeInTheDocument();
    expect(within(backend).getByText("ufw 0.36.2")).toBeInTheDocument();
    expect(within(backend).getByText("nftables")).toBeInTheDocument();

    const table = screen.getByRole("table");
    expect(within(table).getByText("22/tcp ALLOW IN 10.0.0.0/8")).toBeInTheDocument();
    expect(within(table).getAllByRole("button", { name: /^Actions for / })).toHaveLength(2);
    expect(screen.getByText(/Default policy: default deny \(incoming\), allow \(outgoing\)/)).toBeInTheDocument();
    expect(screen.getByText("Nginx Full")).toBeInTheDocument();
  });

  it("offers a Firewall tab only on a Linux computer with an agent", async () => {
    installFakeApi(routes(ADMIN, { ...SERVER, platform: "macos" }));
    renderApp("/devices/d1");
    await screen.findByRole("heading", { name: "DB-01" });
    expect(screen.queryByRole("tab", { name: "Firewall" })).not.toBeInTheDocument();
  });

  it("says so when the firewall has not been read, and reads it", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(ADMIN, SERVER, {
        "GET /devices/:id/firewall/linux/status": ok(NEVER),
        "GET /devices/:id/firewall/linux/rules": ok(NEVER_RULES),
        "POST /devices/:id/firewall/linux/refresh": { status: 202, body: job("j9", "Firewall: read rules", { kind: "linux_firewall" }) },
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    expect(await screen.findByText("Not read yet", { selector: "h3, h2, p, div" })).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Read firewall" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/firewall/linux/refresh")).toHaveLength(1));
    expect(server.call("POST /devices/:id/firewall/linux/refresh").body).toEqual({ action: "rules" });
  });

  it("says when no firewall was found", async () => {
    installFakeApi(
      routes(ADMIN, SERVER, {
        "GET /devices/:id/firewall/linux/status": ok({ ...STATE, backend: "none", available: [] }),
        "GET /devices/:id/firewall/linux/rules": ok({ ...NEVER_RULES, backend: "none" }),
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    expect(await screen.findByText("No firewall to manage")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Add rule…" })).not.toBeInTheDocument();
  });

  it("adds a rule, adapting the form to the backend", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(ADMIN, SERVER, {
        "POST /devices/:id/firewall/linux/rules": { status: 202, body: job("j3", "Firewall: add rule", { kind: "linux_firewall" }) },
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    await user.click(await screen.findByRole("button", { name: "Add rule…" }));
    const dialog = await screen.findByRole("dialog", { name: "Add a firewall rule" });
    // ufw has directions and no zones.
    expect(within(dialog).getByLabelText("Direction")).toBeInTheDocument();
    expect(within(dialog).queryByLabelText("Zone")).not.toBeInTheDocument();
    await user.type(within(dialog).getByLabelText("Port"), "8443");
    await user.type(within(dialog).getByLabelText("Address"), "10.0.0.0/8");
    await user.type(within(dialog).getByLabelText("Comment"), "console");
    await user.selectOptions(within(dialog).getByLabelText("Direction"), "out");
    await user.click(within(dialog).getByRole("button", { name: "Add rule" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/firewall/linux/rules")).toHaveLength(1));
    expect(server.call("POST /devices/:id/firewall/linux/rules").body).toEqual({
      action: "allow",
      direction: "out",
      protocol: "tcp",
      port: "8443",
      address: "10.0.0.0/8",
      comment: "console",
    });
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
  });

  it("asks for a zone and only inbound rules on firewalld", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(ADMIN, SERVER, {
        "GET /devices/:id/firewall/linux/status": ok({ ...STATE, backend: "firewalld" }),
        "GET /devices/:id/firewall/linux/rules": ok({ ...RULES, backend: "firewalld", rules: [{ id: "public|service|ssh", section: "zone public", raw: "service ssh" }] }),
        "POST /devices/:id/firewall/linux/rules": { status: 202, body: job("j4", "Firewall: add rule", { kind: "linux_firewall" }) },
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    await user.click(await screen.findByRole("button", { name: "Add rule…" }));
    const dialog = await screen.findByRole("dialog", { name: "Add a firewall rule" });
    expect(within(dialog).queryByLabelText("Direction")).not.toBeInTheDocument();
    await user.type(within(dialog).getByLabelText("Zone"), "dmz");
    await user.type(within(dialog).getByLabelText("Port"), "80");
    await user.click(within(dialog).getByRole("button", { name: "Add rule" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/firewall/linux/rules")).toHaveLength(1));
    expect(server.call("POST /devices/:id/firewall/linux/rules").body).toMatchObject({ direction: "in", zone: "dmz", port: "80" });
  });

  it("shows the server's reasons beside the fields", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(ADMIN, SERVER, {
        "POST /devices/:id/firewall/linux/rules": fail(422, "validation_failed", "The request is invalid.", { "rule.port": "Enter a port from 1 to 65535, or a range such as 8000-8100." }),
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    await user.click(await screen.findByRole("button", { name: "Add rule…" }));
    const dialog = await screen.findByRole("dialog", { name: "Add a firewall rule" });
    await user.type(within(dialog).getByLabelText("Port"), "99999");
    await user.click(within(dialog).getByRole("button", { name: "Add rule" }));
    expect(await within(dialog).findByText(/Enter a port from 1 to 65535/)).toBeInTheDocument();
  });

  it("removes a rule by its id, after asking", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(ADMIN, SERVER, {
        "DELETE /devices/:id/firewall/linux/rules/:ruleId": { status: 202, body: job("j5", "Firewall: remove rule", { kind: "linux_firewall" }) },
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    const row = (await screen.findByText("443/tcp ALLOW IN Anywhere")).closest("tr") as HTMLElement;
    await user.click(within(row).getByRole("button", { name: /^Actions for / }));
    await user.click(await screen.findByRole("menuitem", { name: "Remove…" }));
    const dialog = await screen.findByRole("dialog", { name: "Remove this rule?" });
    expect(within(dialog).getByText("443/tcp ALLOW IN Anywhere")).toBeInTheDocument();
    expect(server.callsTo("DELETE /devices/:id/firewall/linux/rules/:ruleId")).toHaveLength(0);
    // The computer's name is typed first; the button stays off until it is.
    const remove = within(dialog).getByRole("button", { name: "Remove rule" });
    expect(remove).toBeDisabled();
    await user.type(within(dialog).getByLabelText("Type DB-01 to confirm"), "db-0");
    expect(remove).toBeDisabled();
    await user.type(within(dialog).getByLabelText("Type DB-01 to confirm"), "1");
    await user.click(remove);
    await waitFor(() => expect(server.callsTo("DELETE /devices/:id/firewall/linux/rules/:ruleId")).toHaveLength(1));
    const sent = server.call("DELETE /devices/:id/firewall/linux/rules/:ruleId");
    expect(decodeURIComponent(sent.path)).toContain("/rules/443/tcp ALLOW IN Anywhere");
    expect(sent.query.get("confirm")).toBe("db-01");
    expect(sent.query.get("opId")).toMatch(/^[0-9a-f-]{36}$/);
  });

  it("edits a rule in place through its menu, with the computer's name and the zones and interfaces it offers", async () => {
    const user = userEvent.setup();
    const listed: LinuxFirewallRules = {
      ...RULES,
      interfaces: [{ name: "eth0", state: "UP", addresses: ["10.0.0.5/24"] }],
      rules: [
        { id: "r1", section: "ufw", raw: "443/tcp ALLOW IN Anywhere", editable: true, owner: "easyrmm", fields: { action: "allow", direction: "in", protocol: "tcp", port: "443" } },
        { id: "r2", section: "ufw", raw: "weird rule", editable: false, why: "The form cannot show a rule with a log prefix.", owner: "other" },
      ],
    };
    const server = installFakeApi(
      routes(ADMIN, SERVER, {
        "GET /devices/:id/firewall/linux/rules": ok(listed),
        "PUT /devices/:id/firewall/linux/rules/:ruleId": { status: 202, body: job("j9", "Firewall: change rule", { kind: "linux_firewall" }) },
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    // A rule the form cannot show says why in the one menu, and offers no edit.
    const weird = (await screen.findByText("weird rule")).closest("tr") as HTMLElement;
    await user.click(within(weird).getByRole("button", { name: /^Actions for / }));
    expect(await screen.findByRole("menuitem", { name: "The form cannot show a rule with a log prefix." })).toBeInTheDocument();
    expect(screen.queryByRole("menuitem", { name: "Edit…" })).not.toBeInTheDocument();
    await user.keyboard("{Escape}");

    const row = (await screen.findByText("443/tcp ALLOW IN Anywhere")).closest("tr") as HTMLElement;
    await user.click(within(row).getByRole("button", { name: /^Actions for / }));
    await user.click(await screen.findByRole("menuitem", { name: "Edit…" }));
    const dialog = await screen.findByRole("dialog", { name: "Change this firewall rule" });
    expect(within(dialog).getByLabelText("Port")).toHaveValue("443");
    await user.selectOptions(within(dialog).getByLabelText("Interface"), "eth0");
    const save = within(dialog).getByRole("button", { name: "Save changes" });
    expect(save).toBeDisabled();
    await user.type(within(dialog).getByLabelText("Type DB-01 to confirm"), "DB-01");
    await user.click(save);
    await waitFor(() => expect(server.callsTo("PUT /devices/:id/firewall/linux/rules/:ruleId")).toHaveLength(1));
    const body = server.call("PUT /devices/:id/firewall/linux/rules/:ruleId").body as { confirm: string; opId: string; rule: unknown };
    expect(body.confirm).toBe("DB-01");
    expect(body.opId).toMatch(/^[0-9a-f-]{36}$/);
    expect(body.rule).toEqual({ action: "allow", direction: "in", protocol: "tcp", port: "443", interface: "eth0" });
  });

  it("starts a rule from a library entry", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(ADMIN, SERVER, { "POST /devices/:id/firewall/linux/rules": { status: 202, body: job("j8", "Firewall: add rule", { kind: "linux_firewall" }) } }),
    );
    renderApp("/devices/d1?tab=firewall");
    await user.click(await screen.findByRole("button", { name: "Add rule…" }));
    const dialog = await screen.findByRole("dialog", { name: "Add a firewall rule" });
    await within(dialog).findByRole("option", { name: "HTTPS" });
    // ufw names the application profile, so the rule is the profile's.
    await user.selectOptions(within(dialog).getByLabelText("Add from the library"), "https");
    await user.click(within(dialog).getByRole("button", { name: "Add rule" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/firewall/linux/rules")).toHaveLength(1));
    expect(server.call("POST /devices/:id/firewall/linux/rules").body).toMatchObject({ action: "allow", service: "Nginx HTTPS" });
  });

  it("offers SSH only on the ports sshd reported, and never guesses 22", async () => {
    const user = userEvent.setup();
    // No sshd reported: the entry is there but cannot be chosen.
    installFakeApi(routes(ADMIN, SERVER, { "GET /devices/:id/firewall/policy/ports": ok({ ssh: [], rdp: [] }) }));
    const { unmount } = renderApp("/devices/d1?tab=firewall");
    await user.click(await screen.findByRole("button", { name: "Add rule…" }));
    let dialog = await screen.findByRole("dialog", { name: "Add a firewall rule" });
    expect(await within(dialog).findByRole("option", { name: "SSH (port not reported yet)" })).toBeDisabled();
    unmount();
    // sshd on 2222: the rule is for 2222.
    const server = installFakeApi(
      routes(ADMIN, SERVER, {
        "GET /devices/:id/firewall/linux/rules": ok({ ...RULES, sshPorts: ["2222"] }),
        "POST /devices/:id/firewall/linux/rules": { status: 202, body: job("j10", "Firewall: add rule", { kind: "linux_firewall" }) },
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    await user.click(await screen.findByRole("button", { name: "Add rule…" }));
    dialog = await screen.findByRole("dialog", { name: "Add a firewall rule" });
    await user.selectOptions(await within(dialog).findByLabelText("Add from the library"), "ssh");
    await user.click(within(dialog).getByRole("button", { name: "Add rule" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/firewall/linux/rules")).toHaveLength(1));
    expect(server.call("POST /devices/:id/firewall/linux/rules").body).toMatchObject({ protocol: "tcp", port: "2222" });
  });

  it("changes nothing for someone who may only look", async () => {
    installFakeApi(routes(READ_ONLY, READ_ONLY_DEVICE, { "GET /devices/:id/firewall/linux/status": ok({ ...STATE, canChange: false }) }));
    renderApp("/devices/d1?tab=firewall");
    expect(await screen.findByText("22/tcp ALLOW IN 10.0.0.0/8")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Add rule…" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /^Actions for \d/ })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Read firewall" })).not.toBeInTheDocument();
    expect(screen.queryByLabelText("Assigned template")).not.toBeInTheDocument();
  });

  it("assigns a template of the device's backend, and shows the drift", async () => {
    const user = userEvent.setup();
    const state = { current: STATE };
    const server = installFakeApi(
      routes(ADMIN, SERVER, {
        "GET /devices/:id/firewall/linux/status": () => ok(state.current),
        "PUT /devices/:id/firewall/linux/template": () => {
          state.current = { ...STATE, template: TEMPLATE };
          return ok(state.current);
        },
        "POST /devices/:id/firewall/linux/drift-check": { status: 202, body: job("j6", "Firewall: check template", { kind: "linux_firewall" }) },
        "POST /devices/:id/firewall/linux/template/apply": { status: 202, body: job("j7", "Firewall: apply template", { kind: "linux_firewall" }) },
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    const select = await screen.findByLabelText("Assigned template");
    // Only the templates for ufw are offered.
    expect(within(select).getAllByRole("option").map((o) => o.textContent)).toEqual(["None", "Web server (ufw)"]);
    await user.selectOptions(select, "t1");
    await waitFor(() => expect(server.callsTo("PUT /devices/:id/firewall/linux/template")).toHaveLength(1));
    expect(server.call("PUT /devices/:id/firewall/linux/template").body).toEqual({ templateId: "t1" });
    expect(await screen.findByText("Not checked")).toBeInTheDocument();
    expect(screen.getByText("Allow inbound tcp 22 from 10.0.0.0/8")).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Check drift" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/firewall/linux/drift-check")).toHaveLength(1));
    await user.click(screen.getByRole("button", { name: "Apply template" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/firewall/linux/template/apply")).toHaveLength(1));
  });

  it("shows which of the template's rules are missing", async () => {
    installFakeApi(
      routes(ADMIN, SERVER, {
        "GET /devices/:id/firewall/linux/status": ok({
          ...STATE,
          template: TEMPLATE,
          drift: { status: "drifted", missing: 1, items: [{ index: 0, present: true }, { index: 1, present: false }], extras: ["0123456789ab"], checkedAt: CHECKED },
        }),
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    expect(await screen.findByText("1 rule missing")).toBeInTheDocument();
    const first = screen.getByText("Allow inbound tcp 22 from 10.0.0.0/8").closest("li") as HTMLElement;
    const second = screen.getByText("Allow inbound tcp 443").closest("li") as HTMLElement;
    expect(within(first).getByText("Present")).toBeInTheDocument();
    expect(within(second).getByText("Missing")).toBeInTheDocument();
    expect(screen.getByText(/1 rule added by EasyRMM is not in the template/)).toBeInTheDocument();
  });

  const PREVIEWED = {
    status: "drifted", missing: 0, items: [{ index: 0, present: true }, { index: 1, present: true }], extras: ["0123456789ab", "bbbbbbbbbbbb"], checkedAt: CHECKED,
    extraRules: [
      { key: "0123456789ab", raw: "tcp dport 8443 accept", kept: "" },
      { key: "bbbbbbbbbbbb", raw: 'iifname "lo" accept', kept: "It allows loopback traffic." },
    ],
    previewedAt: CHECKED, revertDeadline: null,
  };

  it("previews the extra rules, shows what stays and why, and removes only after the name is typed", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(ADMIN, SERVER, {
        "GET /devices/:id/firewall/linux/status": ok({ ...STATE, template: TEMPLATE, drift: PREVIEWED }),
        "POST /devices/:id/firewall/linux/template/preview": { status: 202, body: job("j8", "Firewall: preview the extra rules", { kind: "linux_firewall" }) },
        "POST /devices/:id/firewall/linux/template/prune": { status: 202, body: job("j9", "Firewall: remove extra rules", { kind: "linux_firewall" }) },
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    // Nothing runs from this button but a read.
    await user.click(await screen.findByRole("button", { name: "Preview extra rules" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/firewall/linux/template/preview")).toHaveLength(1));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText("tcp dport 8443 accept")).toBeInTheDocument();
    expect(within(dialog).getByText("Will be removed")).toBeInTheDocument();
    expect(within(dialog).getByText("Stays: It allows loopback traffic.")).toBeInTheDocument();
    expect(within(dialog).getByText(/puts them back after 90 seconds unless you keep the change/)).toBeInTheDocument();
    const remove = within(dialog).getByRole("button", { name: "Remove 1 rule" });
    expect(remove).toBeDisabled();
    await user.type(within(dialog).getByLabelText(/Type HQ-LNX to confirm|Type .* to confirm/), SERVER.name);
    await user.click(remove);
    await waitFor(() => expect(server.callsTo("POST /devices/:id/firewall/linux/template/prune")).toHaveLength(1));
    // Only the rule that may go is sent, with the typed name.
    expect(server.call("POST /devices/:id/firewall/linux/template/prune").body).toEqual({ confirm: SERVER.name, keys: ["0123456789ab"] });
  });

  it("keeps a removal through the one banner of the computer's open change", async () => {
    const user = userEvent.setup();
    const now = new Date().toISOString();
    const open = {
      id: "c1", deviceId: "d1", module: "linux_firewall_prune", kind: "manual", status: "armed", open: true, windowSeconds: 90, armedAt: now,
      deadline: new Date(Date.now() + 80_000).toISOString(), keepJobId: null, alreadyReverted: false, createdAt: now, keptAt: null, closedAt: null, hostState: null,
    };
    const server = installFakeApi(
      routes(ADMIN, SERVER, {
        "GET /devices/:id/firewall/linux/status": ok({ ...STATE, template: TEMPLATE, drift: { ...PREVIEWED, previewedAt: null, revertDeadline: open.deadline } }),
        "GET /devices/:id/changes": ok({ changes: [open] }),
        "POST /devices/:id/changes/:opId/keep": { status: 202, body: { change: open, job: job("j10", "Firewall: keep the change", { kind: "linux_firewall" }) } },
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    expect(await screen.findByText(/A change to the firewall rules \(extra rules removed\) is waiting to be kept/)).toBeInTheDocument();
    // One place to keep it: the banner, not a second card in the template section.
    expect(screen.getAllByRole("button", { name: "Keep the change" })).toHaveLength(1);
    await user.click(screen.getByRole("button", { name: "Keep the change" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/changes/:opId/keep")).toHaveLength(1));
    expect(server.call("POST /devices/:id/changes/:opId/keep").params.opId).toBe("c1");
  });

  it("offers no removal when the template has no extras", async () => {
    installFakeApi(
      routes(ADMIN, SERVER, {
        "GET /devices/:id/firewall/linux/status": ok({
          ...STATE,
          template: TEMPLATE,
          drift: { status: "in_sync", missing: 0, items: [{ index: 0, present: true }, { index: 1, present: true }], extras: [], checkedAt: CHECKED },
        }),
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    expect(await screen.findByText("In step")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Preview extra rules" })).not.toBeInTheDocument();
  });

  it("says a template is in step", async () => {
    installFakeApi(
      routes(ADMIN, SERVER, {
        "GET /devices/:id/firewall/linux/status": ok({
          ...STATE,
          template: TEMPLATE,
          drift: { status: "in_sync", missing: 0, items: [{ index: 0, present: true }, { index: 1, present: true }], extras: [], checkedAt: CHECKED },
        }),
      }),
    );
    renderApp("/devices/d1?tab=firewall");
    expect(await screen.findByText("In step")).toBeInTheDocument();
  });

  it("warns when a change will not survive a restart", async () => {
    installFakeApi(routes(ADMIN, SERVER, { "GET /devices/:id/firewall/linux/status": ok({ ...STATE, persistent: false }) }));
    renderApp("/devices/d1?tab=firewall");
    expect(await screen.findByText("A change is not kept across a restart")).toBeInTheDocument();
  });
});
