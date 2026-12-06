import { describe, expect, it } from "vitest";
import { screen } from "@testing-library/react";
import { KeystoreNotice, keystoreNoticeText } from "./KeystoreNotice";
import type { KeystoreReadiness } from "./useKeystoreReadiness";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { renderWithProviders } from "../../test/render";

const r = (over: Partial<KeystoreReadiness>): KeystoreReadiness => ({ state: "ready", orgCredentialKey: true, canSeal: true, canOpen: true, ...over });

describe("keystoreNoticeText", () => {
  it("says nothing while ready", () => {
    expect(keystoreNoticeText(r({}))).toBeNull();
  });
  it("says new secrets can still be saved when sealed with the organization's key", () => {
    const n = keystoreNoticeText(r({ state: "sealed", canOpen: false }));
    expect(n?.tone).toBe("info");
    expect(n?.text).toBe("New secrets can still be saved; showing one needs the keystore open.");
  });
  it("says the keystore must be open once when sealed with no organization key", () => {
    const n = keystoreNoticeText(r({ state: "sealed", orgCredentialKey: false, canSeal: false, canOpen: false }));
    expect(n?.tone).toBe("warn");
    expect(n?.text).toBe("The keystore must be open once to make this organization's key.");
  });
  it("covers not set up, set up at the host and unreachable", () => {
    expect(keystoreNoticeText(r({ state: "not_set_up" }))?.text).toBe("Secrets cannot be stored yet: the keystore is not set up.");
    expect(keystoreNoticeText(r({ state: "setup_at_host" }))?.link).toBe(false);
    expect(keystoreNoticeText(r({ state: "unreachable" }))?.text).toBe("The keystore cannot be reached.");
  });
});

function Page() {
  return <KeystoreNotice organizationId="o1" />;
}

describe("KeystoreNotice", () => {
  it("shows the sealed note with a link for someone who manages settings", async () => {
    installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "settings.manage"] as never })),
      "GET /organizations/:id/keystore-readiness": ok(r({ state: "sealed", canOpen: false })),
    });
    renderWithProviders(<Page />);
    expect(await screen.findByText(/New secrets can still be saved/)).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "Open the keystore page" })).toHaveAttribute("href", "/settings?tab=keystore");
  });
  it("shows no link to someone who does not manage settings", async () => {
    installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view"] as never })),
      "GET /organizations/:id/keystore-readiness": ok(r({ state: "not_set_up", orgCredentialKey: false, canSeal: false, canOpen: false })),
    });
    renderWithProviders(<Page />);
    expect(await screen.findByText(/the keystore is not set up/)).toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "Open the keystore page" })).toBeNull();
  });
});
