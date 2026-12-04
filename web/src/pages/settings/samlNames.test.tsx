import { describe, expect, it } from "vitest";
import { render, screen } from "@testing-library/react";
import type { SamlProvider } from "../../api/types";
import { SamlNamesCard } from "./SamlSection";

const base: SamlProvider = {
  id: "8d3c1f0e-0000-4000-8000-0000000000aa",
  name: "Okta",
  metadataUrl: "",
  entityId: "http://www.okta.com/exk1",
  ssoUrl: "https://example.okta.com/sso/saml",
  sloUrl: "",
  certificate: "x",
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

const name = (origin: string, confirmed: boolean) => ({
  origin,
  entityId: `${origin}/api/v1/auth/saml/metadata`,
  acsUrl: `${origin}/api/v1/auth/saml/acs`,
  confirmed,
});

describe("SAML by name", () => {
  it("shows nothing while the console has one name", () => {
    const { container } = render(<SamlNamesCard providers={[{ ...base, names: [name("https://old.example.net", true)] }]} />);
    expect(container).toBeEmptyDOMElement();
  });

  it("lists each name's URLs and links a test to a name that has not worked yet", () => {
    render(
      <SamlNamesCard
        providers={[{ ...base, names: [name("https://old.example.net", true), name("https://rmm.example.com", false)] }]}
      />,
    );
    expect(screen.getByTestId("saml-names")).toHaveTextContent("https://rmm.example.com/api/v1/auth/saml/acs");
    expect(screen.getByText("Works")).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "Test at rmm.example.com" })).toHaveAttribute(
      "href",
      `https://rmm.example.com/api/v1/auth/saml/${base.id}/start?test=1`,
    );
  });
});
