// What each kind of alert means and what to do about it, for an alert's card. Every sentence says what EasyRMM checks
// (docs/operations/alerts.md) or where the console shows more; none guesses at the cause.
import type { ReactNode } from "react";
import type { AlertEntry } from "../../api/types";
import { Mono } from "../../components/ui";
import { formatMinutes, logDetection } from "./alertText";

/** A tab of the device's page, linked from an alert's card. */
export interface DeviceTab {
  tab: "overview" | "hardware" | "asset";
  label: string;
}

export interface AlertGuide {
  /** What holds while the alert is active. */
  means: string;
  /** What to check or do, in order. */
  next: ReactNode[];
  /** The device tabs that show more. */
  tabs: DeviceTab[];
}

const OVERVIEW: DeviceTab = { tab: "overview", label: "Overview: Health and Performance" };
const ASSET: DeviceTab = { tab: "asset", label: "Asset: warranty and lifecycle" };
const HARDWARE: DeviceTab = { tab: "hardware", label: "Hardware: Disks" };

const ACKNOWLEDGE = "Acknowledge the alert to say someone is on it: it stays active and resolves on its own when the condition clears.";
const RISING = "This count only rises, so the alert resolves only when the disk is replaced or the policy's threshold is raised. Acknowledge it rather than resolve it: resolved by hand while the count holds, it opens again within a minute.";
const STATUS = (
  <>
    On the device, <Mono>sudo easyrmm-agent status</Mono> (Linux) or{" "}
    <Mono>&amp; &quot;$env:ProgramFiles\EasyRMM\Agent\easyrmm-agent.exe&quot; status</Mono> (Windows) says whether the agent is
    running and connected.
  </>
);

type Kind = Pick<AlertEntry, "kind" | "checkName" | "threshold" | "minutes"> & { subjectLabel?: string };

export function alertGuide(a: Kind): AlertGuide {
  const span = formatMinutes(a.minutes);
  const at = `${a.threshold ?? 0}%`;
  switch (a.kind) {
    case "offline":
      return {
        means: `Neither the EasyRMM agent nor MeshAgent has checked in from this device for ${span} or more. The server cannot tell a device that is off from one that cannot reach it.`,
        next: [
          "Check that the device is on and connected to the network. The Overview's Details show when it was last seen.",
          STATUS,
          "The alert resolves as soon as the device checks in.",
        ],
        tabs: [OVERVIEW],
      };
    case "cpu":
    case "memory": {
      const what = a.kind === "cpu" ? "Processor use" : "Memory in use";
      return {
        means: `${what} was at ${at} or more in every measurement for ${span}. The agent measures once a minute.`,
        next: [
          `The Overview's Health shows the latest ${a.kind === "cpu" ? "processor use and process count" : "memory and swap use"}, and Performance charts the last hour, day or week.`,
          "To see which programs use it, open a remote terminal or desktop on the device.",
          `It resolves on its own when every measurement of the last 5 minutes (or ${span}, when shorter) is below ${at}. ${ACKNOWLEDGE}`,
        ],
        tabs: [OVERVIEW],
      };
    }
    case "disk":
      return {
        means: `The device's fullest filesystem was ${at} full or more in every measurement for ${span}.`,
        next: [
          "The Overview's Health lists the fullest filesystems with their free space.",
          "Free space on it or make it larger.",
          `It resolves on its own when every measurement of the last 5 minutes (or ${span}, when shorter) is below ${at}. ${ACKNOWLEDGE}`,
        ],
        tabs: [OVERVIEW, HARDWARE],
      };
    case "disk_health":
      return diskGuide(a);
    case "battery":
      return {
        means: `A battery in this device has lost ${a.threshold ?? 0}% or more of the capacity it was made with, so it runs for much less time than it did new. The alert names the battery and says how much it still holds.`,
        next: [
          "The Hardware tab's Batteries card shows its design and full-charge capacity, wear and charge cycles.",
          "Plan to replace the battery; a battery this worn can also swell or shut the device off without warning.",
          "It resolves on its own when a report shows the wear 2 points under the policy's percentage, or when the battery is taken out. Acknowledge it to say someone is on it.",
        ],
        tabs: [HARDWARE],
      };
    case "battery_falling":
      return {
        means: `A battery in this device lost capacity quickly: its wear rose ${a.threshold ?? 0} points or more in the last 30 days.`,
        next: [
          "The Hardware tab's Batteries card has a History toggle that draws the wear over time.",
          "A battery that loses capacity this fast is usually near the end of its life; plan the replacement before it shuts the device off.",
          "It resolves on its own when the history no longer shows the rise inside the 30 days, or when the battery is taken out. Acknowledge it to say someone is on it.",
        ],
        tabs: [HARDWARE],
      };
    case "disk_wear_rising":
      return {
        means: `A disk used ${a.threshold ?? 0} points or more of its rated endurance in the last 30 days. At this rate it wears out far sooner than its age suggests.`,
        next: [
          "The Disks card on the Hardware tab has a History toggle that draws the wear over time.",
          "Look for what writes so much (a log or database that grew, a backup job), and plan the disk's replacement.",
          "It resolves on its own when the history no longer shows the rise inside the 30 days. Acknowledge it to say someone is on it.",
        ],
        tabs: [HARDWARE],
      };
    case "disk_errors_rising":
      return {
        means: `A disk's reallocated sectors and media errors grew by ${a.threshold ?? 0} or more in the last 7 days. A disk whose error count keeps growing is failing, even while its own verdict still says healthy.`,
        next: [
          "The Disks card on the Hardware tab shows the counts and their history.",
          "Back up what is on the disk now, then replace it.",
          "It resolves on its own when the history no longer shows the rise inside the 7 days; the errors themselves do not go away. Acknowledge it to say someone is on it.",
        ],
        tabs: [HARDWARE],
      };
    case "warranty":
      return {
        means: "This computer's warranty ends within the policy's days, or has ended. The date is the one its asset record uses.",
        next: [
          "Open the Asset tab to see the date and where it came from: entered by hand, the maker's service or the computer itself.",
          "If it was renewed, press Look up now (Dell and Lenovo), or enter the new date by hand. The alert then resolves by itself.",
          "Otherwise renew the cover or plan the replacement, and acknowledge the alert meanwhile.",
        ],
        tabs: [ASSET],
      };
    case "os_support":
      return {
        means: "This computer's operating system stops getting security updates within the policy's days, or already has.",
        next: [
          "Open the Asset tab for the date and the release it was matched to.",
          "Upgrade the operating system; the alert resolves by itself once the computer reports the new release.",
          "If you have extended support from the vendor, enter its end date by hand on the asset record.",
        ],
        tabs: [ASSET],
      };
    case "raid_degraded":
      return {
        means: `${a.threshold ?? 1} or more RAID arrays, virtual drives or physical drives are failing: a drive has failed or is offline, or an array has lost its redundancy. The next drive to fail may lose data.`,
        next: [
          "The Hardware tab's RAID cards name the array, the virtual drive and the drive, with the state the controller gives.",
          "Replace the failed drive now and let the array rebuild; check that a backup of what is on it is recent.",
          "It resolves when no array, virtual drive or drive is failing any more, which a finished rebuild does.",
        ],
        tabs: [HARDWARE],
      };
    case "server_hardware":
      return {
        means: `${a.threshold ?? 1} or more power supplies, fans, temperatures, memory modules, batteries or storage controllers that the server's management controller reports are failing: a supply has failed, a fan has stopped, a temperature is over its critical limit, a memory module has faults, or a battery or storage controller is critical. Failing volumes and drives count in RAID degraded.`,
        next: [
          "The controller card on the server's Hardware tab names each item with the state the controller gives, and its event log says what happened and when.",
          "Replace a failed supply or fan, or find what blocks the airflow, before a second failure takes the server down.",
          "It resolves when the controller reports none of them failing any more.",
        ],
        tabs: [HARDWARE],
      };
    case "hardware_errors":
      return {
        means: `The hardware has reported ${a.threshold ?? 1} or more errors it could not correct: memory errors counted by the kernel since the computer started, or Windows hardware error events of the last 7 days. Memory, a processor or a PCIe device may be failing.`,
        next: [
          "The Hardware tab's Memory errors card lists the counts for each memory controller and DIMM, or the Windows events.",
          "Run the memory test of the maker's diagnostics, reseat or swap the DIMM that the counts name, and check the System log for the WHEA-Logger events.",
          "It resolves when the count falls under the policy's, which on Linux happens when the computer restarts. If the error comes back, replace the part.",
        ],
        tabs: [HARDWARE],
      };
    case "remote_down":
      return {
        means: `The EasyRMM agent checks in from this device, but MeshAgent has not been connected to MeshCentral for ${span} or more, so no remote session can start. The alert's details say why: MeshAgent is not installed, not running, has settings for another server, or its node is in another site's MeshCentral group.`,
        next: [
          "The device page says the same, and its Repair button has the EasyRMM agent restart MeshAgent and, if that does not help, put its program and settings back, keeping its identity.",
          "EasyRMM does this by itself where the organization allows it; the repairs tried since the alert opened are listed below.",
          "It resolves as soon as MeshCentral sees MeshAgent connected.",
        ],
        tabs: [OVERVIEW],
      };
    case "agent_silent":
      return {
        means: `MeshCentral sees MeshAgent connected on this device, but its EasyRMM agent has not checked in for ${span} or more. The device is on; the agent that reports, runs scripts and installs updates is not working.`,
        next: [
          "Open a remote terminal on the device and run the status command below.",
          STATUS,
          "It resolves as soon as the EasyRMM agent checks in.",
        ],
        tabs: [OVERVIEW],
      };
    case "repair_failed":
      return {
        means: `EasyRMM tried to repair this device's ${a.subjectLabel || "agent"} by itself and it is still not working. The alert's details are the last step's diagnostics.`,
        next: [
          "The repairs tried since the alert opened are listed below, each with its steps.",
          "The device page's repair buttons try again by hand; automatic repairs wait 6 hours between attempts and make at most 3 a day.",
          "It resolves on its own once the agent is back. An organization administrator can turn automatic repairs off in the organization's settings.",
        ],
        tabs: [OVERVIEW],
      };
    case "agent_tamper":
      return {
        means: "The Windows agent reported that its protection was attacked: its service was stopped, disabled or deleted, its protection was undone by hand, an uninstall was tried without the organization's code, or it was uninstalled without a request. The alert's details say which, and by whom when Windows recorded it.",
        next: [
          "Find out whether it was meant: ask the person at the computer, and check the Windows security events there.",
          "The agent puts its protection back by itself when it runs again; if the computer stays silent, open its page and press Repair.",
          "The uninstall code is in the organization's settings, under Tamper protection.",
          "It resolves by itself once the agent has checked in for 15 minutes with no new report.",
        ],
        tabs: [OVERVIEW],
      };
    case "compliance_fix_failed":
      return {
        means: `A fix from the compliance queue was made on this computer for ${a.subjectLabel || "a control"}, and the change did not stand. The alert's details say why.`,
        next: [
          "Open the computer's Compliance tab and look at the item: it keeps the value before and after.",
          "Undo the fix there, or fix the cause and try again.",
          "It resolves once the item is undone, set aside or no longer failed.",
        ],
        tabs: [OVERVIEW],
      };
    case "compliance_scan_stale":
      return {
        means: "The newest compliance result for this computer is older than the organization's freshness window, so it no longer counts as meeting anything: stale results are treated as not passing.",
        next: [
          "Start a scan for the organization from its Compliance tab, or check that scheduled scans are on.",
          "Check that the computer is online and its agent checks in.",
          "It resolves once a newer result arrives.",
        ],
        tabs: [OVERVIEW],
      };
    case "log_cleared":
      return {
        means: `The ${a.subjectLabel || "event"} log on this computer was cleared through EasyRMM. Clearing a log removes the record of what happened before it, which is why it opens an alert even though EasyRMM did it. The alert's details name the person and the audit record (eventlog.clear) of the clear.`,
        next: [
          "Check the audit log for that record: who cleared it, and the reason they had.",
          "The log was saved to a file on the computer before it was cleared. It stays there for 30 days, and the Event logs tab keeps a copy for download for 24 hours.",
          "If nobody should have done this, treat the account that did as stolen.",
          "It stays open until someone resolves it.",
        ],
        tabs: [OVERVIEW],
      };
    case "clock_skew":
      return {
        means: "The server refuses this computer's requests because its clock is more than five minutes from the server's, so the agent cannot check in. The alert's details say how far the clock is, and which way.",
        next: [
          "Open the computer's Time tab. Check the time zone first: a wrong zone is the usual cause, and the computer's own clock may be right.",
          "Set the time source there, or a time policy for the organization, site or group, and press Force sync.",
          "If the computer is a virtual machine, check the host's time sync too.",
          "It resolves by itself ten minutes after the last refused request.",
        ],
        tabs: [OVERVIEW],
      };
    case "patching_agent_missing":
      return {
        means: "This computer has stayed without a linked EasyPatch agent for longer than the grace period, so it gets no patching. The alert's details say where the install stands.",
        next: [
          "Open the computer's page and press Repair: it queues the install, or checks the link again.",
          "Where the details say automatic installs are off, turn them on for the organization, or install the agent by hand.",
          "If the details say the engine has no package, the warning on the console names the platform; update the patching engine.",
          "It resolves once the EasyPatch agent is linked.",
        ],
        tabs: [OVERVIEW],
      };
    case "log": {
      const d = logDetection(a.checkName);
      return {
        means: `${d?.matches ?? "A detection over the collected logs matched."} The alert counts further matches until it is resolved, and resolves by itself after 7 days with none. It carries the count and the times, never the events' contents.`,
        next: [
          "Open the computer's Logs tab, or the Logs page, to see the events behind it: they need the permission to view logs.",
          "Acknowledge the alert to say someone is on it. Resolve it when it is dealt with: a new match opens a new alert.",
          "A change EasyRMM made itself (Configure logging, a hardening run) is shown in the logs with its cause and opens no alert.",
        ],
        tabs: [OVERVIEW],
      };
    }
    default:
      return { means: `A ${String(a.kind)} alert, a kind this console does not know.`, next: [ACKNOWLEDGE], tabs: [OVERVIEW] };
  }
}

function diskGuide(a: Kind): AlertGuide {
  const n = (a.threshold ?? 0).toLocaleString();
  const disks = "The Hardware tab's Disks card shows each disk's facts and its last 30 days; select the disk for its panel.";
  const twoReadings = "The agent reads each disk every 30 minutes; the alert resolves on its own after two readings in a row clear it.";
  switch (a.checkName) {
    case "failing":
      return {
        means:
          "The disk's own verdict is failing: its SMART status reports threshold exceeded, a pre-fail attribute is at or below its threshold, or an NVMe disk raised a critical warning.",
        next: ["Back up what is on the disk now, then replace it.", disks, twoReadings],
        tabs: [HARDWARE],
      };
    case "errors":
      return {
        means: `The disk has ${n} or more reallocated sectors and NVMe media errors: sectors it replaced with spares, and reads or writes it could not recover.`,
        next: ["Back up what is on the disk, and watch whether the count keeps rising.", disks, RISING],
        tabs: [HARDWARE],
      };
    case "pending":
      return {
        means: `The disk has ${n} or more pending or offline-uncorrectable sectors: sectors it could not read, waiting to be reallocated.`,
        next: ["Back up what is on the disk.", disks, `Pending sectors can fall again once they are reallocated or read. ${twoReadings}`],
        tabs: [HARDWARE],
      };
    case "wear":
      return {
        means: `The disk has used ${n}% or more of its rated endurance, the writes its maker rates it for.`,
        next: ["Plan to replace the disk.", disks, RISING],
        tabs: [HARDWARE],
      };
    case "temperature":
      return {
        means:
          a.threshold === null
            ? `Every reading of the disk for ${formatMinutes(a.minutes)} was at or over the drive's own temperature limit.`
            : `Every reading of the disk for ${formatMinutes(a.minutes)} was at ${a.threshold} °C or more.`,
        next: [
          "Check the device's cooling: its fans, its airflow and the room.",
          disks,
          "It resolves on its own after two readings in a row at least 5 °C below the limit.",
        ],
        tabs: [HARDWARE],
      };
    default:
      return { means: "A disk health check this console does not know.", next: [disks, ACKNOWLEDGE], tabs: [HARDWARE] };
  }
}
