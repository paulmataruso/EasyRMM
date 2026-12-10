// A stand-in for the parts of the EasyRMM API the Hyper-V console pages call, answered in the browser (page.route), so these
// specs need no server. Requests nobody answers get a 404 in the API's error shape and are listed in `unanswered`.

import type { BrowserContext, Page, Route } from "@playwright/test";

export const DEVICE_ID = "00000000-0000-4000-8000-0000000000d1";
export const VM_RUNNING = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
export const VM_OFF = "b1ff204a-031a-4097-8b66-7d5b4533771d";
export const VM_PAUSED = "5a1c0d2e-7f3b-4c8e-9d61-2b4f8a0c9e17";

export interface Call {
  method: string;
  path: string;
  query: URLSearchParams;
  body: unknown;
}

export type Reply = { status?: number; body?: unknown; contentType?: string; raw?: string; headers?: Record<string, string> };
export type Handler = (call: Call) => Reply | Promise<Reply>;

export const ok = (body: unknown): Reply => ({ status: 200, body });
export const fail = (status: number, code: string, message: string): Reply => ({ status, body: { error: { code, message } } });

const PERMISSIONS = [
  "org.view", "site.view", "device.view", "device.remote_desktop", "hyperv.view", "hyperv.operate", "hyperv.manage", "hyperv.console",
];

export function session(permissions: string[] = PERMISSIONS) {
  return {
    state: "active",
    user: { id: "u-alex", email: "alex@example.com", displayName: "Alex Rivera", status: "active", mfaEnabled: true, totp: true, securityKeys: 0 },
    csrfToken: "csrf-e2e",
    expiresAt: "2030-01-01T00:00:00Z",
    permissions,
    globalPermissions: permissions,
    isSuperAdmin: false,
    features: { remoteAccess: false },
  };
}

/** The routes every page needs to be signed in. Specs add their own with `api.on`. */
export class FakeApi {
  readonly calls: Call[] = [];
  readonly unanswered: string[] = [];
  private readonly handlers: { method: string; pattern: RegExp; names: string[]; handler: Handler }[] = [];

  constructor(permissions?: string[]) {
    this.on("GET /setup", () => ok({ required: false, passwordMinLength: 12 }));
    this.on("GET /auth/session", () => ok(session(permissions)));
    this.on("GET /auth/options", () => ok({ passwordResetAvailable: false, mfaRequired: true, passwordMinLength: 12, webauthn: { available: false, reason: "" } }));
    this.on("GET /auth/sso", () => ok({ providers: [] }));
  }

  on(key: string, handler: Handler | Reply): this {
    const [method = "", path = ""] = key.split(" ");
    const names: string[] = [];
    const source = path.replace(/:([a-zA-Z]+)/g, (_, n: string) => {
      names.push(n);
      return "([^/]+)";
    });
    this.handlers.unshift({ method, pattern: new RegExp(`^${source}$`), names, handler: typeof handler === "function" ? handler : () => handler });
    return this;
  }

  callsTo(key: string): Call[] {
    const [method = "", path = ""] = key.split(" ");
    const re = new RegExp(`^${path.replace(/:([a-zA-Z]+)/g, "[^/]+")}$`);
    return this.calls.filter((c) => c.method === method && re.test(c.path));
  }

  /** A page, or a context when the spec opens windows (a popup is another page, and a page's routes do not reach it). */
  async install(page: Page | BrowserContext): Promise<void> {
    await page.route("**/api/v1/**", async (route: Route) => {
      const req = route.request();
      const url = new URL(req.url());
      const path = url.pathname.replace(/^\/api\/v1/, "");
      let body: unknown = undefined;
      const raw = req.postData();
      if (raw) {
        try {
          body = JSON.parse(raw);
        } catch {
          body = raw;
        }
      }
      const call: Call = { method: req.method(), path, query: url.searchParams, body };
      this.calls.push(call);
      const h = this.handlers.find((x) => x.method === call.method && x.pattern.test(path));
      const reply = h ? await h.handler(call) : (this.unanswered.push(`${call.method} ${path}`), fail(404, "not_found", "Not found."));
      if (reply.raw !== undefined) {
        await route.fulfill({ status: reply.status ?? 200, contentType: reply.contentType ?? "application/octet-stream", body: reply.raw, headers: reply.headers });
        return;
      }
      if (reply.status === 204) {
        await route.fulfill({ status: 204 });
        return;
      }
      await route.fulfill({ status: reply.status ?? 200, contentType: "application/json", body: JSON.stringify(reply.body ?? {}) });
    });
  }
}
