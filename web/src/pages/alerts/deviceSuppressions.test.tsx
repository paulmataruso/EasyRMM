import { describe, expect, it } from "vitest";
import { screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { AlertSuppression } from "../../api/types";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { renderWithProviders } from "../../test/render";
import { DeviceSuppressionsCard } from "./DeviceSuppressionsCard";

const S: AlertSuppression = {
  id: "s1",
  deviceId: "d1",
  deviceName: "DB-01",
  kind: "disk_free",
  subject: "C:",
  subjectLabel: "Disk C: almost full",
  reason: "A backup disk that is meant to be full",
  createdBy: "tech@example.test",
  createdAt: "2026-11-20T10:00:00Z",
  canManage: true,
};

describe("a device's suppressed alerts", () => {
  it("lists them and allows one again", async () => {
    const server = installFakeApi({ ...baseRoutes(sessionView()), "GET /alerts/suppressions": ok({ items: [S] }), "DELETE /alerts/suppressions/:id": noContent });
    renderWithProviders(<DeviceSuppressionsCard deviceId="d1" />);
    expect(await screen.findByText("Disk C: almost full")).toBeInTheDocument();
    expect(screen.getByText(/A backup disk that is meant to be full/)).toBeInTheDocument();
    expect(server.call("GET /alerts/suppressions").query.get("deviceId")).toBe("d1");
    await userEvent.setup().click(screen.getByRole("button", { name: "Allow again" }));
    await waitFor(() => expect(server.call("DELETE /alerts/suppressions/:id").path).toBe("/alerts/suppressions/s1"));
  });

  it("shows nothing where none is suppressed, or no way to allow one again to those who may not", async () => {
    installFakeApi({ ...baseRoutes(sessionView()), "GET /alerts/suppressions": ok({ items: [] }) });
    const { unmount } = renderWithProviders(<DeviceSuppressionsCard deviceId="d1" />);
    await waitFor(() => expect(screen.queryByText("Suppressed alerts")).not.toBeInTheDocument());
    unmount();
    installFakeApi({ ...baseRoutes(sessionView()), "GET /alerts/suppressions": ok({ items: [{ ...S, canManage: false }] }) });
    renderWithProviders(<DeviceSuppressionsCard deviceId="d1" />);
    expect(await screen.findByText("Disk C: almost full")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Allow again" })).not.toBeInTheDocument();
  });

  it("shows nothing when the list cannot be read", async () => {
    installFakeApi({ ...baseRoutes(sessionView()), "GET /alerts/suppressions": fail(500, "internal", "Broken.") });
    renderWithProviders(<DeviceSuppressionsCard deviceId="d1" />);
    await waitFor(() => expect(screen.queryByText("Suppressed alerts")).not.toBeInTheDocument());
  });
});
