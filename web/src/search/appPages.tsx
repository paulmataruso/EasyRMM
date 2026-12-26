// The console's own pages and settings, found by name. Settings' parts come from the settings navigation itself.

import type { Permission } from "../api/types";
import { settingsParts } from "../nav/SectionNav";
import type { Item } from "./targets";

/** Each page: its address, name, the permissions it needs, and other words for it. */
const PAGES: [to: string, name: string, needs: Permission[], words?: string][] = [
  ["/", "Dashboard", [], "home"],
  ["/organizations", "Organizations", [], "customers clients sites"],
  ["/devices", "Devices", ["device.view"], "computers"],
  ["/devices/add", "Add devices", ["enrollment.manage"], "install agent enroll"],
  ["/alerts", "Alerts", ["alert.view"]],
  ["/help-requests", "Help requests", ["alert.view"]],
  ["/logs", "Logging", ["log.view", "device.view"], "logs"],
  ["/patching", "Patching", ["patch.view", "device.view"], "updates"],
  ["/scripts", "Scripts", ["script.view"]],
  ["/scheduled", "Scheduled", ["script.run"], "tasks maintenance"],
  ["/jobs", "Jobs", ["job.view"]],
  ["/software", "Software", ["software.manage"], "packages"],
  ["/automations", "Automations", ["automation.view"], "workflows"],
  ["/reports", "Reports", ["report.view"]],
  ["/quickassist", "Quick Assist", ["quickassist.view"], "support"],
  ["/account", "Account", [], "password sign-in passkey"],
];

export function appPages(text: string, can: (p: Permission) => boolean, superAdmin: boolean): Item[] {
  const words = text.toLowerCase().split(/\s+/).filter(Boolean);
  const all = [
    ...PAGES.filter(([, , needs]) => needs.every(can)).map(([to, name, , other]) => ({ to, name, words: `${name} ${other ?? ""}` })),
    ...settingsParts(can, superAdmin).map((p) => ({ to: `/settings?tab=${p.id}`, name: `Settings → ${p.label}`, words: `settings ${p.label}` })),
  ];
  return all.filter((p) => words.every((w) => p.words.toLowerCase().includes(w))).map((p) => ({ kind: "app", id: p.to, name: p.name, subject: p.to }));
}
