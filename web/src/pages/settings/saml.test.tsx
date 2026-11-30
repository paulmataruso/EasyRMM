import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { SamlProvider, SamlProviderInput } from "../../api/types";
import {
  baseRoutes,
  installFakeApi,
  ok,
  sessionView,
} from "../../test/fakeApi";
import { renderApp } from "../../test/render";

const OKTA: SamlProvider = {
  id: "8d3c1f0e-0000-4000-8000-0000000000aa",
  name: "Okta",
  metadataUrl: "",
  entityId: "http://www.okta.com/exk1",
  ssoUrl: "https://example.okta.com/sso/saml",
  sloUrl: "",
  certificate: "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n",
  attributeMapping: { email: "", name: "", groups: "" },
  groupMapping: [],
  allowedDomains: ["example.com"],
  jitProvisioning: false,
  requireSso: false,
  trustMfa: false,
  enabled: true,
  createdAt: "2026-11-28T09:00:00Z",
  updatedAt: "2026-11-28T09:00:00Z",
};

const main = () => within(screen.getByRole("main"));

describe("SAML settings", () => {
  it("shows the service provider details and adds a provider with a group rule", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /settings/sso": ok({
        redirectUri: "https://rmm.example.com/cb",
        providers: [],
      }),
      "GET /settings/sso/saml": ok({
        entityId: "https://rmm.example.com/api/v1/auth/saml/metadata",
        acsUrl: "https://rmm.example.com/api/v1/auth/saml/acs",
        metadataUrl: "https://rmm.example.com/api/v1/auth/saml/metadata",
        providers: [],
      }),
      "GET /organizations": ok({ items: [] }),
      "GET /audit": ok({ items: [] }),
      "POST /settings/sso/saml/providers": ok(OKTA),
    });
    renderApp("/settings?tab=sso");
    await screen.findByRole("heading", { name: "Single sign-on", level: 1 });
    expect(
      await main().findByText("https://rmm.example.com/api/v1/auth/saml/acs"),
    ).toBeInTheDocument();
    expect(main().getByText("No SAML providers yet")).toBeInTheDocument();

    await user.click(main().getByRole("button", { name: "Add SAML provider" }));
    const paste = async (label: RegExp, text: string) => {
      await user.click(main().getByLabelText(label));
      await user.paste(text);
    };
    await paste(/^Name/, "Okta");
    await paste(/^Entity ID/, OKTA.entityId);
    await paste(/^Single sign-on URL/, OKTA.ssoUrl);
    await paste(/^Signing certificate/, OKTA.certificate);
    await paste(/^Email domains/, "example.com");
    await user.click(main().getByRole("button", { name: "Add rule" }));
    await user.click(main().getByLabelText("Group"));
    await user.paste("Admins");
    await user.selectOptions(main().getByLabelText("Role"), "super_admin");
    await user.click(main().getByLabelText(/Create accounts at first sign-in/));
    await user.click(
      main().getAllByRole("button", { name: "Add provider" }).at(-1)!,
    );

    await waitFor(() =>
      expect(server.callsTo("POST /settings/sso/saml/providers")).toHaveLength(
        1,
      ),
    );
    const body = server.callsTo("POST /settings/sso/saml/providers")[0]!
      .body as SamlProviderInput;
    expect(body).toMatchObject({
      name: "Okta",
      entityId: OKTA.entityId,
      ssoUrl: OKTA.ssoUrl,
      allowedDomains: ["example.com"],
      groupMapping: [{ group: "Admins", role: "super_admin" }],
      jitProvisioning: true,
      requireSso: false,
      enabled: true,
    });
  });
});
