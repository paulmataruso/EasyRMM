/**
 * What each refusal code of the move scripts (ADR-0115 section 3, W3-3a) says to a person, and what to do next. Codes already in another
 * area's table (insufficient_space, switch_missing, exists, replication_enabled, vm_state, csv_path_refused) are not repeated.
 */
export const MIGRATE_REFUSALS: Record<string, string> = {
  migration_disabled: "Live migration is off on one of the two hosts. Turn it on in that host's Migration card (Host, Migration), then check again.",
  migration_auth: "A host is set to CredSSP for live migration. EasyRMM moves virtual machines with Kerberos only: set the host up again in its Migration card.",
  migration_unreachable:
    "The other host does not answer on Hyper-V's migration port (TCP 6600). Check that migration is on there and that its firewall allows it (set it up again in its Migration card).",
  migration_smb_blocked:
    "The other host does not accept SMB (TCP 445), and Hyper-V copies the disks over it. Set up migration on that host again in its Migration card: that opens SMB for other computers.",
  migration_incompatible: "Hyper-V says this virtual machine cannot run on the other host as it is. The numbers in brackets are Hyper-V's own messages.",
  peer_not_trusted:
    "The other host refused this host: it does not trust it for moves. An organization administrator can trust this host there for some hours (the other host's Migration card, Trust a host).",
  unencrypted_migration_refused:
    "This organization refuses unencrypted migration traffic, and a host is not set up for encrypted moves: both hosts must send memory over SMB, and the destination must require SMB encryption (their Migration cards). A clustered virtual machine moves only by live migration, and both nodes must require SMB encryption.",
  vm_here: "A virtual machine with this ID is already on the other host, so it cannot be moved there. Remove that copy first, or move this one elsewhere.",
};
