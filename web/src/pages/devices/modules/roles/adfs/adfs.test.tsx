import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../../../../test/fakeApi";
import { device, history, inventory, metrics } from "../../../../../test/fixtures";
import { renderApp } from "../../../../../test/render";
import { attention, behaviorText, byExpiry, expiry, trustHealth } from "./adfsText";
import type { AdfsCertificate, AdfsRelyingParty, AdfsStatus, AdfsTrusts } from "./types";

const NOW = Date.parse("2026-06-01T00:00:00Z");
const inDays = (n: number, from = Date.now()) => new Date(from + n * 86_400_000 + 3_600_000).toISOString();

const cert = (use: AdfsCertificate["use"], expires: string | null, primary = true): AdfsCertificate => ({
  use, primary, thumbprint: `${use}-${primary}`, subject: `CN=${use}`, expires, newCertificateOn: null, switchOn: null,
});

const trust: AdfsRelyingParty = {
  name: "Payroll", enabled: true, identifiers: ["urn:contoso:payroll"], monitoring: true, autoUpdate: true,
  metadataUrl: "https://payroll.contoso.test/metadata", lastChecked: "2026-05-31T00:00:00Z", checkSucceeded: true,
  conflict: false, encryptionExpires: null, signingExpires: null,
};

describe("AD FS text", () => {
  it("colours a certificate by the days it has left", () => {
    expect(expiry(inDays(31, NOW), NOW).tone).toBe("ok");
    expect(expiry(inDays(29, NOW), NOW)).toEqual({ tone: "warn", text: "29 days left" });
    expect(expiry(inDays(-1, NOW), NOW)).toEqual({ tone: "danger", text: "Expired" });
    expect(expiry(null).tone).toBe("neutral");
  });
  it("sorts by expiry and counts only the certificates in use", () => {
    const certs = [cert("ssl", inDays(400, NOW)), cert("token_signing", inDays(10, NOW)), cert("token_signing", inDays(-5, NOW), false)];
    expect(byExpiry(certs).map((c) => c.thumbprint)).toEqual(["token_signing-false", "token_signing-true", "ssl-true"]);
    expect(attention(certs, NOW)).toEqual({ expired: 0, soon: 1 });
  });
  it("names the worst thing wrong with a trust", () => {
    expect(trustHealth(trust, NOW).text).toBe("OK");
    expect(trustHealth({ ...trust, enabled: false, checkSucceeded: false }, NOW).text).toBe("Disabled");
    expect(trustHealth({ ...trust, checkSucceeded: false }, NOW).tone).toBe("danger");
    expect(trustHealth({ ...trust, conflict: true }, NOW).tone).toBe("warn");
    expect(trustHealth({ ...trust, signingExpires: inDays(-1, NOW) }, NOW).text).toBe("Certificate expired");
    expect(trustHealth({ ...trust, encryptionExpires: inDays(5, NOW) }, NOW).text).toBe("Certificate expires soon");
    expect(trustHealth({ ...trust, monitoring: false, lastChecked: null, checkSucceeded: null }, NOW).text).toBe("Not monitored");
    expect(trustHealth({ ...trust, lastChecked: null, checkSucceeded: null }, NOW).text).toBe("Not checked yet");
    expect(behaviorText(4)).toBe("4 (Windows Server 2019 or later)");
    expect(behaviorText(9)).toBe("9");
  });
});

const AGENT = {
  version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z",
  enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null,
};

const STATUS: AdfsStatus = {
  serviceState: "running", account: "CONTOSO\\adfs-gmsa$", accountKind: "gmsa", serviceName: "adfs.contoso.test",
  displayName: "Contoso", identifier: "http://adfs.contoso.test/adfs/services/trust", farmRole: "primary", primaryServer: "",
  database: "wid", sqlServer: "", behaviorLevel: 4, nodes: [{ name: "FS01.contoso.test", primary: true, behaviorLevel: 4, heartbeat: null }],
  autoRollover: true, generationDays: 20, promotionDays: 5,
  certificates: [cert("token_signing", inDays(300)), cert("ssl", inDays(12))], notes: [],
};
const TRUSTS: AdfsTrusts = {
  truncated: false,
  relyingParties: [{ ...trust, checkSucceeded: false }],
  claimsProviders: [{ name: "Active Directory", enabled: true }],
};

function open(results: Record<string, { ok: boolean; data?: unknown; failure?: { code: string; message: string } }>) {
  installFakeApi({
    ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "adfs.view"] })),
    "GET /devices/:id": ok(device("d1", "FS01", { platform: "windows", osDescription: "Windows Server 2025", agent: AGENT })),
    "GET /devices/:id/roles": ok({ known: true, reportedAt: "2026-11-26T10:00:00Z", roles: [{ name: "ad_fs", state: "present", module: "adfs", label: "AD FS", enabled: true }] }),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [] }),
    "POST /devices/:id/winmod-read/:action": (req: { params: Record<string, string> }) =>
      ok({ action: req.params.action, takenAt: null, stale: true, data: null, refreshing: true, offline: false, runId: req.params.action }),
    "GET /winmod/runs/:id": (req: { params: Record<string, string> }) =>
      ok({ runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ...results[req.params.id!] }),
  } as Parameters<typeof installFakeApi>[0]);
  renderApp("/devices/d1?tab=roles");
}

describe("the AD FS view", () => {
  it("warns about a certificate that runs out, lists it first and marks a failing trust", async () => {
    open({
      "adfs.status": { ok: true, data: STATUS },
      "adfs.trusts": { ok: true, data: TRUSTS },
      "adfs.events": { ok: true, data: { events: [{ time: "2026-11-26T09:00:00Z", id: 364, level: "error", message: "Sign-in failed." }] } },
    });
    expect(await screen.findByText("A certificate expires within 30 days")).toBeInTheDocument();
    const rows = within(screen.getByText("Used for").closest("table")!).getAllByRole("row");
    expect(rows[1]).toHaveTextContent("TLS (HTTPS)");
    expect(await screen.findByText("Metadata check failed")).toBeInTheDocument();
    expect(screen.getByText("Sign-in failed.")).toBeInTheDocument();
    expect(screen.getByText("CONTOSO\\adfs-gmsa$ (managed service account)")).toBeInTheDocument();
  });

  it("says where the trusts are read on a secondary server", async () => {
    open({
      "adfs.status": { ok: true, data: { ...STATUS, farmRole: "secondary", primaryServer: "FS00.contoso.test", behaviorLevel: null, autoRollover: null, database: "sql", sqlServer: "SQL01", nodes: [], certificates: [] } },
      "adfs.trusts": { ok: false, failure: { code: "secondary_server", message: "This is a secondary server. Trusts are read on the primary server." } },
      "adfs.events": { ok: true, data: { events: [] } },
    });
    expect(await screen.findByText("Secondary, primary is FS00.contoso.test")).toBeInTheDocument();
    expect(await screen.findByText(/Trusts are read on the primary server/)).toBeInTheDocument();
    expect(screen.getByText("SQL Server on SQL01")).toBeInTheDocument();
    expect(screen.getByText("Nothing recorded")).toBeInTheDocument();
  });
});
