import type { RegistryPrep } from "../../../api/types";
import { Alert } from "../../../components/ui";

const OWNER_NAMES: Record<string, string> = {
  group_policy: "Group Policy",
  tamper_protection: "Tamper Protection",
  security_product: "another security product",
};

/** The reader's fixed reasons (ADR-0054) in words. */
const REASON_TEXT: Record<string, string> = {
  group_policy_record_off: "Group Policy’s record of what it applied is turned off",
  group_policy_preferences: "Group Policy carries registry preference items, which can set any value",
  mdm: "the computer is enrolled in device management",
  defender_for_endpoint: "Defender for Endpoint may apply policies",
  configmgr: "a Configuration Manager client may correct values",
  dsc: "PowerShell DSC may correct values",
  azure_machine_configuration: "Azure machine configuration may correct values",
  osconfig: "OSConfig is active",
  unexplained_policy: "a policy value that no reader explains",
  other_firewall: "another firewall may filter traffic",
  unreadable: "a record the reader needs could not be read",
};

export function ownerName(owner: string | undefined): string {
  return (owner && OWNER_NAMES[owner]) || "another owner";
}

/** The words for an owner the reader found: "Group Policy (policy Corp baseline)". */
export function ownerText(owner: string | undefined, policy: string | undefined): string {
  return `${ownerName(owner)}${policy ? ` (${policy})` : ""}`;
}

/**
 * What else sets the value, from the prepare (ADR-0067, Writes): an owner that will set it back, an owner that cannot be
 * told, and Windows hardening's record. None of them stops the change; they are shown before it is confirmed.
 */
export function PrepWarnings({ prep }: { prep: RegistryPrep | null }) {
  if (!prep) return null;
  const o = prep.owner;
  return (
    <>
      {o?.result === "owner" && (
        <Alert tone="warn" title={`Set by ${ownerName(o.owner)}`}>
          {(o.asked ?? 1) > 1 ? `${o.owned ?? 1} of the ${o.asked} values here are set by an owner; the first is ${ownerText(o.owner, o.policy)}.` : `This value is set by ${ownerText(o.owner, o.policy)}.`} It will set this back, so a change here may not last.
        </Alert>
      )}
      {o?.result === "cannot_tell" && (
        <Alert tone="warn" title="The owner cannot be told">
          {o.note || "EasyRMM cannot tell whether a policy or another tool sets this."}
          {(o.reasons?.length ?? 0) > 0 && <span> Why: {o.reasons?.map((r) => REASON_TEXT[r] ?? r).join("; ")}.</span>}
          {" "}Something else may set this back.
        </Alert>
      )}
      {prep.hardening && (
        <Alert tone="warn" title="Windows hardening set this">
          The hardening record on this computer lists {prep.hardening}. Changing it leaves hardening’s undo for this value, which will leave it as it finds it.
        </Alert>
      )}
    </>
  );
}
