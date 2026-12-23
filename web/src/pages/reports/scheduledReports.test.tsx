import { describe, expect, it } from "vitest";
import { screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { ScheduledReport } from "../../api/types";
import { baseRoutes, installFakeApi, noContent, ok, sessionView, type FakeRequest } from "../../test/fakeApi";
import { renderApp } from "../../test/render";

const MANAGER = sessionView({
  isSuperAdmin: false,
  permissions: ["org.view", "site.view", "device.view", "report.view", "report.manage"],
});

const WEEKLY: ScheduledReport = {
  id: "11111111-1111-4111-8111-111111111111",
  organizationId: "22222222-2222-4222-8222-222222222222",
  organizationName: "Northwind Traders",
  siteId: null,
  siteName: "",
  name: "Weekly devices",
  reportName: "devices",
  params: {},
  schedule: { kind: "weekly", at: "06:00", days: [1] },
  timezone: "Europe/Berlin",
  recipients: ["boss@example.com"],
  format: "csv",
  enabled: true,
  createdByEmail: "admin@example.com",
  nextRunAt: "2026-12-07T05:00:00Z",
  lastRunAt: null,
  lastStatus: "",
  lastDetail: "",
};

function routes(session = MANAGER, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(session),
    "GET /reports/schedules": ok({ items: [WEEKLY] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("scheduled reports", () => {
  it("is a tab only with report.manage", async () => {
    const plain = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "report.view"] });
    installFakeApi(
      routes(plain, { "GET /reports/:name": ok({ name: "devices", title: "Device inventory", columns: [], rows: [], total: 0, truncated: false, generatedAt: "2026-11-16T12:00:00Z" }) }),
    );
    renderApp("/reports");
    await screen.findByRole("tab", { name: "Device inventory" });
    expect(screen.queryByRole("tab", { name: "Schedules" })).not.toBeInTheDocument();
  });

  it("lists schedules and sends one now", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(MANAGER, { "POST /reports/schedules/:id/run": ok({ ...WEEKLY, lastStatus: "sent" }) }));
    renderApp("/reports?report=schedules");
    expect(await screen.findByText("Weekly devices")).toBeInTheDocument();
    expect(screen.getByText(/Mon at 06:00 \(Europe\/Berlin\)/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Send Weekly devices now" }));
    await waitFor(() => expect(server.callsTo("POST /reports/schedules/:id/run")).toHaveLength(1));
  });

  it("schedules the device counts monthly, after the month", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(MANAGER, {
        "GET /organizations": ok({ items: [{ id: WEEKLY.organizationId, name: "Northwind Traders" }] }),
        "POST /reports/schedules": ok({ ...WEEKLY, name: "Billing" }),
      }),
    );
    renderApp("/reports?report=schedules");
    await user.click(await screen.findByRole("button", { name: "New scheduled report" }));
    await user.type(screen.getByLabelText(/^Name/), "Billing");
    await screen.findByRole("option", { name: "Northwind Traders" });
    await user.selectOptions(screen.getByLabelText(/^Organization/), "Northwind Traders");
    await user.selectOptions(screen.getByLabelText(/^Report/), "Monthly device counts");
    await user.selectOptions(screen.getByLabelText(/^One row for each/), "Sites");
    await user.type(screen.getByLabelText(/^Send to/), "billing@example.com");
    await user.click(screen.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("POST /reports/schedules")).toHaveLength(1));
    expect(server.call("POST /reports/schedules").body).toMatchObject({
      reportName: "device-counts",
      params: { breakdown: "site" },
      schedule: { kind: "monthly", dayOfMonth: 2 },
    });
  });

  it("switches one off and deletes it", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(MANAGER, {
        "PUT /reports/schedules/:id": (r: FakeRequest) => ok({ ...WEEKLY, ...(r.body as object), enabled: false }),
        "DELETE /reports/schedules/:id": noContent,
      }),
    );
    renderApp("/reports?report=schedules");
    await user.click(await screen.findByRole("checkbox", { name: "Enabled: Weekly devices" }));
    await waitFor(() => expect(server.callsTo("PUT /reports/schedules/:id")).toHaveLength(1));
    expect((server.callsTo("PUT /reports/schedules/:id")[0]!.body as { enabled: boolean }).enabled).toBe(false);

    await user.click(screen.getByRole("button", { name: "Delete Weekly devices" }));
    await user.click(screen.getByRole("button", { name: "Delete" }));
    await waitFor(() => expect(server.callsTo("DELETE /reports/schedules/:id")).toHaveLength(1));
  });
});
