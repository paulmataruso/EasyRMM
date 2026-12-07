// The viewer draws a real frame (ADR-0104, WP-A5): the production viewer page in Chromium connects to the real server relay
// through the web preview's proxy, the relay signs in to a real RDP server (xrdp) through the real guacd 1.6.0 container and a
// stand-in agent tunnel, and the page paints the server's screen on its canvas. scripts/e2e/hyperv-console.sh starts all of it
// and leaves its marker in e2e-hyperv/.harness (the spec asks for a session by writing `want` there); without the marker this spec skips.
//
// Everything but the relay's own stream is answered by the spec (FakeApi): the page needs a signed-in session to render.

import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { expect, test } from "@playwright/test";
import { DEVICE_ID, FakeApi } from "./fakeApi";

const dir = fileURLToPath(new URL(".harness/", import.meta.url));
const file = `${dir}session.json`;

test.skip(!existsSync(`${dir}ready`), "scripts/e2e/hyperv-console.sh is not running a relay to view");

test("paints the screen of a real RDP server through the real relay and guacd", async ({ page }) => {
  // A session's ticket lives 30 seconds, so the relay opens its session when asked, right before the page loads.
  writeFileSync(`${dir}want`, "");
  await expect.poll(() => existsSync(file), { timeout: 30_000 }).toBe(true);
  const s = JSON.parse(readFileSync(file, "utf8")) as { sessionId: string; streamPath: string; ticket: string; endsAt: string; vmId: string };
  const api = new FakeApi();
  await api.install(page);
  const sockets: string[] = [];
  page.on("websocket", (ws) => sockets.push(ws.url().replace(/ticket=[^&]+/, "ticket=…")));

  const q = new URLSearchParams({ stream: s.streamPath, kind: "guest_rdp", device: DEVICE_ID, vmId: s.vmId, vm: "xrdp-guest", host: "EASYRMM-HV", account: "ubuntu", endsAt: s.endsAt });
  const t0 = Date.now();
  await page.goto(`/hyperv/sessions/${s.sessionId}?${q.toString()}#ticket=${encodeURIComponent(s.ticket)}`);

  // While it opens the page says so.
  await expect(page.getByText(/Connecting through the host/)).toBeVisible();
  // Then the header says it is connected, and the display is a canvas with something drawn on it.
  await expect(page.getByRole("heading", { name: /Connected to/ })).toBeVisible({ timeout: 45_000 });
  const connectedAfter = Date.now() - t0;
  const canvas = page.locator("canvas").first();
  await expect(canvas).toBeVisible();

  // "A real frame": the canvases of the display have pixels that are not one flat colour, read back from the browser.
  await expect
    .poll(
      async () =>
        page.evaluate(() => {
          const kinds = new Set<string>();
          let drawn = 0;
          for (const c of Array.from(document.querySelectorAll("canvas"))) {
            if (c.width < 2 || c.height < 2) continue;
            const ctx = c.getContext("2d");
            if (!ctx) continue;
            const w = Math.min(c.width, 64);
            const h = Math.min(c.height, 64);
            for (const [x, y] of [[0, 0], [Math.floor(c.width / 2) - Math.floor(w / 2), Math.floor(c.height / 2) - Math.floor(h / 2)], [c.width - w, c.height - h]] as const) {
              const d = ctx.getImageData(Math.max(0, x), Math.max(0, y), w, h).data;
              for (let i = 0; i < d.length; i += 4) {
                if (d[i + 3] === 0) continue;
                kinds.add(`${d[i]},${d[i + 1]},${d[i + 2]}`);
                drawn++;
              }
            }
          }
          return drawn > 0 ? kinds.size : 0;
        }),
      { message: "the display canvas has more than one colour drawn on it", timeout: 40_000, intervals: [500] },
    )
    .toBeGreaterThan(1);

  // Nothing but the stream's path left the page for the relay, and the ticket was removed from the address.
  expect(sockets).toHaveLength(1);
  expect(sockets[0]).toContain(`/api/v1/hyperv/relay/${s.sessionId}/stream`);
  expect(page.url()).not.toContain("ticket");
  test.info().annotations.push({ type: "timing", description: `the viewer showed "Connected" ${connectedAfter} ms after the page opened` });
});
