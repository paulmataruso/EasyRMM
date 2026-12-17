import { describe, expect, it } from "vitest";
import { screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { renderWithProviders } from "../../test/render";
import { TamperProtectionCard } from "./tabs/TamperProtectionCard";

// The tamper-protection card of an organization's Agent settings tab (ADR-0116).

const PATH = "/organizations/o1/agent-protection";
const base = () => baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "org.manage"] }));

describe("Tamper protection card", () => {
  it("warns that the password is shared, and asks for a password before the switch can go on", async () => {
    installFakeApi({ ...base(), [`GET ${PATH}`]: ok({ enabled: false, passwordSet: false, passwordUpdatedAt: null }) });
    renderWithProviders(<TamperProtectionCard organizationId="o1" />);
    expect(await screen.findByText(/works on all of them/)).toBeInTheDocument();
    expect(screen.getByRole("checkbox")).toBeDisabled();
    expect(screen.getByRole("button", { name: "Set password" })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Show password" })).not.toBeInTheDocument();
  });

  it("sets a password, switches protection on, and shows the password only on request", async () => {
    const user = userEvent.setup();
    let state = { enabled: false, passwordSet: false, passwordUpdatedAt: null as string | null };
    const api = installFakeApi({
      ...base(),
      [`GET ${PATH}`]: () => ok(state),
      [`PUT ${PATH}/password`]: () => {
        state = { ...state, passwordSet: true, passwordUpdatedAt: "2026-12-17T10:00:00Z" };
        return ok(state);
      },
      [`PUT ${PATH}`]: (req) => {
        state = { ...state, enabled: (req.body as { enabled: boolean }).enabled };
        return ok(state);
      },
      [`POST ${PATH}/password/reveal`]: ok({ password: "correct horse battery" }),
    });
    renderWithProviders(<TamperProtectionCard organizationId="o1" />);

    await user.click(await screen.findByRole("button", { name: "Set password" }));
    await user.type(screen.getByLabelText(/New password/), "correct horse battery");
    await user.click(screen.getByRole("button", { name: "Save password" }));
    await waitFor(() => expect(api.callsTo(`PUT ${PATH}/password`)).toHaveLength(1));
    expect(api.call(`PUT ${PATH}/password`).body).toEqual({ password: "correct horse battery" });

    const toggle = await screen.findByRole("checkbox");
    await waitFor(() => expect(toggle).toBeEnabled());
    await user.click(toggle);
    await waitFor(() => expect(api.call(`PUT ${PATH}`).body).toEqual({ enabled: true }));

    expect(screen.queryByText("correct horse battery")).not.toBeInTheDocument();
    await user.click(await screen.findByRole("button", { name: "Show password" }));
    expect(await screen.findByText("correct horse battery")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Hide password" }));
    expect(screen.queryByText("correct horse battery")).not.toBeInTheDocument();
  });

  it("shows what the server says is wrong with a password", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...base(),
      [`GET ${PATH}`]: ok({ enabled: true, passwordSet: true, passwordUpdatedAt: "2026-12-17T10:00:00Z" }),
      [`PUT ${PATH}/password`]: fail(422, "validation_failed", "Some fields need attention.", { password: "The password needs 8 to 128 characters." }),
    });
    renderWithProviders(<TamperProtectionCard organizationId="o1" />);
    await user.click(await screen.findByRole("button", { name: "Change password" }));
    await user.type(screen.getByLabelText(/New password/), "short");
    await user.click(screen.getByRole("button", { name: "Save password" }));
    expect(await screen.findByText("The password needs 8 to 128 characters.")).toBeInTheDocument();
  });
});
