/** What each refusal code of the trust and migration settings scripts says to a person (ADR-0115 sections 2.3 and 2.4). */
export const TRUST_REFUSALS: Record<string, string> = {
  not_same_domain: "The two hosts are not in the same Active Directory domain. Live migration between hosts needs one domain.",
  trust_not_domain: "This computer is not a member of an Active Directory domain. Live migration and trust between Hyper-V hosts need one.",
  trust_domain_controller: "This computer is a domain controller, where Hyper-V Administrators is shared by the whole domain. EasyRMM does not grant trust on it.",
  trust_ad_unreadable: "Active Directory could not be asked for the other computer's account. Check that this computer reaches a domain controller, then try again.",
  trust_sid_mismatch: "Active Directory's account for the other computer is not the one that computer reported, so nothing was changed. Check that both are in the same domain and that the other computer's domain membership is healthy.",
  trust_unavailable: "The trust could not be set up so that it ends by itself, so nothing was changed. A policy that allows signed scripts only, or a changed access list on the EasyRMM folder under Program Files, stops it.",
  trust_gone: "That trust is not there any more. It may have ended already.",
  migration_busy: "EasyRMM is holding this computer for a Hyper-V operation, so its migration settings are not changed now. Wait for it to end in Tasks, then try again.",
  migration_firewall_missing: "This computer does not have the Windows firewall rules that live migration needs (SMB-In and the Hyper-V migration listener).",
};
