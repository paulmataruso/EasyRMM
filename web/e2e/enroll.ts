// Enrolling stand-in devices for a spec: one token made in the console, then each device enrolls the way the real
// agent does. The agent is the suite's own (agent.ts).

import { expect, type Page } from "@playwright/test";
import { Agent, deviceKey } from "./agent";

/** Makes an enrollment token for the Downtown clinic site (limit: one device per entry), and enrolls one device per entry of `facts`. */
export async function enrollDevices(page: Page, tokenName: string, facts: { hostname: string; platform: "linux" | "windows" }[], { poll = true } = {}): Promise<Agent[]> {
  await page.goto("/devices/add");
  await page.getByLabel(/^Site/).selectOption({ label: "Downtown clinic" });
  await page.getByLabel(/^Device group/).selectOption({ label: "Reception" });
  await page.getByLabel(/^Token name/).fill(tokenName);
  await page.getByLabel("Device limit").fill(String(facts.length));
  await page.getByRole("button", { name: "Create token" }).click();
  await page.getByRole("radio", { name: "Linux" }).click();
  const command = await page.locator("pre", { hasText: "install.sh" }).innerText();
  const token = /EASYRMM_TOKEN='(ert_[A-Za-z0-9_-]+)'/.exec(command)?.[1] ?? "";
  expect(token).toHaveLength(47);
  const agents: Agent[] = [];
  for (const f of facts) {
    const key = deviceKey();
    const os = f.platform === "windows" ? "Windows Server 2025 Standard" : "Ubuntu 24.04";
    const enroll = await page.request.post("/api/agent/v1/enroll", {
      data: { token, publicKey: key.publicKey, facts: { hostname: f.hostname, os, platform: f.platform, arch: "amd64", agentVersion: "0.6.0-e2e" } },
    });
    expect(enroll.status(), await enroll.text()).toBe(201);
    const agent = new Agent(page.request, ((await enroll.json()) as { deviceId: string }).deviceId, key.privateKey);
    // The first poll says what the agent takes and marks the device online; it is held open while no job waits.
    if (poll) await agent.poll(["job.pwsh"]);
    agents.push(agent);
  }
  return agents;
}
