import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type {
  EscrowCheckReport,
  KeystoreAlert,
  KeystoreNotice,
  KeystoreOrgSettings,
  KeystoreStatus,
} from "../../api/types";
import {
  baseRoutes,
  fail,
  installFakeApi,
  noContent,
  ok,
  sessionView,
  unreportedRoutes,
} from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { forgetKeystoreSetup } from "./keystoreSetup";

// The keystore's console pages (ADR-0081): Settings > Keystore and an organization's Recovery keys tab.

const ALERT: KeystoreAlert = {
  id: "a1",
  kind: "keystore_file_mode",
  subject: "keystore",
  severity: "warning",
  detail: "The keystore's key is protected by a file on its own host.",
  openedAt: "2026-11-26T10:00:00Z",
};
const ORG_ALERT: KeystoreAlert = {
  id: "a2",
  organizationId: "o1",
  kind: "escrow_conflict",
  severity: "warning",
  detail: "A different recovery key arrived.",
  openedAt: "2026-11-26T11:00:00Z",
};
const OTHER_ALERT: KeystoreAlert = { ...ORG_ALERT, id: "a3", organizationId: "o2", detail: "Another organization's." };
const STATUS: KeystoreStatus = {
  state: "unsealed",
  mode: "tpm",
  primary: 1,
  recoveryVerified: true,
  kekUsage: [{ version: 1, keys: 3 }],
  versions: [
    { version: 1, mode: "tpm", state: "active", open: true, createdAt: "2026-10-01T09:00:00Z", recoveryVerifiedAt: "2026-10-01T09:05:00Z" },
    { version: 2, mode: "tpm", state: "pending", open: true, createdAt: "2026-11-20T09:00:00Z" },
  ],
};
const NOTICES: KeystoreNotice[] = [
  { id: "n1", device: "pc1", deviceId: "d1", organizationId: "o1", by: "tech@example.test", approver: "boss@example.test", reason: "Disk would not boot after a BIOS update", at: "2026-11-25T10:00:00Z" },
  { id: "n2", device: "other-pc", deviceId: "d2", organizationId: "o2", by: "x@example.test", reason: "Belongs to another organization", at: "2026-11-25T11:00:00Z" },
];

const SUPER = sessionView();
const ORG_ADMIN = sessionView({
  isSuperAdmin: false,
  permissions: ["org.view", "org.manage", "user.manage", "user.view", "site.view", "device.view"],
});

function routes(session: ReturnType<typeof sessionView>, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(session),
    ...unreportedRoutes(),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /organizations/:id": ok(org("o1", "Northwind Traders")),
    "GET /organizations/:id/sites": ok({ items: [] }),
    "GET /sites": ok({ items: [] }),
    "GET /patching": ok({ configured: false }),
    "GET /patching/scope": ok({ organizationId: "o1", organizationName: "Northwind Traders", siteId: null, siteName: "", devices: 0, byPlatform: [], skipped: [], canManage: false }),
    "GET /audit": ok({ items: [] }),
    "GET /keystore": ok(STATUS),
    "GET /keystore/alerts": ok({ alerts: [ALERT, ORG_ALERT, OTHER_ALERT] }),
    "GET /keystore/notices": ok({ notices: NOTICES }),
    "GET /keystore/escrow-check": ok({ fine: 0, checking: 0, again: 0, waiting: 0, lost: 0, missing: 0, devices: [], truncated: false } satisfies EscrowCheckReport),
    "GET /organizations/:id/keystore-settings": ok({ twoPerson: false, luksEscrow: false, approvers: 1 } satisfies KeystoreOrgSettings),
    ...extra,
  };
}

describe("Settings > Keystore", () => {
  it("shows the keystore, its key versions and every open alert", async () => {
    installFakeApi(routes(SUPER));
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("open")).toBeInTheDocument();
    expect(main.getByText("protected by this server's security chip (TPM)")).toBeInTheDocument();
    expect(main.getByText("v1")).toBeInTheDocument();
    expect(main.getByText("not in use yet")).toBeInTheDocument();
    // How many organization keys each version still wraps (slice 4's re-wrap shows here).
    expect(main.getByText("Keys it wraps")).toBeInTheDocument();
    expect(main.getByText("3")).toBeInTheDocument();
    expect(main.getByText("The keystore's key is in a file")).toBeInTheDocument();
    expect(main.getAllByRole("button", { name: /^Resolve:/ })).toHaveLength(3);
  });

  it("resolves an alert and asks the list again", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { "POST /keystore/alerts/:id/resolve": noContent }));
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Resolve: The keystore's key is in a file" }));
    expect(server.call("POST /keystore/alerts/:id/resolve").path).toBe("/keystore/alerts/a1/resolve");
  });

  it("is not offered to someone without the platform right", async () => {
    installFakeApi(routes(ORG_ADMIN, { "GET /users": ok({ items: [], total: 0 }) }));
    renderApp("/settings?tab=keystore");
    // The first part this person may see is shown instead.
    await screen.findByRole("main");
    expect(screen.queryByText("Keystore alerts")).not.toBeInTheDocument();
  });
});

// The keystore is set up, finished, opened and kept from the console, with no command at the host (ADR-0081, amended).
describe("Settings > Keystore, set up from the console", () => {
  const NEW: KeystoreStatus = { state: "uninitialised", primary: 0, versions: [], recoveryVerified: false, tpmAvailable: false, consoleSetup: true };
  const UNPROVED: KeystoreStatus = {
    state: "unsealed",
    mode: "passphrase",
    primary: 0,
    recoveryVerified: false,
    tpmAvailable: false,
    consoleSetup: true,
    versions: [{ version: 1, mode: "passphrase", state: "pending", open: true, createdAt: "2026-11-28T06:39:00Z" }],
  };
  const PROVED: KeystoreStatus = {
    ...UNPROVED,
    primary: 1,
    recoveryVerified: true,
    versions: [{ ...UNPROVED.versions[0]!, state: "active", recoveryVerifiedAt: "2026-11-30T18:00:00Z" }],
  };
  // A keystore this version set up: it checked its bundle against the code itself, so it is finished with no code typed.
  const PENDING: KeystoreStatus = { ...UNPROVED, versions: [{ ...UNPROVED.versions[0]!, canConfirm: true }] };
  const SAVED: KeystoreStatus = {
    ...UNPROVED,
    primary: 1,
    recoveryVerified: true,
    versions: [
      {
        ...UNPROVED.versions[0]!,
        state: "active",
        recoveryVerifiedAt: "2026-11-30T21:08:00Z",
        proof: "self_check",
        bundleTakenAt: "2026-11-30T21:07:00Z",
      },
    ],
  };
  const CODE = "0A1B2-C3D4E-5F6G7-H8J9K";
  const PASS = "a long enough passphrase";
  const quiet = { "GET /keystore/alerts": ok({ alerts: [] }) };

  // What the keystore gives of a recovery file: every version's bundle and the salt, never the code.
  const EXPORT = {
    format: "easyrmm-keystore-recovery-file-v1",
    recoverySalt: "c2FsdHNhbHRzYWx0c2FsdA==",
    bundles: [{ format: "easyrmm-kek-bundle-v1", version: 1, checkValue: "Y3Y=", enc: "ZW5j", ciphertext: "Y3Q=", recoverySalt: "c2FsdHNhbHRzYWx0c2FsdA==" }],
  };

  // jsdom has no object URLs and does not download: the page's file hand-over is watched instead.
  let clicked: string[] = [];
  let saved: Blob[] = [];
  const textOf = (blob: Blob) =>
    new Promise<string>((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(String(reader.result));
      reader.onerror = () => reject(reader.error ?? new Error("unreadable"));
      reader.readAsText(blob);
    });
  beforeEach(() => {
    clicked = [];
    saved = [];
    vi.stubGlobal(
      "URL",
      Object.assign(URL, {
        createObjectURL: (blob: Blob) => {
          saved.push(blob);
          return "blob:file";
        },
        revokeObjectURL: () => undefined,
      }),
    );
    vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(function (this: HTMLAnchorElement) {
      clicked.push(this.download);
    });
  });
  afterEach(() => {
    vi.restoreAllMocks();
    forgetKeystoreSetup();
  });

  it("chooses the protection, shows the code once, hands over the one recovery file and finishes with no code typed back", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(NEW) }));
    server.on("POST /keystore/init", () => {
      server.on("GET /keystore", ok(PENDING));
      return ok({ recoveryCode: CODE, version: 1 });
    });
    server.on("GET /keystore/recovery-file", ok(EXPORT));
    server.on("POST /keystore/confirm-recovery", () => {
      server.on("GET /keystore", ok(SAVED));
      return ok({ version: 1 });
    });
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));

    // No security chip here: it is not offered, and the page says why. Nothing sends the operator to the host.
    await main.findByRole("button", { name: "Set up the keystore" });
    expect(main.queryByRole("radio", { name: /security chip/ })).not.toBeInTheDocument();
    expect(main.getByText(/has no security chip/)).toBeInTheDocument();
    expect(main.getByRole("radio", { name: /^A passphrase/ })).toBeChecked();
    expect(main.queryByText(/at the host|easyrmm-keystore/)).not.toBeInTheDocument();

    await user.type(main.getByLabelText("Passphrase"), "too short");
    await user.click(main.getByRole("button", { name: "Set up the keystore" }));
    expect(main.getByText("The passphrase must be at least 16 characters.")).toBeInTheDocument();
    await user.clear(main.getByLabelText("Passphrase"));
    await user.type(main.getByLabelText("Passphrase"), PASS);
    await user.type(main.getByLabelText("Passphrase again"), PASS + "x");
    await user.click(main.getByRole("button", { name: "Set up the keystore" }));
    expect(main.getByText("The two passphrases are not the same.")).toBeInTheDocument();
    expect(server.callsTo("POST /keystore/init")).toHaveLength(0);
    await user.clear(main.getByLabelText("Passphrase again"));
    await user.type(main.getByLabelText("Passphrase again"), PASS);
    await user.click(main.getByRole("button", { name: "Set up the keystore" }));

    // Step 2, the last: the code is on the page, and finishing waits for a download and the tick. Nothing is typed back.
    expect(await main.findByText(CODE)).toBeInTheDocument();
    expect(main.getByText("Step 2 of 2: save what restores the keystore")).toBeInTheDocument();
    expect(server.call("POST /keystore/init").body).toEqual({ mode: "passphrase", passphrase: PASS });
    const done = main.getByRole("button", { name: "Finish setting up" });
    expect(done).toBeDisabled();
    expect(main.getByText("Download the recovery file or the bundle first.")).toBeInTheDocument();
    expect(main.queryByLabelText("Recovery code")).not.toBeInTheDocument();
    // The two kept apart is still offered beside the one file.
    expect(main.getByRole("button", { name: "Download the bundle only" })).toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Download the recovery file" }));
    await waitFor(() => expect(clicked).toHaveLength(1));
    expect(clicked[0]).toMatch(/^easyrmm-keystore-recovery-\d{4}-\d{2}-\d{2}\.json$/);
    // The one file: what the keystore gave, with the code put in by the browser.
    const file = JSON.parse(await textOf(saved[0]!)) as Record<string, unknown>;
    expect(file).toMatchObject({ ...EXPORT, recoveryCode: CODE });
    expect(String(file.notice)).toMatch(/Keep it offline/);
    expect(done).toBeDisabled();
    expect(main.getByText("Tick the box once it is saved.")).toBeInTheDocument();
    await user.click(main.getByRole("checkbox", { name: /two different places/ }));
    await user.click(done);
    expect(await main.findByText("open")).toBeInTheDocument();
    expect(server.call("POST /keystore/confirm-recovery").body).toEqual({ version: 1 });
    expect(main.queryByText(CODE)).not.toBeInTheDocument();
    expect(main.getByText("protected by a passphrase")).toBeInTheDocument();
    // The code can be checked later, when its administrator chooses to.
    expect(main.getByRole("button", { name: "Check the recovery code (version 1)" })).toBeInTheDocument();
  });

  it("keeps a setup under way when its administrator goes to another settings tab and comes back", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(NEW), "GET /keystore/bundles/:version": ok({}) }));
    server.on("POST /keystore/init", () => {
      server.on("GET /keystore", ok(PENDING));
      return ok({ recoveryCode: CODE, version: 1 });
    });
    server.on("POST /keystore/confirm-recovery", () => {
      server.on("GET /keystore", ok(SAVED));
      return ok({ version: 1 });
    });
    const app = renderApp("/settings?tab=keystore");
    let main = within(await screen.findByRole("main"));
    await user.type(await main.findByLabelText("Passphrase"), PASS);
    await user.type(main.getByLabelText("Passphrase again"), PASS);
    await user.click(main.getByRole("button", { name: "Set up the keystore" }));
    expect(await main.findByText(CODE)).toBeInTheDocument();
    // What the button waits for is said, not left to be guessed.
    expect(main.getByText("Download the recovery file or the bundle first.")).toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Download the bundle only" }));
    expect(await main.findByText("Tick the box once it is saved.")).toBeInTheDocument();
    expect(clicked).toEqual(["easyrmm-keystore-kek-v1.bundle"]);
    const before = (event: Event) => event.defaultPrevented;
    const leaving = new Event("beforeunload", { cancelable: true });
    window.dispatchEvent(leaving);
    expect(before(leaving)).toBe(true);

    // Away to another page of the console and back: the tab is not on the page meanwhile, and the keystore now says it
    // is initialised. The code and the step are where they were.
    app.unmount();
    renderApp("/settings?tab=keystore");
    main = within(await screen.findByRole("main"));
    expect(await main.findByText(CODE)).toBeInTheDocument();
    expect(main.queryByText("The keystore's setup is not finished")).not.toBeInTheDocument();
    expect(main.getByText("Tick the box once it is saved.")).toBeInTheDocument();
    await user.click(main.getByRole("checkbox", { name: /two different places/ }));
    await user.click(main.getByRole("button", { name: "Finish setting up" }));
    expect(await main.findByText("open")).toBeInTheDocument();
    expect(main.queryByText(CODE)).not.toBeInTheDocument();
    // Finished, the page may be left without a question.
    const after = new Event("beforeunload", { cancelable: true });
    window.dispatchEvent(after);
    expect(after.defaultPrevented).toBe(false);
  });

  it("shows a setup under way to the administrator who started it only", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(NEW), "POST /keystore/init": ok({ recoveryCode: CODE, version: 1 }) }));
    const app = renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("radio", { name: /^A key file on this server/ }));
    await user.click(main.getByRole("checkbox", { name: /copy of this server's disk/ }));
    await user.click(main.getByRole("button", { name: "Set up the keystore" }));
    expect(await main.findByText(CODE)).toBeInTheDocument();
    app.unmount();
    // Someone else signs in on the same page: the code is not theirs to see, and is forgotten.
    const other = sessionView();
    installFakeApi(routes({ ...other, user: { ...other.user, id: "another-administrator" } }, { ...quiet, "GET /keystore": ok(UNPROVED) }));
    renderApp("/settings?tab=keystore");
    const theirs = within(await screen.findByRole("main"));
    expect(await theirs.findByText("The keystore's setup is not finished")).toBeInTheDocument();
    expect(theirs.queryByText(CODE)).not.toBeInTheDocument();
  });

  it("offers the security chip first where there is one, and the key file only with its warning accepted", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(SUPER, { ...quiet, "GET /keystore": ok({ ...NEW, tpmAvailable: true }), "POST /keystore/init": ok({ recoveryCode: CODE, version: 1 }) }),
    );
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByRole("radio", { name: /security chip/ })).toBeChecked();
    expect(main.queryByLabelText("Passphrase")).not.toBeInTheDocument();
    await user.click(main.getByRole("radio", { name: /^A key file on this server/ }));
    await user.click(main.getByRole("button", { name: "Set up the keystore" }));
    expect(main.getByText("Tick the box to choose the key file.")).toBeInTheDocument();
    expect(server.callsTo("POST /keystore/init")).toHaveLength(0);
    await user.click(main.getByRole("checkbox", { name: /copy of this server's disk/ }));
    await user.click(main.getByRole("button", { name: "Set up the keystore" }));
    expect(await main.findByText(CODE)).toBeInTheDocument();
    expect(server.call("POST /keystore/init").body).toEqual({ mode: "file", passphrase: "" });
  });

  it("makes six words for the passphrase, shows them once and sets them as the passphrase", async () => {
    const user = userEvent.setup();
    const words = "abacus-abdomen-abdominal-abide-abiding-ability";
    const server = installFakeApi(
      routes(SUPER, {
        ...quiet,
        "GET /keystore": ok(NEW),
        "POST /keystore/passphrase": ok({ passphrase: words }),
        "POST /keystore/init": ok({ recoveryCode: CODE, version: 1 }),
      }),
    );
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Generate six words for me" }));
    expect(await main.findByTestId("generated-passphrase")).toHaveTextContent(words);
    await user.click(main.getByRole("button", { name: "Set up the keystore" }));
    expect(await main.findByText(CODE)).toBeInTheDocument();
    expect(server.call("POST /keystore/init").body).toEqual({ mode: "passphrase", passphrase: words });
  });

  it("names the key versions a partial restore left out and the organizations it touches", async () => {
    installFakeApi(
      routes(SUPER, {
        ...quiet,
        "GET /keystore": ok({
          ...STATUS,
          versions: [STATUS.versions[1]!],
          lostVersions: [1],
          kekUsage: [{ version: 1, keys: 3, missing: true, orgs: ["Northwind Traders", "Contoso"] }],
        }),
      }),
    );
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("Key version v1 not restored")).toBeInTheDocument();
    expect(main.getByText(/Northwind Traders, Contoso/)).toBeInTheDocument();
    expect(main.getByText(/easyrmm-keystore restore --file/)).toBeInTheDocument();
  });

  it("says what the keystore refused when a setup fails", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(SUPER, {
        ...quiet,
        "GET /keystore": ok({ ...NEW, tpmAvailable: true }),
        "POST /keystore/init": fail(409, "keystore_refused", "No TPM at /dev/tpmrm0: use passphrase mode."),
      }),
    );
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Set up the keystore" }));
    expect(await main.findByText("No TPM at /dev/tpmrm0: use passphrase mode.")).toBeInTheDocument();
    expect(main.getByRole("button", { name: "Set up the keystore" })).toBeEnabled();
  });

  it("finishes a setup that was left before its end, with no code typed", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(PENDING), "GET /keystore/bundles/:version": ok({}) }));
    server.on("POST /keystore/confirm-recovery", () => {
      server.on("GET /keystore", ok(SAVED));
      return ok({ version: 1 });
    });
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("The keystore's setup is not finished")).toBeInTheDocument();
    expect(main.queryByLabelText("Recovery code")).not.toBeInTheDocument();
    const done = main.getByRole("button", { name: "Finish setting up" });
    expect(done).toBeDisabled();
    expect(main.getByText("Download the recovery bundle first.")).toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Download the recovery bundle (version 1)" }));
    await waitFor(() => expect(clicked).toHaveLength(1));
    await user.click(main.getByRole("checkbox", { name: /two different places/ }));
    await user.click(done);
    expect(await main.findByText("open")).toBeInTheDocument();
    expect(server.call("POST /keystore/confirm-recovery").body).toEqual({ version: 1 });
  });

  it("does not ask for the bundle again when the keystore says it was downloaded", async () => {
    const taken: KeystoreStatus = { ...PENDING, versions: [{ ...PENDING.versions[0]!, bundleTakenAt: "2026-11-30T20:59:34Z" }] };
    installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(taken) }));
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("Tick the box once it is saved.")).toBeInTheDocument();
    expect(main.getByRole("button", { name: "Finish setting up" })).toBeDisabled();
  });

  it("offers to check the recovery code later, and says so when it is wrong", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(SAVED) }));
    server.on("POST /keystore/verify-recovery", (req) => {
      if ((req.body as { code: string }).code !== CODE) {
        return fail(422, "validation_failed", "Some fields need attention.", { code: "The bundle does not open with this code." });
      }
      server.on("GET /keystore", ok(PROVED));
      return ok({ version: 1 });
    });
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText(/^saved /)).toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Check the recovery code (version 1)" }));
    const dialog = within(await screen.findByRole("dialog", { name: "Check the recovery code against version 1" }));
    await user.type(dialog.getByLabelText("Recovery code"), "WRONG-CODE");
    await user.click(dialog.getByRole("button", { name: "Check the code" }));
    expect(await dialog.findByText("The bundle does not open with this code.")).toBeInTheDocument();
    await user.clear(dialog.getByLabelText("Recovery code"));
    await user.type(dialog.getByLabelText("Recovery code"), CODE);
    await user.click(dialog.getByRole("button", { name: "Check the code" }));
    expect(await main.findByText(/^verified /)).toBeInTheDocument();
    expect(main.queryByRole("button", { name: "Check the recovery code (version 1)" })).not.toBeInTheDocument();
  });

  it("finishes a setup an earlier version left unfinished, with its code typed once", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(UNPROVED), "GET /keystore/bundles/:version": ok({}) }));
    server.on("POST /keystore/verify-recovery", (req) => {
      if ((req.body as { code: string }).code !== CODE) {
        return fail(422, "validation_failed", "Some fields need attention.", { code: "The bundle does not open with this code." });
      }
      server.on("GET /keystore", ok(PROVED));
      return ok({ version: 1 });
    });
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("The keystore's setup is not finished")).toBeInTheDocument();
    expect(main.queryByText(/at the host|easyrmm-keystore/)).not.toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Download the recovery bundle (version 1)" }));
    await waitFor(() => expect(clicked).toHaveLength(1));
    await user.type(main.getByLabelText("Recovery code"), "WRONG-CODE");
    await user.click(main.getByRole("button", { name: "Finish setting up" }));
    expect(await main.findByText("The bundle does not open with this code.")).toBeInTheDocument();
    await user.clear(main.getByLabelText("Recovery code"));
    await user.type(main.getByLabelText("Recovery code"), CODE);
    await user.click(main.getByRole("button", { name: "Finish setting up" }));
    expect(await main.findByText("open")).toBeInTheDocument();
    expect(server.call("POST /keystore/verify-recovery", 1).body).toEqual({ version: 1, code: CODE });
  });

  it("starts a setup over when the code was lost before its proof", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok({ ...UNPROVED, state: "sealed", detail: "sealed: waiting for its passphrase" }) }));
    server.on("POST /keystore/start-over", () => {
      server.on("GET /keystore", ok(NEW));
      return ok(NEW);
    });
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Start over" }));
    const dialog = within(await screen.findByRole("dialog", { name: "Start the keystore's setup over?" }));
    expect(dialog.getByText(/it has protected nothing and nothing is lost/)).toBeInTheDocument();
    await user.click(dialog.getByRole("button", { name: "Start over" }));
    expect(await main.findByRole("button", { name: "Set up the keystore" })).toBeInTheDocument();
    expect(server.callsTo("POST /keystore/start-over")).toHaveLength(1);
  });

  it("opens a passphrase keystore after a restart, and says a wrong passphrase under its field", async () => {
    const user = userEvent.setup();
    const SEALED: KeystoreStatus = { ...PROVED, state: "sealed", detail: "sealed: waiting for its passphrase", sealedSince: "2026-11-30T08:12:45Z" };
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(SEALED) }));
    server.on("POST /keystore/unseal", (req) => {
      if ((req.body as { passphrase: string }).passphrase !== PASS) {
        return fail(422, "validation_failed", "Some fields need attention.", { passphrase: "The passphrase does not open the keystore." });
      }
      server.on("GET /keystore", ok(PROVED));
      return ok(PROVED);
    });
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("The keystore is closed")).toBeInTheDocument();
    expect(main.queryByText(/at the host|easyrmm-keystore/)).not.toBeInTheDocument();
    await user.type(main.getByLabelText("Keystore passphrase"), "not the passphrase");
    await user.click(main.getByRole("button", { name: "Open the keystore" }));
    expect(await main.findByText("The passphrase does not open the keystore.")).toBeInTheDocument();
    await user.clear(main.getByLabelText("Keystore passphrase"));
    await user.type(main.getByLabelText("Keystore passphrase"), PASS);
    await user.click(main.getByRole("button", { name: "Open the keystore" }));
    expect(await main.findByText("open")).toBeInTheDocument();
  });

  it("makes a new key version and starts using it once its bundle is downloaded", async () => {
    const user = userEvent.setup();
    const v2: KeystoreStatus["versions"][number] = { version: 2, mode: "passphrase", state: "pending", open: true, createdAt: "2026-11-30T19:00:00Z", canConfirm: true };
    const TWO: KeystoreStatus = { ...PROVED, versions: [...PROVED.versions, v2] };
    const TAKEN: KeystoreStatus = { ...PROVED, versions: [...PROVED.versions, { ...v2, bundleTakenAt: "2026-11-30T19:01:00Z" }] };
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(PROVED), "POST /keystore/confirm-recovery": ok({ version: 2 }) }));
    server.on("POST /keystore/versions", () => {
      server.on("GET /keystore", ok(TWO));
      return ok({ version: 2 });
    });
    server.on("GET /keystore/bundles/:version", () => {
      server.on("GET /keystore", ok(TAKEN));
      return ok({});
    });
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Make a new key version" }));
    await user.click(within(await screen.findByRole("dialog", { name: "Make a new key version?" })).getByRole("button", { name: "Make the version" }));
    // Its bundle first: the keystore says when it was downloaded.
    expect(await main.findByRole("button", { name: "Start using version 2" })).toBeDisabled();
    expect(main.getByText("Download its bundle first.")).toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Download the recovery bundle (version 2)" }));
    await waitFor(() => expect(main.getByRole("button", { name: "Start using version 2" })).toBeEnabled());
    await user.click(main.getByRole("button", { name: "Start using version 2" }));
    await waitFor(() => expect(server.callsTo("POST /keystore/confirm-recovery")).toHaveLength(1));
    expect(server.call("POST /keystore/confirm-recovery").body).toEqual({ version: 2 });
  });

  it("destroys an old key version with the recovery code, once nothing needs it", async () => {
    const user = userEvent.setup();
    const v2: KeystoreStatus["versions"][number] = { version: 2, mode: "passphrase", state: "active", open: true, createdAt: "2026-10-01T19:00:00Z", recoveryVerifiedAt: "2026-10-01T19:00:00Z" };
    const TWO: KeystoreStatus = {
      ...PROVED,
      primary: 2,
      versions: [PROVED.versions[0]!, v2],
      kekUsage: [{ version: 2, keys: 3 }],
      kekRetention: [{ version: 1, keys: 0, supersededAt: "2026-10-01T19:00:00Z", destroyableAfter: "2026-10-31T19:00:00Z", destroyable: true }],
    };
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(TWO) }));
    server.on("POST /keystore/versions/:version/destroy", (req) =>
      (req.body as { code: string }).code === CODE ? ok({ version: 1 }) : fail(422, "validation_failed", "Some fields need attention.", { code: "The recovery code does not open this version." }),
    );
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Destroy version 1" }));
    const dialog = within(await screen.findByRole("dialog", { name: "Destroy key version 1?" }));
    await user.type(dialog.getByLabelText("Recovery code"), "not the code");
    await user.click(dialog.getByRole("button", { name: "Destroy version 1" }));
    expect(await dialog.findByText("The recovery code does not open this version.")).toBeInTheDocument();
    await user.clear(dialog.getByLabelText("Recovery code"));
    await user.type(dialog.getByLabelText("Recovery code"), CODE);
    await user.click(dialog.getByRole("button", { name: "Destroy version 1" }));
    await waitFor(() => expect(server.callsTo("POST /keystore/versions/:version/destroy")).toHaveLength(2));
    expect(server.callsTo("POST /keystore/versions/:version/destroy")[1]!.params.version).toBe("1");
  });

  it("does not offer to destroy a key version that keys still use or that is still kept", async () => {
    const v2: KeystoreStatus["versions"][number] = { version: 2, mode: "passphrase", state: "active", open: true, createdAt: "2026-10-01T19:00:00Z", recoveryVerifiedAt: "2026-10-01T19:00:00Z" };
    const base: KeystoreStatus = { ...PROVED, primary: 2, versions: [PROVED.versions[0]!, v2], kekUsage: [{ version: 1, keys: 2 }] };
    const used = { ...base, kekRetention: [{ version: 1, keys: 2, destroyable: false }] };
    installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(used) }));
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByRole("button", { name: "Destroy version 1" })).toBeDisabled();
    expect(main.getByText("2 organization keys are still wrapped by it.")).toBeInTheDocument();
  });

  it("makes the recovery file later, from the code typed and checked", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(PROVED), "GET /keystore/recovery-file": ok(EXPORT) }));
    server.on("POST /keystore/verify-recovery", (req) =>
      (req.body as { code: string }).code === CODE
        ? ok({ version: 1 })
        : fail(422, "validation_failed", "Some fields need attention.", { code: "The bundle does not open with this code." }),
    );
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Download the recovery file" }));
    const dialog = within(await screen.findByRole("dialog", { name: "Download the recovery file" }));
    // A code the keystore does not know makes no file.
    await user.type(dialog.getByLabelText("Recovery code"), "WRONG-CODE");
    await user.click(dialog.getByRole("button", { name: "Check the code and download" }));
    expect(await dialog.findByText("The bundle does not open with this code.")).toBeInTheDocument();
    expect(saved).toHaveLength(0);
    await user.clear(dialog.getByLabelText("Recovery code"));
    await user.type(dialog.getByLabelText("Recovery code"), CODE);
    await user.click(dialog.getByRole("button", { name: "Check the code and download" }));
    await waitFor(() => expect(clicked).toHaveLength(1));
    expect(JSON.parse(await textOf(saved[0]!))).toMatchObject({ ...EXPORT, recoveryCode: CODE });
    expect(server.call("POST /keystore/verify-recovery", 1).body).toEqual({ version: 1, code: CODE });
  });

  it("restores a keystore on a new server from its recovery file", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(NEW) }));
    server.on("POST /keystore/restore", () => {
      server.on("GET /keystore", ok(PROVED));
      return ok(PROVED);
    });
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Restore from a recovery file" }));
    await user.click(main.getByRole("radio", { name: /^A key file on this server/ }));
    await user.click(main.getByRole("checkbox", { name: /copy of this server's disk/ }));
    // Not without the file, and not with something that is not one.
    await user.click(main.getByRole("button", { name: "Restore the keystore" }));
    expect(main.getByText("Choose the recovery file.")).toBeInTheDocument();
    await user.upload(main.getByLabelText("Recovery file"), new File(['{"format":"a-photo"}'], "photo.json", { type: "application/json" }));
    expect(await main.findByText("That is not a keystore recovery file.")).toBeInTheDocument();
    expect(server.callsTo("POST /keystore/restore")).toHaveLength(0);
    // The one file carries its code: none is asked for, and it is sent beside the file, not in it.
    const kit = { ...EXPORT, notice: "kept offline", server: "rmm.example.test", madeAt: "2026-11-30T23:00:00Z", recoveryCode: CODE };
    await user.upload(
      main.getByLabelText("Recovery file"),
      new File([JSON.stringify(kit)], "easyrmm-keystore-recovery-2026-11-30.json", { type: "application/json" }),
    );
    expect(await main.findByText(/1 key version, with its recovery code\./)).toBeInTheDocument();
    expect(main.queryByLabelText("Recovery code")).not.toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Restore the keystore" }));
    expect(await main.findByText("open")).toBeInTheDocument();
    const sent = server.call("POST /keystore/restore").body as { mode: string; passphrase: string; code: string; file: Record<string, unknown> };
    expect(sent).toMatchObject({ mode: "file", passphrase: "", code: CODE });
    expect(sent.file).toMatchObject(EXPORT);
    expect(sent.file).not.toHaveProperty("recoveryCode");
  });

  it("brings lost versions back into the open keystore from a recovery file and the code", async () => {
    const user = userEvent.setup();
    const LOST: KeystoreStatus = { ...PROVED, consoleSetup: true, lostVersions: [2], kekUsage: [{ version: 2, keys: 1, missing: true, orgs: ["Contoso"] }] };
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(LOST) }));
    server.on("POST /keystore/restore-lost", () => {
      server.on("GET /keystore", ok(PROVED));
      return ok(PROVED);
    });
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("Key version v2 not restored")).toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Restore lost versions…" }));
    await user.click(main.getByRole("button", { name: "Restore the lost versions" }));
    expect(main.getByText("Choose the recovery file.")).toBeInTheDocument();
    await user.upload(main.getByLabelText("Recovery file"), new File([JSON.stringify(EXPORT)], "recovery.json", { type: "application/json" }));
    await user.click(main.getByRole("button", { name: "Restore the lost versions" }));
    expect(main.getByText("Enter the recovery code.")).toBeInTheDocument();
    expect(server.callsTo("POST /keystore/restore-lost")).toHaveLength(0);
    await user.type(main.getByLabelText("Recovery code"), CODE);
    await user.click(main.getByRole("button", { name: "Restore the lost versions" }));
    await waitFor(() => expect(server.callsTo("POST /keystore/restore-lost")).toHaveLength(1));
    expect(server.call("POST /keystore/restore-lost").body).toMatchObject({ code: CODE, file: EXPORT });
    await waitFor(() => expect(main.queryByText("Key version v2 not restored")).not.toBeInTheDocument());
  });

  it("restores from one bundle and the code typed, where the file has no code in it", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(NEW), "POST /keystore/restore": ok(PROVED) }));
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Restore from a recovery file" }));
    await user.upload(
      main.getByLabelText("Recovery file"),
      new File([JSON.stringify(EXPORT.bundles[0])], "easyrmm-keystore-kek-v1.bundle", { type: "application/octet-stream" }),
    );
    expect(await main.findByText(/1 key version, without a recovery code\./)).toBeInTheDocument();
    await user.click(main.getByRole("radio", { name: /^A key file on this server/ }));
    await user.click(main.getByRole("checkbox", { name: /copy of this server's disk/ }));
    await user.click(main.getByRole("button", { name: "Restore the keystore" }));
    expect(main.getByText("Enter the recovery code.")).toBeInTheDocument();
    await user.type(main.getByLabelText("Recovery code"), CODE);
    await user.click(main.getByRole("button", { name: "Restore the keystore" }));
    await waitFor(() => expect(server.callsTo("POST /keystore/restore")).toHaveLength(1));
    expect(server.call("POST /keystore/restore").body).toEqual({ mode: "file", passphrase: "", code: CODE, file: EXPORT.bundles[0] });
  });

  it("opens a keystore whose passphrase is lost, with the recovery code and a new passphrase", async () => {
    const user = userEvent.setup();
    const SEALED: KeystoreStatus = { ...PROVED, state: "sealed", detail: "sealed: waiting for its passphrase" };
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(SEALED) }));
    server.on("POST /keystore/restore", (req) => {
      if ((req.body as { code: string }).code !== CODE) return fail(409, "keystore_denied", "That recovery code is not this keystore's.");
      server.on("GET /keystore", ok(PROVED));
      return ok(PROVED);
    });
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    // Asked for, given up, asked for again.
    await user.click(await main.findByRole("button", { name: "Restore with the recovery code" }));
    await user.click(main.getByRole("button", { name: "Cancel" }));
    expect(main.getByText("The keystore is closed")).toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Restore with the recovery code" }));
    // Its own bundles serve: no file is needed, only the code and a new passphrase.
    expect(main.getByText(/Not needed if you have the recovery code/)).toBeInTheDocument();
    await user.type(main.getByLabelText("Passphrase"), PASS);
    await user.type(main.getByLabelText("Passphrase again"), PASS);
    await user.click(main.getByRole("button", { name: "Restore the keystore" }));
    expect(main.getByText("Enter the recovery code.")).toBeInTheDocument();
    await user.type(main.getByLabelText("Recovery code"), "WRONG-CODE");
    await user.click(main.getByRole("button", { name: "Restore the keystore" }));
    expect(await main.findByText("That recovery code is not this keystore's.")).toBeInTheDocument();
    await user.clear(main.getByLabelText("Recovery code"));
    await user.type(main.getByLabelText("Recovery code"), CODE);
    await user.click(main.getByRole("button", { name: "Restore the keystore" }));
    expect(await main.findByText("open")).toBeInTheDocument();
    expect(server.call("POST /keystore/restore", 1).body).toEqual({ mode: "passphrase", passphrase: PASS, code: CODE });
  });

  it("offers a restore where the security chip no longer opens the keystore", async () => {
    const stuck: KeystoreStatus = {
      ...PROVED,
      mode: "tpm",
      state: "sealed",
      tpmAvailable: true,
      detail: "TPM policy changed: restore from the recovery bundle",
      versions: [{ ...PROVED.versions[0]!, mode: "tpm", open: false }],
    };
    installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(stuck) }));
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText(/cannot open its key on this server/)).toBeInTheDocument();
    expect(main.getByRole("button", { name: "Restore with the recovery code" })).toBeInTheDocument();
    // A keystore that cannot open makes no new key version.
    expect(main.queryByRole("button", { name: "Make a new key version" })).not.toBeInTheDocument();
  });

  it("says so where the server keeps the setup at the host", async () => {
    installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok({ ...NEW, consoleSetup: false }) }));
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("This server keeps the keystore's setup at the host")).toBeInTheDocument();
    expect(main.queryByRole("button", { name: "Set up the keystore" })).not.toBeInTheDocument();
  });
});

describe("an organization's Recovery keys tab", () => {
  it("shows the escrow key and rotates it after a confirmation", async () => {
    const user = userEvent.setup();
    const key = { version: 1, kekVersion: 2, createdAt: "2026-11-01T10:00:00Z", retired: 0, toMove: 0 };
    const server = installFakeApi(
      routes(ORG_ADMIN, {
        "GET /organizations/:id/keystore-settings": ok({ twoPerson: false, luksEscrow: false, approvers: 1, key } satisfies KeystoreOrgSettings),
        "POST /organizations/:id/keystore/rotate-key": ok({ twoPerson: false, luksEscrow: false, approvers: 1, key: { ...key, version: 2, retired: 1, toMove: 4 } }),
      }),
    );
    renderApp("/organizations/o1?tab=recovery-keys");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("keystore key v2")).toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Rotate the escrow key" }));
    const dialog = await screen.findByRole("dialog", { name: "Rotate the escrow key?" });
    expect(server.callsTo("POST /organizations/:id/keystore/rotate-key")).toHaveLength(0);
    await user.click(within(dialog).getByRole("button", { name: "Rotate" }));
    await waitFor(() => expect(server.call("POST /organizations/:id/keystore/rotate-key").path).toBe("/organizations/o1/keystore/rotate-key"));
  });

  it("destroys a retired escrow key once it may be, and says why not before", async () => {
    const user = userEvent.setup();
    const key = {
      version: 3, kekVersion: 2, createdAt: "2026-11-01T10:00:00Z", retired: 2, toMove: 0,
      retiredKeys: [
        { id: "k1", version: 1, records: 0, drainedAt: "2026-09-01T10:00:00Z", destroyableAfter: "2026-10-01T10:00:00Z", destroyable: true },
        { id: "k2", version: 2, records: 0, drainedAt: "2026-11-20T10:00:00Z", destroyableAfter: "2026-12-20T10:00:00Z", destroyable: false },
      ],
    };
    const after = { ...key, retired: 1, retiredKeys: [key.retiredKeys[1]!] };
    const server = installFakeApi(
      routes(ORG_ADMIN, {
        "GET /organizations/:id/keystore-settings": ok({ twoPerson: false, luksEscrow: false, approvers: 1, key } satisfies KeystoreOrgSettings),
        "POST /organizations/:id/keystore/retired-keys/:keyId/destroy": ok({ twoPerson: false, luksEscrow: false, approvers: 1, key: after }),
      }),
    );
    renderApp("/organizations/o1?tab=recovery-keys");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByRole("button", { name: "Destroy old key v2" })).toBeDisabled();
    expect(main.getByText(/Kept until .*in case a backup needs it/)).toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Destroy old key v1" }));
    const dialog = await screen.findByRole("dialog", { name: "Destroy old escrow key v1?" });
    expect(server.callsTo("POST /organizations/:id/keystore/retired-keys/:keyId/destroy")).toHaveLength(0);
    await user.click(within(dialog).getByRole("button", { name: "Destroy key" }));
    await waitFor(() => expect(server.call("POST /organizations/:id/keystore/retired-keys/:keyId/destroy").path).toBe("/organizations/o1/keystore/retired-keys/k1/destroy"));
  });

  it("says the key is made at the first escrow when there is none yet", async () => {
    installFakeApi(routes(ORG_ADMIN));
    renderApp("/organizations/o1?tab=recovery-keys");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText(/The key is made when the first device here escrows a key/)).toBeInTheDocument();
    expect(main.queryByRole("button", { name: "Rotate the escrow key" })).not.toBeInTheDocument();
  });

  it("shows only this organization's reads and alerts", async () => {
    installFakeApi(routes(ORG_ADMIN));
    renderApp("/organizations/o1?tab=recovery-keys");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("Disk would not boot after a BIOS update")).toBeInTheDocument();
    expect(main.getByText("boss@example.test")).toBeInTheDocument();
    expect(main.queryByText("Belongs to another organization")).not.toBeInTheDocument();
    expect(main.getByText("A recovery key conflicts with the verified one")).toBeInTheDocument();
    expect(main.queryByText("Another organization's.")).not.toBeInTheDocument();
    expect(main.queryByText("The keystore's key is in a file")).not.toBeInTheDocument();
  });

  it("has the two-person switch off and recommends it, then turns it on", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(ORG_ADMIN, {
        "GET /organizations/:id/keystore-settings": ok({ twoPerson: false, luksEscrow: false, approvers: 2 }),
        "PUT /organizations/:id/keystore-settings": ok({ twoPerson: true, luksEscrow: false, approvers: 2 }),
      }),
    );
    renderApp("/organizations/o1?tab=recovery-keys");
    const main = within(await screen.findByRole("main"));
    const sw = await main.findByRole("checkbox", { name: /Ask a second person to approve each read/ });
    expect(sw).not.toBeChecked();
    expect(main.getByText(/We recommend turning it on/)).toBeInTheDocument();
    await user.click(sw);
    const call = server.call("PUT /organizations/:id/keystore-settings");
    expect(call.path).toBe("/organizations/o1/keystore-settings");
    expect(call.body).toEqual({ twoPerson: true });
  });

  it("has the LUKS escrow switch off, says what it does, and turns it on", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(ORG_ADMIN, {
        "PUT /organizations/:id/keystore-settings": ok({ twoPerson: false, luksEscrow: true, approvers: 1 }),
      }),
    );
    renderApp("/organizations/o1?tab=recovery-keys");
    const main = within(await screen.findByRole("main"));
    const sw = await main.findByRole("checkbox", { name: /Escrow the keys of encrypted Linux volumes/ });
    expect(sw).not.toBeChecked();
    expect(main.getByText(/add a key slot to each encrypted Linux volume it can unlock by itself/)).toBeInTheDocument();
    await user.click(sw);
    expect(server.call("PUT /organizations/:id/keystore-settings").body).toEqual({ luksEscrow: true });
  });

  it("explains a refusal to turn it on without two approvers", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(ORG_ADMIN, {
        "PUT /organizations/:id/keystore-settings": fail(409, "need_approvers", "Give the Recovery Key Approver add-on to at least two people in this organization first."),
      }),
    );
    renderApp("/organizations/o1?tab=recovery-keys");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("checkbox", { name: /Ask a second person/ }));
    expect(await main.findByText(/at least two people in this organization/)).toBeInTheDocument();
  });

  it("is hidden from someone who cannot manage the organization", async () => {
    installFakeApi(routes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] })));
    renderApp("/organizations/o1?tab=recovery-keys");
    await screen.findByRole("main");
    expect(screen.queryByRole("tab", { name: "Recovery keys" })).not.toBeInTheDocument();
    expect(screen.queryByText("Ask a second person to approve each read")).not.toBeInTheDocument();
  });
});

// After a restore every escrowed key is opened again; the console says which are fine and which must be escrowed
// again, and asks the devices (ADR-0081, amended 2026-12-03).
describe("Settings > Keystore, recovery keys after a restore", () => {
  const OPEN: KeystoreStatus = {
    state: "unsealed",
    mode: "passphrase",
    primary: 1,
    recoveryVerified: true,
    tpmAvailable: true,
    consoleSetup: true,
    versions: [{ version: 1, mode: "passphrase", state: "active", open: true, createdAt: "2026-11-30T18:00:00Z", recoveryVerifiedAt: "2026-11-30T18:00:00Z" }],
  };
  const quiet = { "GET /keystore/alerts": ok({ alerts: [] }) };
  const REPORT: EscrowCheckReport = {
    run: { startedAt: "2026-12-03T10:00:00Z", startedBy: "root@example.com", reason: "restore", finishedAt: "2026-12-03T10:01:00Z" },
    fine: 3,
    checking: 0,
    again: 1,
    waiting: 0,
    lost: 1,
    missing: 1,
    truncated: false,
    devices: [
      {
        deviceId: "d1",
        device: "pc1",
        organizationId: "o1",
        organization: "Northwind Traders",
        fine: 1,
        protectors: [{ volume: "C:", protector: "{AAAAAAAA-0000-0000-0000-000000000001}", kind: "bitlocker", result: "again" }],
      },
      {
        deviceId: "d2",
        device: "pc2",
        organizationId: "o2",
        organization: "Globex",
        fine: 0,
        protectors: [{ volume: "D:", protector: "{BBBBBBBB-0000-0000-0000-000000000001}", kind: "bitlocker", result: "lost" }],
      },
      {
        deviceId: "d4",
        device: "pc4",
        organizationId: "o1",
        organization: "Northwind Traders",
        fine: 0,
        protectors: [{ volume: "root", protector: "", kind: "luks", result: "missing" }],
      },
      { deviceId: "d3", device: "pc3", organizationId: "o1", organization: "Northwind Traders", fine: 2, protectors: [] },
    ],
  };

  it("says which keys are fine and which must be escrowed again, and asks the devices to send them", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(SUPER, { ...quiet, "GET /keystore": ok(OPEN), "GET /keystore/escrow-check": ok(REPORT), "POST /keystore/escrow-check/escrow-again": ok({ records: 1 }) }),
    );
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("3 keys are fine")).toBeInTheDocument();
    expect(main.getByText("1 to escrow again")).toBeInTheDocument();
    expect(main.getByText("1 cannot be opened")).toBeInTheDocument();
    // A volume with nothing kept for it is flagged; a LUKS volume has no key ID to name, and there is nothing to ask for.
    expect(main.getByText("1 not escrowed")).toBeInTheDocument();
    expect(main.getByText("Linux volume root")).toBeInTheDocument();
    expect(main.queryByRole("button", { name: "Ask pc4 to escrow again" })).not.toBeInTheDocument();
    // Only devices with something wrong are listed, with the reason; a lost key gets no button.
    expect(main.getByRole("link", { name: "pc1" })).toHaveAttribute("href", "/devices/d1");
    expect(main.queryByRole("link", { name: "pc3" })).not.toBeInTheDocument();
    expect(main.getByText("escrow it again")).toBeInTheDocument();
    expect(main.queryByRole("button", { name: "Ask pc2 to escrow again" })).not.toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Ask pc1 to escrow again" }));
    await waitFor(() => expect(server.callsTo("POST /keystore/escrow-check/escrow-again")).toHaveLength(1));
    expect(server.call("POST /keystore/escrow-check/escrow-again").body).toEqual({ deviceId: "d1" });
    expect(await main.findByText(/1 key will be sent again/)).toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Ask every device to escrow again (1)" }));
    await waitFor(() => expect(server.callsTo("POST /keystore/escrow-check/escrow-again")).toHaveLength(2));
    expect(server.call("POST /keystore/escrow-check/escrow-again", 1).body).toEqual({});
  });

  it("checks every key again on request, and says so before any check", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(OPEN), "POST /keystore/escrow-check": ok({ records: 4 }) }));
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText(/have not been checked again/)).toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Check every recovery key again" }));
    await waitFor(() => expect(server.callsTo("POST /keystore/escrow-check")).toHaveLength(1));
  });

  it("does not offer the check while the keystore is sealed", async () => {
    installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok({ ...OPEN, state: "sealed" }) }));
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("The keystore must be open to check the keys.")).toBeInTheDocument();
    expect(main.getByRole("button", { name: "Check every recovery key again" })).toBeDisabled();
  });
});

// The protection is changed from the console, on an open keystore, with no restore (ADR-0081, amended 2026-12-03).
describe("Settings > Keystore, change the protection", () => {
  const PASS = "a long enough passphrase";
  const NEWPASS = "another long enough passphrase";
  const OPEN: KeystoreStatus = {
    state: "unsealed",
    mode: "passphrase",
    primary: 1,
    recoveryVerified: true,
    tpmAvailable: true,
    consoleSetup: true,
    versions: [{ version: 1, mode: "passphrase", state: "active", open: true, createdAt: "2026-11-30T18:00:00Z", recoveryVerifiedAt: "2026-11-30T18:00:00Z" }],
  };
  const quiet = { "GET /keystore/alerts": ok({ alerts: [] }) };

  it("moves a passphrase keystore to the security chip, with the current passphrase", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(OPEN), "POST /keystore/change-protection": ok({ ...OPEN, mode: "tpm" }) }));
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Change how the key is protected" }));
    // The current passphrase is asked for first.
    await user.click(main.getByRole("button", { name: "Change the protection" }));
    expect(await main.findByText("Enter the passphrase the keystore has now.")).toBeInTheDocument();
    expect(server.callsTo("POST /keystore/change-protection")).toHaveLength(0);
    await user.type(main.getByLabelText("Current passphrase"), PASS);
    await user.click(main.getByRole("radio", { name: /security chip/ }));
    await user.click(main.getByRole("button", { name: "Change the protection" }));
    await waitFor(() => expect(server.callsTo("POST /keystore/change-protection")).toHaveLength(1));
    expect(server.call("POST /keystore/change-protection").body).toEqual({ mode: "tpm", passphrase: "", current: PASS });
  });

  it("sets a new passphrase and shows a wrong current one as that field's problem", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok(OPEN) }));
    server.on("POST /keystore/change-protection", (req) =>
      (req.body as { current: string }).current === PASS
        ? ok(OPEN)
        : fail(422, "validation_failed", "Some fields need attention.", { current: "The current passphrase is not the keystore's." }),
    );
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Change how the key is protected" }));
    await user.type(main.getByLabelText("Current passphrase"), "wrong passphrase here");
    await user.click(main.getByRole("radio", { name: /A passphrase/ }));
    await user.type(main.getByLabelText("Passphrase"), NEWPASS);
    await user.type(main.getByLabelText("Passphrase again"), NEWPASS);
    await user.click(main.getByRole("button", { name: "Change the protection" }));
    expect(await main.findByText("The current passphrase is not the keystore's.")).toBeInTheDocument();
    await user.clear(main.getByLabelText("Current passphrase"));
    await user.type(main.getByLabelText("Current passphrase"), PASS);
    await user.click(main.getByRole("button", { name: "Change the protection" }));
    await waitFor(() => expect(server.callsTo("POST /keystore/change-protection")).toHaveLength(2));
    expect(server.call("POST /keystore/change-protection", 1).body).toEqual({ mode: "passphrase", passphrase: NEWPASS, current: PASS });
  });

  it("asks a key file keystore for nothing but the new choice, and refuses the same protection", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, { ...quiet, "GET /keystore": ok({ ...OPEN, mode: "file" }), "POST /keystore/change-protection": ok(OPEN) }));
    renderApp("/settings?tab=keystore");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Change how the key is protected" }));
    expect(main.queryByLabelText("Current passphrase")).not.toBeInTheDocument();
    await user.click(main.getByRole("radio", { name: /key file/ }));
    await user.click(main.getByRole("checkbox"));
    await user.click(main.getByRole("button", { name: "Change the protection" }));
    expect(await main.findByText("The key is protected that way already.")).toBeInTheDocument();
    expect(server.callsTo("POST /keystore/change-protection")).toHaveLength(0);
  });
});
