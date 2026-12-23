import { describe, expect, it } from "vitest";
import { screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp, renderWithProviders } from "../../test/render";
import { AssetPanel } from "./AssetPanel";

// Warranty and lifecycle (ADR-0118): the vendor credentials in Settings, and an asset's sources and lookup.

const settings = {
  vendors: [
    { vendor: "dell", configured: true, clientId: "key1", lastAt: "2026-12-20T10:00:00Z", lastError: "the service refused the credentials" },
    { vendor: "lenovo", configured: false },
  ],
  tableDate: "2026-12-22",
};

const source = (s: string, value: string, extra = {}) => ({ source: s, value, state: "reported", recordedAt: "2026-12-20T10:00:00Z", ...extra });

const asset = {
  id: "a1", organizationId: "o1", siteId: "s1", siteName: "Head office", deviceId: "d1", kind: "laptop", status: "in_use", name: "PC1",
  manufacturer: "Dell", model: "Latitude", serialNumber: "ABC", sku: "", chassisType: "", assetTag: "", smbiosUuid: "",
  purchaseDate: null, warrantyExpiry: "2027-01-05", warrantyStatus: "active", osEolDate: null, notes: "",
  warrantyState: "expiring", ageStatus: "", osSupport: "", canManage: true, createdAt: "2026-01-01T00:00:00Z", updatedAt: "2026-01-01T00:00:00Z",
  fields: [
    { field: "warranty_expiry", label: "Warranty expires", effective: "2027-01-05", source: "vendor", differs: false, editable: true, sources: [source("vendor", "2027-01-05", { reason: "ProSupport" })] },
    { field: "os_eol_date", label: "OS end of support", effective: "", differs: false, editable: true, sources: [{ source: "catalog", value: "", state: "unsupported", reason: "A rolling release has no end of support date.", recordedAt: "2026-12-20T10:00:00Z" }] },
  ],
};

describe("Settings > Warranty", () => {
  it("shows each maker's state and saves new credentials", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      ...unreportedRoutes(),
      "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
      "GET /settings/warranty": ok(settings),
      "PUT /settings/warranty/lenovo": ok(settings),
      "DELETE /settings/warranty/dell": ok(settings),
    });
    renderApp("/settings?tab=warranty");
    expect(await screen.findByText("Failing")).toBeInTheDocument();
    await user.type(screen.getByLabelText(/^ClientID/), "lnv");
    await user.click(screen.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("PUT /settings/warranty/lenovo").map((c) => c.body)).toEqual([{ clientId: "", secret: "lnv" }]));
    await user.click(screen.getByRole("button", { name: "Remove" }));
    const confirm = screen.getAllByRole("button", { name: "Remove" }).at(-1)!;
    await user.click(confirm);
    await waitFor(() => expect(server.callsTo("DELETE /settings/warranty/dell")).toHaveLength(1));
  });
});

describe("Asset warranty", () => {
  it("names the source in use and looks a warranty up", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      ...unreportedRoutes(),
      "GET /devices/d1/asset": ok(asset),
      "GET /assets/a1/warranty": ok({ vendor: "dell", configured: true, state: "reported", endDate: "2027-01-05", serviceLevel: "ProSupport", lookedUpAt: "2026-12-20T10:00:00Z", tableDate: "2026-12-22" }),
      "POST /assets/a1/warranty/refresh": ok({ vendor: "dell", configured: true, state: "reported", tableDate: "2026-12-22" }),
      "GET /assets/a1/custom-fields": ok({ items: [] }),
      "GET /attachments": ok({ items: [] }),
      "GET /assets/a1/pages": ok({ items: [] }),
    });
    renderWithProviders(<AssetPanel deviceId="d1" />);
    expect(await screen.findByText(/From: The maker's service/)).toBeInTheDocument();
    expect(screen.getByText(/A rolling release has no end of support date/)).toBeInTheDocument();
    await user.click(await screen.findByRole("button", { name: "Look up now" }));
    await waitFor(() => expect(server.callsTo("POST /assets/a1/warranty/refresh")).toHaveLength(1));
  });
});
