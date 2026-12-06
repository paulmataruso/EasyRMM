import { describe, expect, it } from "vitest";
import { screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { PolicyPreview } from "../../../api/fwPolicy";
import type { Device } from "../../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../../test/fakeApi";
import { renderWithProviders } from "../../../test/render";
import { FirewallPolicyWizard } from "./FirewallPolicyWizard";
import { buildSpec, BLANK_FORM, refusalText } from "./policy";

// The inbound policy wizard: each step, the real SSH and RDP ports, and every refusal in words.

const LIB = [
  { id: "ssh", label: "SSH", description: "Remote shell.", platforms: ["linux", "windows"], rules: [{ protocol: "tcp", port: "22" }], scope: "any", resolve: "ssh_ports" },
  { id: "rdp", label: "Remote Desktop", description: "RDP.", platforms: ["windows"], rules: [{ protocol: "tcp", port: "3389" }], scope: "management", resolve: "rdp_port" },
  { id: "https", label: "HTTPS", description: "Web.", platforms: ["linux", "windows"], rules: [{ protocol: "tcp", port: "443" }], scope: "any" },
  { id: "http", label: "HTTP", description: "Web.", platforms: ["linux", "windows"], rules: [{ protocol: "tcp", port: "80" }], scope: "any" },
];

const linux = { id: "d1", name: "srv-01", platform: "linux" } as unknown as Device;
const windows = { id: "d1", name: "win-01", platform: "windows" } as unknown as Device;

interface Setup {
  ports?: { ssh: string[]; rdp: string[] };
  preview?: PolicyPreview;
  earlier?: PolicyPreview;
  applyError?: { code: string; message: string; status?: number };
  inPlace?: boolean;
  previewError?: { code: string; message: string };
}

function setup(o: Setup = {}) {
  let op = "";
  let sha = "";
  const change = (id: string, preview: PolicyPreview, specSha: string) => ({
    id, deviceId: "d1", module: "firewall_policy", kind: "manual", status: "previewed", open: false, spec: null, specSha, preview, previewedAt: new Date().toISOString(),
    windowSeconds: 600, armedAt: null, deadline: null, keepJobId: null, alreadyReverted: false, createdAt: new Date().toISOString(), keptAt: null, closedAt: null, hostState: null,
  });
  const api = installFakeApi({
    ...baseRoutes(sessionView()),
    "GET /firewall/library": ok({ items: LIB }),
    "GET /devices/d1/firewall/policy/ports": ok(o.ports ?? { ssh: ["2222"], rdp: ["3390"] }),
    "GET /me/address": ok({ address: "203.0.113.7" }),
    "GET /devices/d1/changes": ok({ changes: [] }),
    "GET /devices/d1/firewall/policy": () =>
      ok({
        available: true, current: o.inPlace ? change("kept1", { changes: [] }, "k") : null, open: null,
        recent: [...(op ? [change(op, o.preview ?? { changes: ["Block new inbound TCP and UDP"] }, sha)] : []), ...(o.earlier ? [change("old", o.earlier, "old")] : [])],
      }),
    "POST /devices/d1/firewall/policy/preview": (r) => {
      if (o.previewError) return fail(409, o.previewError.code, o.previewError.message);
      const b = r.body as { opId: string };
      op = b.opId;
      sha = `sha-${api.callsTo("POST /devices/d1/firewall/policy/preview").length}`;
      return { status: 202, body: { opId: op, specSha: sha, spec: b, job: { id: "j1" } } };
    },
    "POST /devices/d1/firewall/policy/undo": { status: 202, body: { id: "j3" } },
    "POST /devices/d1/firewall/policy/apply": () => (o.applyError ? fail(o.applyError.status ?? 409, o.applyError.code, o.applyError.message) : { status: 202, body: { id: "j2" } }),
  } as Parameters<typeof installFakeApi>[0]);
  return api;
}

async function open(device = linux) {
  renderWithProviders(<FirewallPolicyWizard open onClose={() => undefined} device={device} />);
  await screen.findByText("1. Default inbound action");
}
const next = (name = "Next") => userEvent.click(screen.getByRole("button", { name }));
const lastSpec = (api: ReturnType<typeof setup>) => {
  const calls = api.callsTo("POST /devices/d1/firewall/policy/preview");
  return calls[calls.length - 1]!.body as ReturnType<typeof buildSpec>;
};

async function toServices() {
  await waitFor(() => expect(screen.getByRole("button", { name: "Next" })).toBeEnabled());
  await next();
  await screen.findByText("3. Services to allow");
}
async function toExisting(api: ReturnType<typeof setup>) {
  await toServices();
  await next();
  await screen.findByText("4. Networks and computers that are fully allowed");
  await next("Preview");
  await waitFor(() => expect(api.callsTo("POST /devices/d1/firewall/policy/preview").length).toBeGreaterThan(0));
  await screen.findByText("Existing allow rules");
}

describe("step 1, the policy", () => {
  it("says block and return traffic are on, and asks only what can change", async () => {
    setup();
    await open();
    expect(screen.getByText(/Block\. New inbound connections are refused/)).toBeInTheDocument();
    expect(screen.getByText(/Yes, and it cannot be turned off/)).toBeInTheDocument();
    expect(screen.getByLabelText("Ping (ICMP echo)")).toHaveValue("any");
    expect(screen.queryByText("Network profiles")).not.toBeInTheDocument();
  });

  it("asks for the network profiles on Windows, all three ticked", async () => {
    setup();
    await open(windows);
    for (const p of ["Domain", "Private", "Public"]) expect(screen.getByRole("checkbox", { name: p })).toBeChecked();
    await userEvent.click(screen.getByRole("checkbox", { name: "Public" }));
    await userEvent.click(screen.getByRole("checkbox", { name: "Domain" }));
    await userEvent.click(screen.getByRole("checkbox", { name: "Private" }));
    expect(await screen.findByText("Choose at least one network profile.")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Next" })).toBeDisabled();
  });
});

describe("taking a kept policy away", () => {
  it("offers it only while a policy is in place, with the computer's name typed, then shows the banner", async () => {
    const none = setup();
    await open();
    expect(screen.queryByTestId("policy-in-place")).not.toBeInTheDocument();
    expect(none.callsTo("POST /devices/d1/firewall/policy/undo")).toHaveLength(0);
  });

  it("sends the undo once the name is typed", async () => {
    const api = setup({ inPlace: true });
    await open();
    const button = await screen.findByRole("button", { name: "Take the policy away" });
    expect(button).toBeDisabled();
    await userEvent.type(screen.getByLabelText("Type srv-01 to take it away"), "srv-01");
    expect(button).toBeEnabled();
    await userEvent.click(button);
    expect(await screen.findByText("The policy is being taken away")).toBeInTheDocument();
    expect(api.callsTo("POST /devices/d1/firewall/policy/undo")[0]!.body).toEqual({ confirm: "srv-01" });
  });
});

describe("step 2, the services", () => {
  it("shows the computer's real SSH port, ticked, never 22", async () => {
    setup({ ports: { ssh: ["2222", "22"], rdp: [] } });
    await open();
    await toServices();
    expect(screen.getByRole("checkbox", { name: "SSH" })).toBeChecked();
    expect(screen.getByText("on port 2222, 22")).toBeInTheDocument();
  });

  it("shows the real Remote Desktop port on Windows", async () => {
    setup({ ports: { ssh: [], rdp: ["3390"] } });
    await open(windows);
    await toServices();
    expect(screen.getByRole("checkbox", { name: "Remote Desktop" })).toBeChecked();
    expect(screen.getByText("on port 3390")).toBeInTheDocument();
    expect(screen.queryByText(/3389/)).not.toBeInTheDocument();
    expect(screen.getByRole("checkbox", { name: "SSH" })).toBeDisabled();
  });

  it("refuses to go on while the computer has not reported its ports, and shows no guess", async () => {
    setup({ ports: { ssh: [], rdp: [] } });
    await open();
    expect(await screen.findByText(/has not reported its SSH port yet/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Next" })).toBeDisabled();
    expect(screen.queryByText(/22/)).not.toBeInTheDocument();
  });

  it("ticks what the computer listens on, from its last preview", async () => {
    setup({ earlier: { listening: [{ protocol: "tcp", port: "443" }] } });
    await open();
    await toServices();
    expect(screen.getByRole("checkbox", { name: "HTTPS" })).toBeChecked();
    expect(screen.getByRole("checkbox", { name: "HTTP" })).not.toBeChecked();
  });

  it("scopes a service, and asks for addresses when they are typed", async () => {
    setup();
    await open();
    await toServices();
    await userEvent.click(screen.getByRole("checkbox", { name: "HTTP" }));
    await userEvent.selectOptions(screen.getAllByLabelText("From")[1]!, "management");
    expect(await screen.findByText(/http is allowed from the management networks, but none are given/)).toBeInTheDocument();
    await userEvent.selectOptions(screen.getAllByLabelText("From")[1]!, "custom");
    expect(await screen.findByText(/http is allowed from typed addresses/)).toBeInTheDocument();
  });

  it("adds an extra port", async () => {
    setup();
    await open();
    await toServices();
    await userEvent.click(screen.getByRole("button", { name: "Add a port" }));
    expect(await screen.findByText("An extra port is empty.")).toBeInTheDocument();
    await userEvent.type(screen.getByLabelText("Port"), "8443");
    await waitFor(() => expect(screen.queryByText("An extra port is empty.")).not.toBeInTheDocument());
  });
});

describe("step 3, the networks", () => {
  it("offers the person's own address with a note about NAT, and sends what is typed", async () => {
    const api = setup();
    await open();
    await toServices();
    await next();
    await screen.findByText("4. Networks and computers that are fully allowed");
    expect(screen.getByText(/may differ from what this computer sees behind NAT or a VPN/)).toBeInTheDocument();
    await userEvent.click(await screen.findByRole("button", { name: "203.0.113.7" }));
    expect(screen.getByLabelText("Management networks and addresses")).toHaveValue("203.0.113.7");
    await next("Preview");
    await waitFor(() => expect(lastSpec(api)).toBeDefined());
    expect(lastSpec(api)).toMatchObject({ management: ["203.0.113.7"], virtualNetworks: true, services: [{ id: "ssh", from: "any" }] });
  });

  it("sends virtual networks off when unticked", async () => {
    const api = setup();
    await open();
    await toServices();
    await next();
    await userEvent.click(await screen.findByRole("checkbox", { name: /Accept DHCP and DNS from virtual networks/ }));
    await next("Preview");
    await waitFor(() => expect(lastSpec(api).virtualNetworks).toBe(false));
  });
});

describe("step 4, the existing rules", () => {
  const preview: PolicyPreview = {
    existingAllows: [
      { id: "r1", text: "tcp dport 8080 accept", offered: true },
      { id: "r2", text: "firewalld service ssh", offered: false, why: "it covers an open session" },
    ],
    unparsed: [{ id: "u1", text: "weird-rule" }],
    bridges: ["virbr0"],
  };

  it("keeps existing allows, offers a turn off, and shows protected rows without one", async () => {
    const api = setup({ preview });
    await open();
    await toExisting(api);
    expect(screen.getByRole("checkbox", { name: "Turn off tcp dport 8080 accept" })).not.toBeChecked();
    expect(screen.getByText("Stays: it covers an open session")).toBeInTheDocument();
    expect(screen.queryByRole("checkbox", { name: /Turn off firewalld/ })).not.toBeInTheDocument();
    expect(screen.getByText(/nothing is deleted/)).toBeInTheDocument();
    await userEvent.click(screen.getByRole("checkbox", { name: "Turn off tcp dport 8080 accept" }));
    await userEvent.click(screen.getByRole("checkbox", { name: /Acknowledge weird-rule/ }));
    await next("Preview");
    await waitFor(() => expect(api.callsTo("POST /devices/d1/firewall/policy/preview")).toHaveLength(2));
    expect(lastSpec(api)).toMatchObject({ keep: [{ ref: "r1", disable: true }], acknowledged: ["u1"] });
  });

  it("lists the virtual networks and needs an acknowledgement only when they are turned off", async () => {
    const api = setup({ preview });
    await open();
    await toServices();
    await next();
    await userEvent.click(await screen.findByRole("checkbox", { name: /Accept DHCP and DNS from virtual networks/ }));
    await next("Preview");
    await screen.findByText("virbr0");
    expect(screen.getByRole("checkbox", { name: /I know these networks lose DHCP and DNS/ })).not.toBeChecked();
    expect(api.callsTo("POST /devices/d1/firewall/policy/preview")).toHaveLength(1);
  });

  it("names nothing when the computer has no existing allows", async () => {
    const api = setup({ preview: {} });
    await open();
    await toExisting(api);
    expect(screen.getByText("There are no existing allow rules to list.")).toBeInTheDocument();
  });
});

describe("step 5, the review and the apply", () => {
  async function toReview(api: ReturnType<typeof setup>) {
    await toExisting(api);
    await next("Preview");
    await screen.findByText("What will change");
  }

  it("shows the diff with what will be blocked in red, then applies with the typed name", async () => {
    const api = setup({ preview: { changes: ["Block new inbound TCP and UDP", "Allow tcp 2222 from anywhere"], willBlock: ["tcp 8080 (nginx)"] } });
    await open();
    await toReview(api);
    expect(screen.getByText("Allow tcp 2222 from anywhere")).toBeInTheDocument();
    expect(screen.getByTestId("will-block")).toHaveTextContent("tcp 8080 (nginx)");
    const applyBtn = screen.getByRole("button", { name: "Apply the policy" });
    expect(applyBtn).toBeDisabled();
    await userEvent.type(screen.getByLabelText("Type srv-01 to confirm"), "srv-01");
    expect(applyBtn).toBeEnabled();
    api.on("GET /devices/d1/changes", ok({
      changes: [{ id: "c9", deviceId: "d1", module: "firewall_policy", kind: "manual", status: "armed", open: true, windowSeconds: 600, armedAt: new Date().toISOString(), deadline: new Date(Date.now() + 600_000).toISOString(), keepJobId: null, alreadyReverted: false, createdAt: new Date().toISOString(), keptAt: null, closedAt: null, hostState: null }],
    }));
    await userEvent.click(applyBtn);
    expect(await screen.findByTestId("revert-countdown")).toBeInTheDocument();
    const body = api.callsTo("POST /devices/d1/firewall/policy/apply")[0]!.body as Record<string, string>;
    expect(body).toMatchObject({ specSha: "sha-2", confirm: "srv-01" });
    expect(body.opId).toBe(lastSpec(api).opId);
  });

  it("lists what a Linux computer will stop serving (it sends the listening socket, Windows a sentence)", async () => {
    const api = setup({ preview: { changes: ["Block new inbound TCP and UDP"], willBlock: [{ protocol: "tcp", port: "8080", address: "0.0.0.0", process: "nginx" }] } });
    await open();
    await toReview(api);
    expect(screen.getByTestId("will-block")).toHaveTextContent("TCP 8080 (nginx) from other computers");
  });

  it("blocks the apply for an uncovered session, an unread rule left unacknowledged, and a refusal in the preview", async () => {
    const api = setup({
      preview: {
        sessions: [{ protocol: "tcp", port: "2222", from: "198.51.100.9", covered: false }],
        unparsed: [{ id: "u1" }],
        refusals: [{ code: "no_way_in", message: "x" }],
      },
    });
    await open();
    await toReview(api);
    expect(screen.getByText("An open session would be cut")).toBeInTheDocument();
    expect(screen.getByText("Some existing rules could not be read")).toBeInTheDocument();
    expect(screen.getByText("Nothing would let you in")).toBeInTheDocument();
    await userEvent.type(screen.getByLabelText("Type srv-01 to confirm"), "srv-01");
    expect(screen.getByRole("button", { name: "Apply the policy" })).toBeDisabled();
  });

  it("says the computer did not answer when the preview never arrives", async () => {
    const api = setup();
    api.on("GET /devices/d1/firewall/policy", ok({ available: true, current: null, open: null, recent: [] }));
    await open();
    await toServices();
    await next();
    await next("Preview");
    expect(await screen.findByText("Waiting for the computer to answer…")).toBeInTheDocument();
  });
});

describe("every refusal has words", () => {
  const codes: [string, string][] = [
    ["ports_unknown", "The computer has not reported its ports"],
    ["would_cut_session", "An open session would be cut"],
    ["unacknowledged_rules", "Some existing rules could not be read"],
    ["no_way_in", "Nothing would let you in"],
    ["revert_pending", "Another change is waiting"],
    ["revert_unavailable", "The computer cannot put the change back by itself"],
    ["preview_required", "Preview first"],
    ["spec_changed", "Something changed since the preview"],
    ["managed_elsewhere", "Another tool manages this firewall"],
    ["container", "This computer is a container"],
    ["inbound_rules_blocked_by_policy", "Group Policy blocks inbound rules"],
    ["local_rules_ignored", "Group Policy ignores local rules"],
    ["managed_by_policy", "Group Policy sets the inbound default"],
    ["runtime_differs", "The running firewall differs from its saved settings"],
  ];

  it.each(codes)("the server's %s on apply", async (code, title) => {
    const api = setup({ applyError: { code, message: "server text" } });
    await open();
    await toExisting(api);
    await next("Preview");
    await screen.findByText("What will change");
    await userEvent.type(screen.getByLabelText("Type srv-01 to confirm"), "srv-01");
    await userEvent.click(screen.getByRole("button", { name: "Apply the policy" }));
    expect(await screen.findByText(title)).toBeInTheDocument();
    expect(screen.getByTestId(`refusal-${code}`)).toBeInTheDocument();
  });

  it("ports_unknown on preview", async () => {
    setup({ previewError: { code: "ports_unknown", message: "no" } });
    await open();
    await toServices();
    await next();
    await next("Preview");
    expect(await screen.findByText("The computer has not reported its ports")).toBeInTheDocument();
  });

  it("virtual networks left unacknowledged", () => {
    expect(refusalText("unacknowledged_rules", "Virtual networks on this computer would lose DHCP and DNS.").title).toBe("Virtual networks need your acknowledgement");
  });

  it("an unknown code shows the server's own message", () => {
    expect(refusalText("something_new", "Because of a new rule.")).toEqual({ title: "Not applied", text: "Because of a new rule." });
  });
});

describe("the specification", () => {
  it("sends no profiles on Linux and only the ticked services", () => {
    const spec = buildSpec({ ...BLANK_FORM, services: { ssh: { on: true, from: "any", addresses: "" }, http: { on: false, from: "any", addresses: "" } } }, "op", "linux");
    expect(spec.profiles).toEqual([]);
    expect(spec.services.map((s) => s.id)).toEqual(["ssh"]);
  });
});
