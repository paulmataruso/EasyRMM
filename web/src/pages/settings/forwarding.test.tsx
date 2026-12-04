import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { LogSettings, SyslogDestination, SyslogDestinationInput } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { renderApp } from "../../test/render";
import { isPrivateHost } from "./SyslogDestinationsTab";

const NEW: SyslogDestination = {
  id: "d1",
  name: "SIEM",
  enabled: true,
  transport: "tcp",
  host: "siem.example.com",
  port: 514,
  facility: 13,
  caCert: "",
  clientCert: "",
  clientKeySet: false,
  carriesAudit: true,
  carriesLogs: true,
  logOrganizations: [],
  logSources: [],
  logFacility: 16,
  logSensitive: true,
  privateApproved: false,
  hostname: "rmm.example.com",
  createdAt: new Date().toISOString(),
  status: { lastId: 0, backlog: 0, backlogMore: false, stored: 10, storedMore: false, stopping: false, gapEvents: 0 },
};

const main = () => within(screen.getByRole("main"));

function routes(items: SyslogDestination[]) {
  return {
    ...baseRoutes(sessionView()),
    "GET /syslog-destinations": ok({ items }),
    "GET /syslog-destinations/organization-owned": ok({ items: [] }),
    "GET /audit": ok({ items: [] }),
  };
}

describe("syslog destinations", () => {
  it("starts with an empty list and adds a destination that carries both", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes([]), "POST /syslog-destinations": ok(NEW) });
    renderApp("/settings?tab=forwarding");

    expect(await screen.findByRole("heading", { name: "Syslog destinations", level: 1 })).toBeInTheDocument();
    expect(await main().findByText("No destinations yet")).toBeInTheDocument();
    await user.click(main().getByRole("button", { name: /Add destination/ }));
    await user.type(main().getByLabelText(/^Name/), "SIEM");
    await user.type(main().getByLabelText(/^Collector/), "siem.example.com");
    await user.selectOptions(main().getByLabelText(/^Transport/), "tcp");
    expect(main().getByLabelText(/^Port/)).toHaveValue("514");
    // The audit log and device logs are both on by default on the platform; UDP takes device logs away.
    expect(main().getByLabelText(/The audit log/)).toBeChecked();
    expect(main().getByRole("checkbox", { name: /Device logs\s*What the collector keeps/ })).toBeChecked();
    await user.click(main().getByRole("button", { name: "Save" }));

    await waitFor(() => expect(server.callsTo("POST /syslog-destinations")).toHaveLength(1));
    const sent = server.callsTo("POST /syslog-destinations")[0]!.body as SyslogDestinationInput;
    expect(sent).toMatchObject({ name: "SIEM", host: "siem.example.com", port: 514, transport: "tcp", carriesAudit: true, carriesLogs: true, logFacility: 16, logSensitive: true, startFrom: "beginning" });
  });

  it("lists a destination with its state, and shows what the server refused", async () => {
    const user = userEvent.setup();
    const failing: SyslogDestination = { ...NEW, status: { ...NEW.status, lastError: "Connection refused", lastErrorAt: new Date().toISOString(), failingSince: new Date().toISOString(), gapEvents: 12, gapAt: new Date().toISOString() } };
    installFakeApi({ ...routes([failing]), "PUT /syslog-destinations/d1": fail(422, "validation_failed", "Check the fields.", { host: "must be a host name" }) });
    renderApp("/settings?tab=forwarding");
    expect(await screen.findByRole("heading", { name: "Syslog destinations", level: 1 })).toBeInTheDocument();
    expect(await main().findByText("Failing")).toBeInTheDocument();
    expect(main().getByText("Connection refused")).toBeInTheDocument();
    expect(main().getByText(/12 device log events missed/)).toBeInTheDocument();
    await user.click(main().getByRole("button", { name: "Edit SIEM" }));
    await user.clear(main().getByLabelText(/^Collector/));
    await user.type(main().getByLabelText(/^Collector/), "bad host");
    await user.click(main().getByRole("button", { name: "Save" }));
    expect(await main().findByText("must be a host name")).toBeInTheDocument();
  });

  it("shows a destination's recent deliveries, a repeated failure once", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...routes([NEW]),
      "GET /syslog-destinations/:id/deliveries": ok({
        items: [
          { at: new Date().toISOString(), kind: "logs", ok: true, events: 42 },
          { at: new Date().toISOString(), kind: "test", ok: false, events: 0, message: "Connection refused" },
        ],
      }),
    });
    renderApp("/settings?tab=forwarding");
    await screen.findByRole("heading", { name: "Syslog destinations", level: 1 });
    await user.click(await main().findByRole("button", { name: "Recent deliveries to SIEM" }));
    const table = await screen.findByRole("table", { name: "Recent deliveries" });
    expect(within(table).getByText("42 events")).toBeInTheDocument();
    expect(within(table).getByText("Delivered")).toBeInTheDocument();
    expect(within(table).getByText("Failed")).toBeInTheDocument();
    expect(within(table).getByText("Connection refused")).toBeInTheDocument();
  });

  it("says nothing was sent to a destination with no deliveries", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes([NEW]), "GET /syslog-destinations/:id/deliveries": ok({ items: [] }) });
    renderApp("/settings?tab=forwarding");
    await screen.findByRole("heading", { name: "Syslog destinations", level: 1 });
    await user.click(await main().findByRole("button", { name: "Recent deliveries to SIEM" }));
    expect(await screen.findByText("Nothing has been sent to this destination yet.")).toBeInTheDocument();
  });

  it("knows a private address", () => {
    for (const h of ["10.1.2.3", "192.168.0.9", "172.20.0.1", "127.0.0.1", "::1"]) expect(isPrivateHost(h)).toBe(true);
    for (const h of ["8.8.8.8", "172.32.0.1", "siem.example.com", "203.0.113.9"]) expect(isPrivateHost(h)).toBe(false);
  });
});

describe("log settings", () => {
  it("shows what is in effect and sends only what was chosen", async () => {
    const user = userEvent.setup();
    const platform: LogSettings = {
      set: { retentionDays: null, mode: null, deviceDailyBytes: null, organizationDailyBytes: null, maxSizeBytes: null, sharePercent: null },
      effective: { retentionDays: 30, mode: "store", deviceDailyBytes: 256 << 20, organizationDailyBytes: 0, maxSizeBytes: 0, sharePercent: 0 },
      storeReady: true,
    };
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /settings/logs": ok(platform),
      "GET /logs/usage": ok({ items: [{ organizationId: "o1", name: "Acme", dayBytes: 1 << 20, totalBytes: 5 << 20, blocks: 4, effective: platform.effective }] }),
      "GET /logs/space": ok({ measured: false, totalBytes: 0, freeBytes: 0, floorBytes: 0, storeBytes: 1 << 20, maxBytes: 0, stopped: false, ballast: "unknown", sharePastStart: false }),
      "PUT /settings/logs": ok(platform),
    });
    renderApp("/settings?tab=log-settings");
    expect(await screen.findByRole("heading", { name: "Log settings", level: 1 })).toBeInTheDocument();
    expect(await main().findByText("Acme")).toBeInTheDocument();
    await user.selectOptions(main().getAllByLabelText(/^Keep logs for/)[0]!, "90");
    await user.selectOptions(main().getAllByLabelText(/^Mode/)[0]!, "forward");
    expect(main().getByText(/logs are not searchable here/)).toBeInTheDocument();
    await user.click(main().getAllByRole("button", { name: "Save" })[0]!);
    await waitFor(() => expect(server.callsTo("PUT /settings/logs")).toHaveLength(1));
    expect(server.callsTo("PUT /settings/logs")[0]!.body).toEqual({
      retentionDays: 90, mode: "forward", deviceDailyBytes: null, organizationDailyBytes: null, maxSizeBytes: null, sharePercent: null,
    });
  });

  it("sets the store's size cap and an organization's share, and shows the disk", async () => {
    const user = userEvent.setup();
    const platform: LogSettings = {
      set: { retentionDays: null, mode: null, deviceDailyBytes: null, organizationDailyBytes: null, maxSizeBytes: null, sharePercent: null },
      effective: { retentionDays: 30, mode: "store", deviceDailyBytes: 256 << 20, organizationDailyBytes: 0, maxSizeBytes: 0, sharePercent: 0 },
      storeReady: true,
    };
    const GIB = 1 << 30;
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /settings/logs": ok(platform),
      "GET /logs/usage": ok({ items: [{ organizationId: "o1", name: "Acme", dayBytes: 1 << 20, totalBytes: 5 << 20, blocks: 4, effective: platform.effective }] }),
      "GET /organizations/o1/log-settings": ok(platform),
      "GET /logs/space": ok({
        measured: true, totalBytes: 500 * GIB, freeBytes: 20 * GIB, floorBytes: 25 * GIB, storeBytes: 40 * GIB, maxBytes: 0, stopped: true,
        reason: "the free space on the logs disk is below its floor", ballast: "missing", sharePastStart: true,
      }),
      "PUT /settings/logs": ok(platform),
      "PUT /organizations/o1/log-settings": ok(platform),
    });
    renderApp("/settings?tab=log-settings");
    expect(await screen.findByRole("heading", { name: "Log settings", level: 1 })).toBeInTheDocument();
    expect(await main().findByText("The log store is not taking logs")).toBeInTheDocument();
    expect(main().getByText(/below its floor/)).toBeInTheDocument();
    expect(main().getByText("The ballast file is missing")).toBeInTheDocument();
    expect(main().getByText("Floor")).toBeInTheDocument();
    // The cap is the platform's; the share is each organization's own and the platform's default.
    await user.type(main().getByLabelText(/^Size cap for the store/), "200");
    await user.type(main().getAllByLabelText(/^Share of the disk/)[0]!, "40");
    await user.click(main().getAllByRole("button", { name: "Save" })[0]!);
    await waitFor(() => expect(server.callsTo("PUT /settings/logs")).toHaveLength(1));
    expect(server.callsTo("PUT /settings/logs")[0]!.body).toMatchObject({ maxSizeBytes: 200 * GIB, sharePercent: 40 });
    await user.click(await main().findByRole("button", { name: "Settings of Acme" }));
    expect(main().getAllByLabelText(/^Size cap for the store/)).toHaveLength(1);
    await user.type((await main().findAllByLabelText(/^Share of the disk/))[1]!, "10");
    await user.click(main().getAllByRole("button", { name: "Save" })[1]!);
    await waitFor(() => expect(server.callsTo("PUT /organizations/o1/log-settings")).toHaveLength(1));
    expect(server.callsTo("PUT /organizations/o1/log-settings")[0]!.body).toMatchObject({ maxSizeBytes: null, sharePercent: 10 });
  });

  it("lists logs of an organization that is gone and deletes them only when asked", async () => {
    const user = userEvent.setup();
    const platform: LogSettings = {
      set: { retentionDays: null, mode: null, deviceDailyBytes: null, organizationDailyBytes: null, maxSizeBytes: null, sharePercent: null },
      effective: { retentionDays: 30, mode: "store", deviceDailyBytes: 256 << 20, organizationDailyBytes: 0, maxSizeBytes: 0, sharePercent: 0 },
      storeReady: true,
    };
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /settings/logs": ok(platform),
      "GET /logs/space": ok({ measured: false, totalBytes: 0, freeBytes: 0, floorBytes: 0, storeBytes: 0, maxBytes: 0, stopped: false, ballast: "unknown", sharePastStart: false }),
      "GET /logs/usage": ok({
        items: [
          { organizationId: "o1", name: "Acme", dayBytes: 1 << 20, totalBytes: 5 << 20, blocks: 4, effective: platform.effective },
          { organizationId: "o9", name: "Unknown organization (0a1b2c3d)", dayBytes: 0, totalBytes: 3 << 20, blocks: 2, effective: platform.effective, orphaned: true },
        ],
      }),
      "DELETE /logs/orphaned/o9": ok({ blocks: 2, events: 40 }),
    });
    renderApp("/settings?tab=log-settings");
    expect(await screen.findByRole("heading", { name: "Log settings", level: 1 })).toBeInTheDocument();
    expect(await main().findByText(/Orphaned: the organization is gone/)).toBeInTheDocument();
    // Acme keeps its settings button; the orphan has none, only the deletion.
    expect(main().getAllByRole("button", { name: /^Settings of/ })).toHaveLength(1);
    await user.click(main().getByRole("button", { name: /Delete the orphaned logs of/ }));
    expect(server.callsTo("DELETE /logs/orphaned/o9")).toHaveLength(0);
    await user.click(await screen.findByRole("button", { name: "Delete" }));
    await waitFor(() => expect(server.callsTo("DELETE /logs/orphaned/o9")).toHaveLength(1));
  });
});
