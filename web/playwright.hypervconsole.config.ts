import { defineConfig, devices } from "@playwright/test";

// Browser tests of the Hyper-V console and guest remote desktop (ADR-0104, WP-A5), in a real Chromium against the production
// build of the console served by `vite preview` (vite.hypervconsole.config.ts).
//
//   hyperv-dialogs.spec.ts   the VM menu, the dialogs and the take-over warning. No server runs: the spec answers the API.
//   hyperv-console.spec.ts   the viewer draws a real frame. It needs a real relay, guacd and an RDP server, which
//                            scripts/e2e/hyperv-console.sh starts (and removes); without its session file the spec skips.
//
// Run both with `scripts/e2e/hyperv-console.sh`, or the first alone with `npx playwright test -c playwright.hypervconsole.config.ts`
// after `npm run build`.
const webPort = Number(process.env.EASYRMM_E2E_WEB_PORT ?? 4174);

export default defineConfig({
  testDir: "./e2e-hyperv",
  outputDir: "./e2e-hyperv/.results",
  fullyParallel: false,
  workers: 1,
  retries: 0,
  timeout: 90_000,
  expect: { timeout: 15_000 },
  reporter: "list",
  use: {
    baseURL: `http://127.0.0.1:${webPort}`,
    trace: "retain-on-failure",
    screenshot: "only-on-failure",
    ...devices["Desktop Chrome"],
    launchOptions: process.env.CHROME_PATH ? { executablePath: process.env.CHROME_PATH } : {},
  },
  webServer: {
    command: `npx vite preview -c vite.hypervconsole.config.ts --host 127.0.0.1 --port ${webPort} --strictPort`,
    url: `http://127.0.0.1:${webPort}/`,
    reuseExistingServer: false,
    timeout: 30_000,
  },
});
