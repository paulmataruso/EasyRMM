import { randomBytes } from "node:crypto";
import { defineConfig, devices } from "@playwright/test";

// The keystore's browser story (ADR-0081): two real deployments side by side, each a real server on its own fresh
// database with a real keystore process of its own (no TPM: a passphrase, as on a host without one).
//   A  the deployment whose keystore is set up, sealed and opened, changed and whose recovery file is downloaded;
//   B  a new deployment on a fresh database, whose keystore was never set up, and which restores A's.
// Run with `make e2e-keystore` (builds everything first). Share the database cluster only under a lock:
//   flock /tmp/easyrmm-e2e.lock make e2e-keystore

const ci = Boolean(process.env.CI);
const apiA = Number(process.env.EASYRMM_E2E_KS_PORT ?? 18280);
const apiB = apiA + 30;
const webA = Number(process.env.EASYRMM_E2E_KS_WEB_PORT ?? 4273);
const webB = webA + 1;
// The database roles are cluster-wide: both servers must agree on their passwords.
const roles = { EASYRMM_E2E_OWNER_PW: randomBytes(24).toString("hex"), EASYRMM_E2E_APP_PW: randomBytes(24).toString("hex") };

const server = (port: number, db: string, runDir: string) => ({
  command: "../scripts/e2e/start-server.sh",
  url: `http://127.0.0.1:${port + 11}/readyz`,
  env: {
    ...roles,
    EASYRMM_E2E_PORT: String(port),
    EASYRMM_E2E_DB: db,
    EASYRMM_E2E_RUN_DIR: new URL(runDir, import.meta.url).pathname,
    EASYRMM_E2E_KEYSTORE: "1",
  },
  reuseExistingServer: false,
  timeout: 90_000,
  stdout: "pipe" as const,
  stderr: "pipe" as const,
});
const preview = (web: number, api: number) => ({
  command: `npx vite preview --host 127.0.0.1 --port ${web} --strictPort`,
  url: `http://127.0.0.1:${web}/`,
  env: { EASYRMM_DEV_API: `http://127.0.0.1:${api}` },
  reuseExistingServer: false,
  timeout: 30_000,
});

export default defineConfig({
  testDir: "./e2e-keystore",
  outputDir: "./e2e-keystore/.results",
  // One story over two deployments.
  fullyParallel: false,
  workers: 1,
  forbidOnly: ci,
  retries: 0,
  // Argon2id (64 MiB) runs at every passphrase check, and a keystore restarts between steps.
  timeout: 180_000,
  expect: { timeout: 20_000 },
  // No HTML report for the same reason: the list in the job's log says which step failed.
  reporter: "list",
  use: {
    // A trace or a screenshot could hold a recovery code or the recovery file, so none is kept, though these
    // keystores are thrown away with the run.
    trace: "off",
    screenshot: "off",
    ...devices["Desktop Chrome"],
    launchOptions: process.env.CHROME_PATH ? { executablePath: process.env.CHROME_PATH } : {},
  },
  webServer: [
    server(apiA, "easyrmm_e2e_ks_a", "./e2e-keystore/.run/a"),
    server(apiB, "easyrmm_e2e_ks_b", "./e2e-keystore/.run/b"),
    preview(webA, apiA),
    preview(webB, apiB),
  ],
  metadata: { webA, webB },
});
