/** What each refusal code of the lifecycle scripts says to a person: the plain sentence and the next step (ADR-0099 section 9). */
export const LIFECYCLE_REFUSALS: Record<string, string> = {
  no_integration:
    "The guest cannot be asked to shut down or restart: its Shutdown integration service is off or not answering. Install or start the integration services in the guest, or turn the virtual machine off.",
  hypervisor_not_running: "The hypervisor is not running on this computer, so no virtual machine can start. Restart the computer and check that virtualization is turned on in the BIOS.",
  vm_running: "Turn the virtual machine off first. Only a virtual machine that is off can be deleted.",
  replication_enabled: "Replication is on for this virtual machine. Remove the replication first, then delete it.",
};
