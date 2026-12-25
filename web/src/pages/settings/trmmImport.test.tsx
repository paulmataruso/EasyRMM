import { afterEach, describe, expect, it, vi } from "vitest";
import { act, screen, waitFor, within } from "@testing-library/react";
import userEvent, { type UserEvent } from "@testing-library/user-event";
import { baseRoutes, fail, installFakeApi, ok, sessionView, type FakeApi, type FakeHandler, type FakeReply } from "../../test/fakeApi";
import { renderApp } from "../../test/render";
import { settingsParts } from "../../nav/SectionNav";

// Settings > Import from TacticalRMM (ADR-0123).

const KEY = "TRMMKEY-preview-0001";
const MOVE_KEY = "TRMMKEY-runscript-0002";
const FP = "AB:CD:EF:01";
const SENTENCE = "Install EasyRMM's agent on 1 computer in Main office through TacticalRMM. Their TRMM agent stays.";

const record = (over: object = {}) => ({
  id: "i1",
  address: "https://api.trmm.test",
  certificateSha256: "",
  version: "1.6.1",
  createdBy: "alex@example.com",
  createdAt: "2026-12-20T10:00:00Z",
  seen: { clients: 1, sites: 1, computers: 2 },
  sites: [{ id: 7, name: "Main office", clientId: 3, clientName: "Contoso" }],
  sitesChosenAt: "2026-12-20T10:01:00Z",
  previewedAt: null,
  importedAt: "2026-12-20T10:02:00Z",
  importCounts: {},
  activeRunId: null,
  ...over,
});

const computer = (id: string, hostname: string, over: object = {}) => ({
  id,
  hostname,
  serial: `SN-${id}`,
  operatingSystem: "Windows 11 Pro",
  trmmStatus: "online",
  lastSeen: null,
  sort: "can_move",
  reason: "",
  state: "waiting",
  deviceId: null,
  deviceName: "",
  matchedBy: "",
  candidate: null,
  patchedByTrmm: null,
  patchPolicyReadAt: null,
  gone: false,
  lastMove: null,
  ...over,
});

const progress = (over: { import?: object; computers?: object[]; runs?: object[] } = {}) => ({
  import: record(over.import),
  sites: [
    {
      siteId: "s1",
      name: "Main office",
      organizationName: "Contoso",
      counts: { moved: 0, waiting: 1, unreachable: 0, cannotMove: 0, patchedByTrmm: 0, toConfirm: 0, gone: 0 },
      computers: over.computers ?? [computer("c1", "WS-01")],
      waitingHostnames: "WS-01",
    },
  ],
  runs: over.runs ?? [],
});

const run = (over: object = {}) => ({
  id: "r1",
  state: "ended",
  endReason: "finished",
  keyHeld: false,
  keyUntil: null,
  needsKey: false,
  counts: { installed: 1 },
  moves: [{ id: "m1", expectedComputerId: "c1", hostname: "WS-01", outcome: "installed", reason: "", output: "Enrolled as device d1", exitCode: 0 }],
  ...over,
});

const visible = {
  clients: [{ id: 3, name: "Contoso", computers: 2, sites: [{ id: 7, name: "Main office", computers: 2, chosen: false }] }],
  clientCount: 1,
  siteCount: 1,
  computerCount: 2,
  notice: "This key can see 1 client and 1 site. If that is more than you allowed, stop and fix the role in TRMM.",
};

const plan = (applied: boolean) => ({
  importId: "i1",
  applied,
  picked: [] as object[],
  pickedGone: [] as object[],
  counts: { organizationsCreated: 1, sitesCreated: 1, computers: 2, computersNew: 2 },
  organizations: [
    {
      trmmClientId: 3,
      trmmName: "Contoso",
      action: "create",
      name: "Contoso",
      used: true,
      sites: [
        {
          trmmSiteId: 7,
          trmmName: "Main office",
          action: "create",
          name: "Main office",
          organizationName: "Contoso",
          organizationNew: true,
          timezone: "Europe/London",
          timezoneFrom: "computers",
          gone: [],
          computers: [
            { trmmAgentId: "a1", hostname: "WS-01", serial: "S1", operatingSystem: "Windows 11 Pro", lastSeen: null, sort: "can_move", reason: "", change: "new" },
            { trmmAgentId: "a2", hostname: "MAC-01", serial: "S2", operatingSystem: "macOS 15", lastSeen: null, sort: "stays", reason: "macos", change: "new" },
          ],
        },
      ],
    },
  ],
});

function install(extra: Record<string, FakeHandler | FakeReply> = {}): FakeApi {
  return installFakeApi({
    ...baseRoutes(sessionView()),
    "GET /organizations": ok({ items: [] }),
    "GET /sites": ok({ items: [] }),
    "GET /trmm-imports": ok({ items: [] }),
    "GET /trmm-imports/i1": ok(progress()),
    "GET /agent-downloads": ok({ serverUrl: "https://rmm.test", items: [], addresses: [{ url: "https://rmm.test" }], current: "https://rmm.test", certificateAuthority: null }),
    "GET /auth/step-up": ok({ methods: ["totp"] }),
    "POST /auth/step-up/totp": ok({}),
    "POST /trmm-imports/i1/moves/confirmation": ok({ sentence: SENTENCE, computers: 1, sites: [] }),
    ...extra,
  });
}

/** The key is in the header of the calls that reach TRMM and nowhere else. */
function expectKeyOnlyInHeader(server: FakeApi, key: string, ...routes: string[]) {
  for (const r of routes) expect(server.call(r).headers["x-trmm-key"]).toBe(key);
  for (const c of server.calls) {
    expect(`${c.path}?${c.query.toString()}`).not.toContain(key);
    expect(JSON.stringify(c.body ?? null)).not.toContain(key);
    if (!routes.some((r) => c === server.callsTo(r).find((x) => x === c))) expect(c.headers["x-trmm-key"]).toBeUndefined();
  }
  const stored = [window.localStorage, window.sessionStorage].flatMap((s) => Object.entries(s).flat());
  expect(stored.join(" ")).not.toContain(key);
  expect(document.cookie).not.toContain(key);
  expect(screen.getByTestId("location").textContent).not.toContain(key);
}

async function stepUp(user: UserEvent) {
  await user.type(await screen.findByLabelText(/Code from your authenticator app/), "123456");
  await user.click(screen.getByRole("button", { name: "Confirm" }));
}

async function fillConnect(user: UserEvent, address = "https://api.trmm.test") {
  await user.type(await screen.findByLabelText(/Address of TacticalRMM's API/), address);
  await user.type(screen.getByLabelText(/TacticalRMM API key/), KEY);
  await user.click(screen.getByRole("button", { name: "Connect" }));
}

afterEach(() => vi.useRealTimers());

describe("Import from TacticalRMM", () => {
  it("is for super administrators only", () => {
    const ids = (superAdmin: boolean) => settingsParts(() => true, superAdmin).map((p) => p.id);
    expect(ids(true)).toContain("trmm-import");
    expect(ids(false)).not.toContain("trmm-import");
  });

  it("does not open for someone who is not a super administrator, even by its address", async () => {
    const server = installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["settings.manage"] })),
      "GET /organizations": ok({ items: [] }),
      "GET /remote-access/status": fail(404, "not_found", "Not found."),
    });
    renderApp("/settings?tab=trmm-import");
    await screen.findByRole("heading", { level: 1, name: "Remote access" });
    expect(screen.queryByText("Import from TacticalRMM")).not.toBeInTheDocument();
    expect(server.calls.filter((c) => c.path.startsWith("/trmm-imports"))).toEqual([]);
  });

  it("refuses a plain http address before asking the server", async () => {
    const user = userEvent.setup();
    const server = install();
    renderApp("/settings?tab=trmm-import&import=new");
    await fillConnect(user, "http://api.trmm.test");
    expect(await screen.findByText("The address must start with https://.")).toBeInTheDocument();
    expect(server.callsTo("POST /trmm-imports/connect")).toEqual([]);
  });

  it("connects after a step-up, trusting a certificate on the way, with the key in the header only", async () => {
    const user = userEvent.setup();
    let stepped = false;
    const server = install({
      "POST /trmm-imports/connect": (r) => {
        if (!stepped) {
          stepped = true;
          return fail(403, "step_up_required", "Confirm with your second factor.");
        }
        if (!(r.body as { certificateSha256?: string }).certificateSha256)
          return fail(409, "trmm_certificate_untrusted", "This server does not trust the certificate.", { certificateSha256: FP });
        return { status: 201, body: { import: record({ sites: [], importedAt: null }), visible } };
      },
      "GET /trmm-imports/i1": ok(progress({ import: { sites: [], importedAt: null } })),
      "PUT /trmm-imports/i1/sites": ok(record({ importedAt: null })),
    });
    renderApp("/settings?tab=trmm-import&import=new");
    await fillConnect(user);
    await stepUp(user);
    expect(await screen.findByText(FP)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Trust this certificate" }));
    expect(await screen.findByText(visible.notice)).toBeInTheDocument();
    const calls = server.callsTo("POST /trmm-imports/connect");
    expect(calls).toHaveLength(3);
    expect(calls.map((c) => c.headers["x-trmm-key"])).toEqual([KEY, KEY, KEY]);
    expect(calls[2]?.body).toEqual({ address: "https://api.trmm.test", certificateSha256: FP });

    await user.click(screen.getByRole("checkbox", { name: /Main office/ }));
    server.on("POST /trmm-imports/i1/preview", ok(plan(false)));
    server.on("GET /trmm-imports/i1", ok(progress({ import: { importedAt: null } })));
    await user.click(screen.getByRole("button", { name: "Save and preview" }));
    expect(await screen.findByText("Nothing has been written yet")).toBeInTheDocument();
    expect(server.call("PUT /trmm-imports/i1/sites").body).toEqual({ siteIds: [7] });
    expectKeyOnlyInHeader(server, KEY, "POST /trmm-imports/connect", "PUT /trmm-imports/i1/sites", "POST /trmm-imports/i1/preview");
  });

  it("asks for the key to resume, previews with reasons, and imports with the time zones shown", async () => {
    const user = userEvent.setup();
    const server = install({
      "GET /trmm-imports": ok({ items: [record({ importedAt: null })] }),
      "GET /trmm-imports/i1": ok(progress({ import: { importedAt: null } })),
      "POST /trmm-imports/i1/preview": ok(plan(false)),
      "POST /trmm-imports/i1/import": ok(plan(true)),
    });
    renderApp("/settings?tab=trmm-import");
    await user.click(await screen.findByRole("button", { name: "Open the import from https://api.trmm.test" }));
    await user.type(await screen.findByLabelText(/TacticalRMM API key/), KEY);
    expect(server.callsTo("POST /trmm-imports/i1/preview")).toEqual([]);
    await user.click(screen.getByRole("button", { name: "Continue" }));
    expect(await screen.findByText("Nothing has been written yet")).toBeInTheDocument();
    expect(screen.getByText("Stays on TRMM")).toBeInTheDocument();
    expect(screen.getByText("macOS")).toBeInTheDocument();
    expect(screen.getByLabelText(/Time zone for Main office/)).toHaveValue("Europe/London");
    await user.click(screen.getByRole("button", { name: "Import" }));
    expect(await screen.findByText("Imported to the list. Nothing is installed yet")).toBeInTheDocument();
    expect(screen.getByText(/listed in EasyRMM as waiting/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Choose computers to move" })).toBeInTheDocument();
    expect(server.call("POST /trmm-imports/i1/import").body).toEqual({ timezones: { 7: "Europe/London" } });
    expectKeyOnlyInHeader(server, KEY, "POST /trmm-imports/i1/preview", "POST /trmm-imports/i1/import");
  });

  type Body = { organizations?: Record<string, string>; sites?: Record<string, string>; newSiteOrganizations?: Record<string, string> };

  // What the server answers for a preview with these choices.
  const planned = (body: Body) => {
    const p = plan(false);
    const org = p.organizations[0]!;
    const site = org.sites[0]!;
    const joined = Boolean(body.organizations?.["3"]);
    const siteId = body.sites?.["7"];
    const newIn = body.newSiteOrganizations?.["7"];
    return {
      ...p,
      organizations: [
        {
          ...org,
          chosen: joined,
          action: joined ? "join" : "create",
          name: joined ? "Contoso LLC" : "Contoso",
          used: !siteId && !newIn,
          sites: [
            {
              ...site,
              chosen: Boolean(siteId),
              action: siteId ? "join" : "create",
              name: siteId ? "Annex" : "Main office",
              organizationName: siteId || newIn ? "Fabrikam" : joined ? "Contoso LLC" : "Contoso",
              organizationNew: !siteId && !newIn && !joined,
            },
          ],
        },
      ],
    };
  };
  const existing = {
    "GET /organizations": ok({ items: [{ id: "o1", name: "Contoso LLC" }, { id: "o2", name: "Fabrikam" }] }),
    "GET /sites": ok({ items: [{ id: "s1", organizationId: "o1", name: "HQ" }, { id: "s2", organizationId: "o2", name: "Annex" }] }),
    "GET /trmm-imports/i1": ok(progress({ import: { importedAt: null } })),
  };

  async function openPreview(user: UserEvent) {
    renderApp("/settings?tab=trmm-import&import=i1&step=preview");
    await user.type(await screen.findByLabelText(/TacticalRMM API key/), KEY);
    await user.click(screen.getByRole("button", { name: "Continue" }));
    await screen.findByText("Nothing has been written yet");
  }

  /** Opens the search of an organization select and picks one. */
  async function pickOrganization(user: UserEvent, label: string, name: string) {
    const select = screen.getByLabelText(label);
    await waitFor(() => expect(select).toBeEnabled());
    await user.selectOptions(select, "Another organization…");
    await user.click(screen.getByRole("button", { name }));
  }

  const DEFAULT = "Default organization for TRMM client Contoso";
  const DESTINATION = "Destination for TRMM site Main office";
  const NEW_IN = "Organization for the new site Main office";

  it("sends the default organization, and a site's existing site in another organization, to preview and import", async () => {
    const user = userEvent.setup();
    const server = install({
      ...existing,
      "POST /trmm-imports/i1/preview": (r) => ok(planned(r.body as Body)),
      "POST /trmm-imports/i1/import": ok(plan(true)),
    });
    const previews = () => server.callsTo("POST /trmm-imports/i1/preview");
    await openPreview(user);
    expect(screen.getByText(/in the site you choose are linked, not installed again/)).toBeInTheDocument();
    expect(within(screen.getByLabelText(DEFAULT)).getByRole("option", { name: "Create «Contoso»" })).toBeInTheDocument();

    await user.selectOptions(screen.getByLabelText(DEFAULT), "Another organization…");
    await user.type(screen.getByLabelText("Search organizations"), "llc");
    expect(screen.queryByRole("button", { name: "Fabrikam" })).not.toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Contoso LLC" }));
    await waitFor(() => expect(previews()).toHaveLength(2));
    expect(previews()[1]?.body).toEqual({ timezones: {}, organizations: { 3: "o1" } });

    await waitFor(() => expect(screen.getByLabelText(DESTINATION)).toBeEnabled());
    await user.selectOptions(screen.getByLabelText(DESTINATION), "Existing site…");
    await pickOrganization(user, "Organization of the existing site for Main office", "Fabrikam");
    // Choosing the organization alone asks nothing of the server.
    expect(previews()).toHaveLength(2);
    const site = screen.getByLabelText("Existing site for Main office");
    expect(within(site).queryByRole("option", { name: "HQ" })).not.toBeInTheDocument();
    await user.selectOptions(site, "Annex");
    await waitFor(() => expect(previews()).toHaveLength(3));
    const chosen = { timezones: {}, organizations: { 3: "o1" }, sites: { 7: "s2" } };
    expect(previews()[2]?.body).toEqual(chosen);
    expect(await screen.findByText("TRMM client Contoso")).toBeInTheDocument();

    await waitFor(() => expect(screen.getByRole("button", { name: "Import" })).toBeEnabled());
    await user.click(screen.getByRole("button", { name: "Import" }));
    await screen.findByText("Imported to the list. Nothing is installed yet");
    expect(server.call("POST /trmm-imports/i1/import").body).toEqual(chosen);
    expectKeyOnlyInHeader(server, KEY, "POST /trmm-imports/i1/preview", "POST /trmm-imports/i1/import");
  });

  it("sends the organization of a new site, and drops it for an existing one", async () => {
    const user = userEvent.setup();
    const server = install({ ...existing, "POST /trmm-imports/i1/preview": (r) => ok(planned(r.body as Body)) });
    const previews = () => server.callsTo("POST /trmm-imports/i1/preview");
    await openPreview(user);
    await pickOrganization(user, NEW_IN, "Fabrikam");
    await waitFor(() => expect(previews()).toHaveLength(2));
    expect(previews()[1]?.body).toEqual({ timezones: {}, newSiteOrganizations: { 7: "o2" } });

    // With another default organization, one named after the client can still be made.
    await pickOrganization(user, DEFAULT, "Fabrikam");
    await waitFor(() => expect(screen.getByLabelText(NEW_IN)).toBeEnabled());
    await user.selectOptions(screen.getByLabelText(NEW_IN), "New organization «Contoso»");
    await waitFor(() => expect(previews()).toHaveLength(4));
    expect(previews()[3]?.body).toEqual({ timezones: {}, organizations: { 3: "o2" }, newSiteOrganizations: { 7: "new" } });

    await waitFor(() => expect(screen.getByLabelText(DESTINATION)).toBeEnabled());
    await user.selectOptions(screen.getByLabelText(DESTINATION), "Existing site…");
    await pickOrganization(user, "Organization of the existing site for Main office", "Contoso LLC");
    await user.selectOptions(screen.getByLabelText("Existing site for Main office"), "HQ");
    await waitFor(() => expect(previews()).toHaveLength(5));
    expect(previews()[4]?.body).toEqual({ timezones: {}, organizations: { 3: "o2" }, sites: { 7: "s1" } });

    // Back to a new site.
    await waitFor(() => expect(screen.getByLabelText(DESTINATION)).toBeEnabled());
    await user.selectOptions(screen.getByLabelText(DESTINATION), "Create new site «Main office»");
    await waitFor(() => expect(previews()).toHaveLength(6));
    expect(previews()[5]?.body).toEqual({ timezones: {}, organizations: { 3: "o2" } });
  });

  it("gives a linked organization and site no choice", async () => {
    const user = userEvent.setup();
    const p = plan(false);
    p.organizations[0]!.action = "linked";
    p.organizations[0]!.sites[0]!.action = "linked";
    install({ ...existing, "POST /trmm-imports/i1/preview": ok(p) });
    await openPreview(user);
    expect(screen.getAllByText("Linked")).toHaveLength(2);
    expect(screen.queryByLabelText(/Default organization for TRMM client/)).not.toBeInTheDocument();
    expect(screen.queryByLabelText(/Destination for TRMM site/)).not.toBeInTheDocument();
  });

  it("shows the server's refusal of a choice on its field and holds Import", async () => {
    const user = userEvent.setup();
    const why = "The site chosen for TacticalRMM site \"Main office\" is not in EasyRMM. Choose another.";
    install({
      ...existing,
      "POST /trmm-imports/i1/preview": (r) => ((r.body as Body).sites ? fail(422, "validation_failed", "Check the fields.", { sites: why }) : ok(planned({}))),
    });
    await openPreview(user);
    await user.selectOptions(screen.getByLabelText(DESTINATION), "Existing site…");
    await pickOrganization(user, "Organization of the existing site for Main office", "Contoso LLC");
    const site = screen.getByLabelText("Existing site for Main office");
    await user.selectOptions(site, "HQ");
    expect(await screen.findByText(why)).toBeInTheDocument();
    expect(screen.getAllByText(why)).toHaveLength(1);
    expect(site).toHaveAttribute("aria-invalid", "true");
    expect(screen.getByRole("button", { name: "Import" })).toBeDisabled();
  });

  const siteComputer = (agentId: string, hostname: string, status = "online") => ({
    agentId,
    hostname,
    operatingSystem: "Windows 11 Pro",
    platform: "windows",
    status,
    lastSeen: null,
    monitoringType: "workstation",
  });
  const two = {
    ...visible,
    clients: [{ id: 3, name: "Contoso", computers: 4, sites: [{ id: 7, name: "Main office", computers: 2, chosen: false }, { id: 8, name: "Warehouse", computers: 2, chosen: false }] }],
    siteCount: 2,
  };

  it("picks single computers under a site, and sends whole sites and computers apart", async () => {
    const user = userEvent.setup();
    const server = install({
      "GET /trmm-imports/i1": ok(progress({ import: { sites: [], importedAt: null } })),
      "GET /trmm-imports/i1/visible": ok(two),
      "GET /trmm-imports/i1/sites/7/computers": ok({ computers: [siteComputer("a1", "WS-01"), siteComputer("a2", "WS-02", "offline")] }),
      "PUT /trmm-imports/i1/sites": ok(record({ importedAt: null })),
      "POST /trmm-imports/i1/preview": ok(plan(false)),
    });
    renderApp("/settings?tab=trmm-import&import=i1&step=choose");
    await user.type(await screen.findByLabelText(/TacticalRMM API key/), KEY);
    await user.click(screen.getByRole("button", { name: "Continue" }));
    const open = await screen.findByRole("button", { name: "Show computers in Main office" });
    expect(open).toHaveAttribute("aria-expanded", "false");
    expect(server.callsTo("GET /trmm-imports/i1/sites/7/computers")).toEqual([]);
    await user.click(open);
    expect(open).toHaveAttribute("aria-expanded", "true");
    const first = await screen.findByRole("checkbox", { name: /WS-01/ });
    expect(screen.getByRole("checkbox", { name: /WS-02.*Offline/ })).toBeInTheDocument();

    const site = screen.getByRole("checkbox", { name: /Main office/ }) as HTMLInputElement;
    await user.click(site);
    expect(first).toBeChecked();
    expect(first).toBeDisabled();
    expect(screen.getByText(/Untick the site to pick single computers/)).toBeInTheDocument();
    await user.click(site);
    expect(first).toBeEnabled();
    expect(first).not.toBeChecked();

    await user.click(first);
    expect(site.indeterminate).toBe(true);
    expect((screen.getByRole("checkbox", { name: /Contoso/ }) as HTMLInputElement).indeterminate).toBe(true);
    expect(screen.getByText("1 computer ticked. EasyRMM uses only these.")).toBeInTheDocument();
    await user.click(screen.getByRole("checkbox", { name: /Warehouse/ }));
    expect(screen.getByText("1 whole site and 1 computer ticked. EasyRMM uses only these.")).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Save and preview" }));
    await screen.findByText("Nothing has been written yet");
    expect(server.call("PUT /trmm-imports/i1/sites").body).toEqual({ siteIds: [8], computers: { 7: ["a1"] } });
    expectKeyOnlyInHeader(
      server,
      KEY,
      "GET /trmm-imports/i1/visible",
      "GET /trmm-imports/i1/sites/7/computers",
      "PUT /trmm-imports/i1/sites",
      "POST /trmm-imports/i1/preview",
    );
  });

  const pickedRow = (trmmAgentId: string, hostname: string, over: object = {}) => ({
    trmmAgentId,
    hostname,
    serial: `SN-${trmmAgentId}`,
    operatingSystem: "Windows 11 Pro",
    lastSeen: null,
    sort: "can_move",
    reason: "",
    change: "new",
    trmmClientName: "Contoso",
    trmmSiteId: 7,
    trmmSiteName: "Main office",
    siteId: null,
    siteName: "",
    organizationName: "",
    fixed: false,
    ...over,
  });
  const pickedPlan = (computers: Record<string, string> = {}, applied = false) => ({
    ...plan(applied),
    organizations: [],
    picked: [
      pickedRow("a1", "WS-01", computers.a1 ? { siteId: computers.a1, siteName: "Annex", organizationName: "Fabrikam" } : {}),
      pickedRow("a2", "SRV-01", { fixed: true, siteId: "s1", siteName: "HQ", organizationName: "Contoso LLC" }),
    ],
    pickedGone: [{ expectedComputerId: "c9", hostname: "OLD-01" }],
  });

  it("chooses a site for each picked computer and holds Import until all have one", async () => {
    const user = userEvent.setup();
    const server = install({
      ...existing,
      "POST /trmm-imports/i1/preview": (r) => ok(pickedPlan((r.body as { computers?: Record<string, string> }).computers)),
      "POST /trmm-imports/i1/import": ok(pickedPlan({ a1: "s2" }, true)),
    });
    await openPreview(user);
    expect(screen.getByRole("heading", { name: "Computers you picked" })).toBeInTheDocument();
    expect(screen.getByText("Moved already; stays there.")).toBeInTheDocument();
    expect(screen.queryByLabelText("Destination for SRV-01")).not.toBeInTheDocument();
    expect(screen.getByText(/Gone from TRMM, nothing is deleted: OLD-01/)).toBeInTheDocument();
    const importButton = screen.getByRole("button", { name: "Import" });
    expect(importButton).toBeDisabled();
    expect(screen.getByText("Choose where each computer goes.")).toBeInTheDocument();

    const select = screen.getByLabelText("Destination for WS-01");
    await waitFor(() => expect(within(select).getByRole("option", { name: "Annex" })).toBeInTheDocument());
    expect(within(select).getByRole("group", { name: "Fabrikam" })).toBeInTheDocument();
    await user.selectOptions(select, "Annex");
    await waitFor(() => expect(server.callsTo("POST /trmm-imports/i1/preview")).toHaveLength(2));
    expect(server.callsTo("POST /trmm-imports/i1/preview")[1]?.body).toEqual({ timezones: {}, computers: { a1: "s2" } });
    await waitFor(() => expect(importButton).toBeEnabled());
    await user.click(importButton);
    await screen.findByText("Imported to the list. Nothing is installed yet");
    expect(server.call("POST /trmm-imports/i1/import").body).toEqual({ timezones: {}, computers: { a1: "s2" } });
    expect(screen.getByText("Fabrikam / Annex")).toBeInTheDocument();
    expect(screen.queryByLabelText("Destination for WS-01")).not.toBeInTheDocument();
  });

  it("shows a refused destination by the picked computers", async () => {
    const user = userEvent.setup();
    const why = 'The site chosen for "WS-01" is not in EasyRMM. Choose another.';
    install({
      ...existing,
      "POST /trmm-imports/i1/preview": (r) =>
        (r.body as { computers?: object }).computers ? fail(422, "validation_failed", "Check the fields.", { computers: why }) : ok(pickedPlan()),
    });
    await openPreview(user);
    const select = screen.getByLabelText("Destination for WS-01");
    await waitFor(() => expect(within(select).getByRole("option", { name: "HQ" })).toBeInTheDocument());
    await user.selectOptions(select, "HQ");
    expect(await screen.findByText(why)).toBeInTheDocument();
    expect(screen.getAllByText(why)).toHaveLength(1);
    expect(screen.getByRole("button", { name: "Import" })).toBeDisabled();
  });

  it("drops the key when the wizard closes", async () => {
    const user = userEvent.setup();
    const server = install({ "GET /trmm-imports": ok({ items: [record({ importedAt: null })] }), "POST /trmm-imports/i1/preview": ok(plan(false)) });
    server.on("GET /trmm-imports/i1", ok(progress({ import: { importedAt: null } })));
    renderApp("/settings?tab=trmm-import&import=i1&step=preview");
    await user.type(await screen.findByLabelText(/TacticalRMM API key/), KEY);
    await user.click(screen.getByRole("button", { name: "Continue" }));
    await screen.findByText("Nothing has been written yet");
    await user.click(screen.getByRole("button", { name: "Close" }));
    await user.click(await screen.findByRole("button", { name: "Open the import from https://api.trmm.test" }));
    expect(await screen.findByLabelText(/TacticalRMM API key/)).toHaveValue("");
    expect(server.callsTo("POST /trmm-imports/i1/preview")).toHaveLength(1);
  });

  it("asks again when TacticalRMM refuses the key", async () => {
    const user = userEvent.setup();
    install({
      "GET /trmm-imports/i1": ok(progress({ import: { importedAt: null } })),
      "POST /trmm-imports/i1/preview": fail(422, "trmm_key_refused", "Refused.", { key: "TacticalRMM refused this key for GET /clients/." }),
    });
    renderApp("/settings?tab=trmm-import&import=i1&step=preview");
    await user.type(await screen.findByLabelText(/TacticalRMM API key/), KEY);
    await user.click(screen.getByRole("button", { name: "Continue" }));
    // The refusal shows on the preview, then again on the key prompt that takes its place: wait for the prompt, empty.
    await waitFor(() => {
      expect(screen.getByLabelText(/TacticalRMM API key/)).toHaveValue("");
      expect(screen.getByText("TacticalRMM refused this key for GET /clients/.")).toBeInTheDocument();
      expect(screen.getByRole("button", { name: "Continue" })).toBeDisabled();
    });
  });

  it("tries an unreachable TacticalRMM again with the key it holds", async () => {
    const user = userEvent.setup();
    let reads = 0;
    const server = install({
      "GET /trmm-imports/i1": ok(progress({ import: { sites: [], importedAt: null } })),
      "GET /trmm-imports/i1/visible": () => (++reads === 1 ? fail(503, "trmm_unreachable", "EasyRMM could not reach TacticalRMM.") : ok(visible)),
    });
    renderApp("/settings?tab=trmm-import&import=i1&step=choose");
    await user.type(await screen.findByLabelText(/TacticalRMM API key/), KEY);
    await user.click(screen.getByRole("button", { name: "Continue" }));
    await user.click(await screen.findByRole("button", { name: "Try again" }));
    expect(await screen.findByText(visible.notice)).toBeInTheDocument();
    expectKeyOnlyInHeader(server, KEY, "GET /trmm-imports/i1/visible");
  });

  it("enables Move only for the exact sentence, and sends it after a step-up with the key in the header only", async () => {
    const user = userEvent.setup();
    let stepped = false;
    const server = install({
      "POST /trmm-imports/i1/moves": () => {
        if (stepped) return { status: 202, body: run() };
        stepped = true;
        return fail(403, "step_up_required", "Confirm with your second factor.");
      },
      "GET /trmm-imports/i1/moves/r1": ok(run()),
    });
    renderApp("/settings?tab=trmm-import&import=i1&step=move");
    await user.click(await screen.findByRole("checkbox", { name: "WS-01" }));
    await user.click(screen.getByRole("button", { name: "Continue" }));
    const typed = await screen.findByLabelText("Type the sentence above exactly");
    await user.type(screen.getByLabelText(/API key with Run Script/), MOVE_KEY);
    const move = screen.getByRole("button", { name: "Move 1 computer" });
    expect(move).toBeDisabled();
    await user.type(typed, SENTENCE.slice(0, -1));
    expect(move).toBeDisabled();
    await user.type(typed, ".");
    expect(move).toBeEnabled();
    await user.click(move);
    await stepUp(user);
    expect(await screen.findByText("The run finished.")).toBeInTheDocument();
    const calls = server.callsTo("POST /trmm-imports/i1/moves");
    expect(calls.map((c) => c.headers["x-trmm-key"])).toEqual([MOVE_KEY, MOVE_KEY]);
    expect(calls[1]?.body).toEqual({ computerIds: ["c1"], confirm: SENTENCE });
    expectKeyOnlyInHeader(server, MOVE_KEY, "POST /trmm-imports/i1/moves");
  });

  it("reads a running run again, and stops once it has ended", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    let reads = 0;
    const server = install({
      "GET /trmm-imports/i1": ok(progress({ runs: [{ id: "r1", startedAt: "2026-12-20T10:00:00Z", state: "running", counts: {} }] })),
      "GET /trmm-imports/i1/moves/r1": () => ok(++reads < 3 ? run({ state: "running", endReason: "", counts: { calling: 1 } }) : run()),
    });
    renderApp("/settings?tab=trmm-import&import=i1&step=progress");
    await screen.findByRole("button", { name: "Stop" });
    await act(() => vi.advanceTimersByTimeAsync(7000));
    expect(await screen.findByText("The run finished.")).toBeInTheDocument();
    expect(screen.getByText("Enrolled as device d1")).toBeInTheDocument();
    const after = server.callsTo("GET /trmm-imports/i1/moves/r1").length;
    await act(() => vi.advanceTimersByTimeAsync(20_000));
    expect(server.callsTo("GET /trmm-imports/i1/moves/r1")).toHaveLength(after);
  });

  it("stops reading a run when the page is left", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const user = userEvent.setup({ advanceTimers: (ms) => vi.advanceTimersByTime(ms) });
    const server = install({ "GET /trmm-imports/i1/moves/r1": ok(run({ state: "running", counts: { calling: 1 } })) });
    server.on("GET /trmm-imports/i1", ok(progress({ import: { activeRunId: "r1" } })));
    renderApp("/settings?tab=trmm-import&import=i1&step=progress");
    await screen.findByRole("button", { name: "Stop" });
    server.on("POST /trmm-imports/i1/moves/r1/stop", ok(run({ state: "running", counts: { calling: 1 } })));
    await user.click(screen.getByRole("button", { name: "Stop" }));
    expect(server.callsTo("POST /trmm-imports/i1/moves/r1/stop")).toHaveLength(1);
    await user.click(screen.getByRole("button", { name: "Close" }));
    await screen.findByRole("button", { name: "New import" });
    const reads = server.callsTo("GET /trmm-imports/i1/moves/r1").length;
    await act(() => vi.advanceTimersByTimeAsync(20_000));
    expect(server.callsTo("GET /trmm-imports/i1/moves/r1")).toHaveLength(reads);
  });

  it("asks for the key again when a run lost it", async () => {
    const user = userEvent.setup();
    install({
      "GET /trmm-imports/i1": ok(progress({ runs: [{ id: "r1", startedAt: "2026-12-20T10:00:00Z", state: "ended", counts: { not_started: 1 } }] })),
      "GET /trmm-imports/i1/moves/r1": ok(
        run({
          endReason: "key_expired",
          needsKey: true,
          counts: { not_started: 1 },
          moves: [{ id: "m1", expectedComputerId: "c1", hostname: "WS-01", outcome: "not_started", reason: "key_expired", output: "", exitCode: null }],
        }),
      ),
    });
    renderApp("/settings?tab=trmm-import&import=i1&step=progress");
    expect(await screen.findByText("The API key is needed again")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Enter the key and move them" }));
    expect(await screen.findByRole("checkbox", { name: "WS-01" })).toBeChecked();
    await user.click(screen.getByRole("button", { name: "Continue" }));
    expect(await screen.findByLabelText(/API key with Run Script/)).toHaveValue("");
  });

  it("links a candidate, warns about TRMM patching and reads the policies again", async () => {
    const user = userEvent.setup();
    const data = progress({
      computers: [
        computer("c1", "WS-01", { candidate: { deviceId: "d1", name: "WS-01", reason: "same_hostname" } }),
        computer("c2", "SRV-01", { state: "moved", deviceId: "d2", deviceName: "SRV-01", patchedByTrmm: true }),
      ],
    });
    data.sites[0]!.counts.moved = 1;
    const server = install({
      "GET /trmm-imports/i1": ok(data),
      "GET /devices": ok({ items: [] }),
      "POST /trmm-imports/i1/computers/c1/link": ok(computer("c1", "WS-01", { state: "moved" })),
      "POST /trmm-imports/i1/patch-policies": ok(data),
    });
    renderApp("/settings?tab=trmm-import&import=i1&step=progress");
    expect(await screen.findByText("1 moved computer still patched by TacticalRMM")).toBeInTheDocument();
    await user.click(within(screen.getByRole("row", { name: /WS-01/ })).getByRole("button", { name: "Link" }));
    await waitFor(() => expect(server.call("POST /trmm-imports/i1/computers/c1/link").body).toEqual({ deviceId: "d1" }));
    await user.click(screen.getByRole("button", { name: "Read patch policies again" }));
    await user.type(await screen.findByLabelText(/TacticalRMM API key/), KEY);
    await user.click(screen.getByRole("button", { name: "Continue" }));
    await waitFor(() => expect(server.callsTo("POST /trmm-imports/i1/patch-policies")).toHaveLength(1));
    expectKeyOnlyInHeader(server, KEY, "POST /trmm-imports/i1/patch-policies");
  });
});
