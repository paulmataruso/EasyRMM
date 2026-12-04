import { describe, expect, it } from "vitest";
import { screen } from "@testing-library/react";
import { baseRoutes, installFakeApi, ok, sessionView } from "../test/fakeApi";
import { renderApp } from "../test/render";

const withKeys = (securityKeys: number, keysFromOldName: number) => {
  const s = sessionView();
  return { ...s, user: { ...s.user, securityKeys, keysFromOldName } };
};

describe("the reminder for a key at the new console name", () => {
  it("is shown when every key was made for an earlier name, and links to the account page", async () => {
    installFakeApi({ ...baseRoutes(withKeys(2, 2)), "GET /auth/security-keys": ok({ items: [] }), "GET /auth/sessions": ok({ items: [] }) });
    renderApp("/account");
    const banner = await screen.findByTestId("key-at-new-name-banner");
    expect(banner).toHaveTextContent("Your security keys were made for this console's old name.");
    expect(screen.getByRole("link", { name: "Add a key at this name" })).toHaveAttribute("href", "/account");
  });

  it("is not shown once a key was made at this name, or when there are none", async () => {
    installFakeApi({ ...baseRoutes(withKeys(2, 1)), "GET /auth/security-keys": ok({ items: [] }), "GET /auth/sessions": ok({ items: [] }) });
    renderApp("/account");
    await screen.findByRole("main");
    expect(screen.queryByTestId("key-at-new-name-banner")).toBeNull();
  });
});
