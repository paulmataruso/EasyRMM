import { defineConfig, devices } from "@playwright/test";

// The console upgrade test. scripts/e2e/console-upgrade.sh (make e2e-upgrade) installs the last
// release, then runs this, which sets it up and upgrades it to the build under test from its
// console. Chromium accepts the server's certificate by its public key, and nothing else: the
// upgrade must keep it.

const spki = process.env.EASYRMM_UPGRADE_SPKI;
const ci = Boolean(process.env.CI);

export default defineConfig({
  testDir: "./e2e-upgrade",
  outputDir: "./e2e-upgrade/.results",
  // One story on one deployment.
  fullyParallel: false,
  workers: 1,
  forbidOnly: ci,
  retries: 0,
  timeout: 300_000,
  expect: { timeout: 15_000 },
  reporter: ci ? [["list"], ["html", { open: "never", outputFolder: "./e2e-upgrade/.report" }]] : "list",
  use: {
    baseURL: process.env.EASYRMM_UPGRADE_URL,
    trace: "retain-on-failure",
    screenshot: "only-on-failure",
    // A button that is not there fails in a minute, not at the end of the upgrade's long timeout.
    actionTimeout: 60_000,
    ...devices["Desktop Chrome"],
    launchOptions: {
      args: spki ? [`--ignore-certificate-errors-spki-list=${spki}`] : [],
      ...(process.env.CHROME_PATH ? { executablePath: process.env.CHROME_PATH } : {}),
    },
  },
});
